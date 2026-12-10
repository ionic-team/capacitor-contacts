import Capacitor
import Contacts
import ContactsUI
import Foundation

/// Capacitor bridge for the Contacts plugin.
///
/// Permission model is **implicit**: there are no `checkPermissions` /
/// `requestPermissions` methods. `find`, `save` and `remove` request Contacts
/// access before touching the store. On iOS 18+ Limited Access counts as
/// granted. `pickContact` and `pickContactField` present the system picker,
/// which requires no permission at all.
@objc(ContactsPlugin)
public class ContactsPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "ContactsPlugin"
    public let jsName = "Contacts"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "find", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "save", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "remove", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pickContact", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pickContactField", returnType: CAPPluginReturnPromise)
    ]

    private let implementation = Contacts()

    /// Call awaiting the result of the contact picker UI.
    private var pickCall: CAPPluginCall?

    /// Delegate of the in-flight `pickContactField` picker. Held here because
    /// `CNContactPickerViewController.delegate` is a weak reference.
    private var fieldPickerDelegate: FieldPickerDelegate?

    /// The picker the in-flight call waits on. Lets a new call tell a picker that's still
    /// up from one that vanished without an answer, and lets late callbacks be ignored.
    private var activePicker: CNContactPickerViewController?

    /// True from `present` until UIKit confirms the picker is on screen.
    private var isPresentingPicker = false

    /// A closing sheet takes about a third of a second. Check ten times a second, for up
    /// to two seconds, before giving up on it.
    private static let presenterCheckInterval: TimeInterval = 0.1
    private static let presenterCheckLimit = 20

    /// The out-of-process picker usually shows within a few hundred milliseconds.
    private static let presentationTimeout: TimeInterval = 4

    // MARK: - find

    @objc func find(_ call: CAPPluginCall) {
        guard let fields = call.getArray("fields") as? [String], !fields.isEmpty else {
            reject(call, .invalidArgument)
            return
        }
        let filter = call.getString("filter") ?? ""
        let multiple = call.getBool("multiple") ?? false
        let desired = (call.getArray("desiredFields") as? [String]) ?? []
        let hasPhoneNumber = call.getBool("hasPhoneNumber") ?? false

        withAccess(call) {
            do {
                let contacts = try self.implementation.search(
                    fields: fields,
                    filter: filter,
                    multiple: multiple,
                    desiredFields: desired,
                    hasPhoneNumber: hasPhoneNumber
                )
                call.resolve(["contacts": contacts])
            } catch {
                self.reject(call, error as? ContactsError ?? .unknown)
            }
        }
    }

    // MARK: - save

    @objc func save(_ call: CAPPluginCall) {
        guard let contact = call.getObject("contact") else {
            reject(call, .invalidArgument)
            return
        }
        withAccess(call) {
            do {
                let saved = try self.implementation.save(contact: contact)
                call.resolve(saved)
            } catch {
                self.reject(call, error as? ContactsError ?? .unknown)
            }
        }
    }

    // MARK: - remove

    @objc func remove(_ call: CAPPluginCall) {
        guard let id = call.getString("id"), !id.isEmpty else {
            reject(call, .invalidArgument)
            return
        }
        withAccess(call) {
            do {
                try self.implementation.remove(id: id)
                call.resolve()
            } catch {
                self.reject(call, error as? ContactsError ?? .unknown)
            }
        }
    }

    // MARK: - pickContact

    /// Presents `CNContactPickerViewController`, which runs out of process and
    /// needs no Contacts permission, the recommended flow under iOS 18+
    /// Limited Access (the full contact list is shown and only the picked
    /// contact's data is returned to the app).
    @objc func pickContact(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            guard self.canStartPick(call) else { return }
            guard let viewController = self.bridge?.viewController else {
                self.reject(call, .unknown)
                return
            }
            self.pickCall = call
            let picker = CNContactPickerViewController()
            picker.delegate = self
            self.present(picker, from: viewController)
        }
    }

    // MARK: - pickContactField

    /// Presents the system picker restricted to one kind of property (phone,
    /// email or address), so the user taps a single value and only that value
    /// plus the contact's name is returned. Needs no Contacts permission.
    ///
    /// - Parameter call: carries the `field` option. Rejects with
    ///   `OS-PLUG-CONT-0001` when it is missing or unknown.
    @objc func pickContactField(_ call: CAPPluginCall) {
        guard let field = call.getString("field"),
              let key = implementation.pickerPropertyKey(forField: field) else {
            reject(call, .invalidArgument)
            return
        }
        DispatchQueue.main.async {
            guard self.canStartPick(call) else { return }
            guard let viewController = self.bridge?.viewController else {
                self.reject(call, .unknown)
                return
            }
            self.pickCall = call
            let delegate = FieldPickerDelegate(
                onSelect: { [weak self] property in
                    guard let self = self, let call = self.finishPick() else { return }
                    if let contact = self.implementation.pickedPropertyToDictionary(
                        contact: property.contact,
                        key: property.key,
                        label: property.label,
                        value: property.value as Any
                    ) {
                        call.resolve(contact)
                    } else {
                        self.reject(call, .unknown)
                    }
                },
                onCancel: { [weak self] in
                    guard let self = self, let call = self.finishPick() else { return }
                    self.reject(call, .operationCancelled)
                }
            )
            self.fieldPickerDelegate = delegate
            let picker = CNContactPickerViewController()
            picker.displayedPropertyKeys = [key]
            picker.predicateForSelectionOfProperty = NSPredicate(format: "key == %@", key)
            picker.delegate = delegate
            self.present(picker, from: viewController)
        }
    }

    /// Clears the in-flight pick state.
    ///
    /// - Returns: the call the pick was holding.
    private func finishPick() -> CAPPluginCall? {
        let call = pickCall
        pickCall = nil
        fieldPickerDelegate = nil
        // Forget the picker too, so its late callbacks can't settle a newer call.
        activePicker = nil
        isPresentingPicker = false
        return call
    }

    /// Refuses a second pick only while the first one is genuinely in
    /// flight. A call whose picker vanished without an answer is released instead of
    /// blocking every pick until the app restarts.
    ///
    /// - Parameter call: the new pick call. Rejected with `OS-PLUG-CONT-0003` when busy.
    /// - Returns: whether the new pick may start.
    private func canStartPick(_ call: CAPPluginCall) -> Bool {
        guard pickCall != nil else { return true }

        let isPickerOnScreen = activePicker?.presentingViewController != nil
        if isPresentingPicker || isPickerOnScreen {
            reject(call, .pendingOperation)
            return false
        }

        // Nothing on screen will ever answer the old call, so settle it.
        finishPick()?.reject("The contact picker closed without an answer.", ContactsError.unknown.code)
        return true
    }

    /// Presents from the top-most controller so an already-presented modal
    /// doesn't make present() fail silently (stuck pick state).
    ///
    /// First waits until no earlier picker is on its way out, see
    /// `presentWhenIdle`. A refusal that still slips through rejects the call after
    /// `presentationTimeout`, so the caller hears about it.
    ///
    /// - Parameters:
    ///   - picker: the picker to show.
    ///   - viewController: the controller to start looking for a presenter from.
    private func present(_ picker: CNContactPickerViewController, from viewController: UIViewController) {
        activePicker = picker
        isPresentingPicker = true
        presentWhenIdle(picker, from: viewController, check: 1)
    }

    /// Presents once a presenter is free, checking again shortly while
    /// the previous picker is still closing.
    ///
    ///     tap ─▶ pick ─▶ Cancel ─▶ tap ─▶ pick ────────────▶ present ✅
    ///                    └── old sheet slides away ──┘
    ///
    /// Before, the second pick presented on the sliding sheet. UIKit refused with
    /// "… whose view is not in the window hierarchy" and the call never settled.
    private func presentWhenIdle(_ picker: CNContactPickerViewController, from viewController: UIViewController, check: Int) {
        // The call settled or was replaced while we waited.
        guard activePicker === picker else { return }

        guard let presenter = findIdlePresenter(from: viewController) else {
            guard check < Self.presenterCheckLimit else {
                // OS-PLUG-CONT-0003: the previous picker is still pending, so this one can't show.
                failPresentation(.pendingOperation, "The previous contact picker didn't close in time.")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.presenterCheckInterval) {
                self.presentWhenIdle(picker, from: viewController, check: check + 1)
            }
            return
        }

        presenter.present(picker, animated: true) {
            guard self.activePicker === picker else {
                // Its call already gave up on it. Don't leave a sheet that answers nobody.
                picker.dismiss(animated: true)
                return
            }
            self.isPresentingPicker = false
        }

        // UIKit only logs a refused presentation and never runs the completion above.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.presentationTimeout) {
            guard self.activePicker === picker, self.isPresentingPicker else { return }

            if picker.presentingViewController != nil {
                // Slow, but it's up.
                self.isPresentingPicker = false
            } else {
                // OS-PLUG-CONT-0002: UIKit didn't present the picker in time.
                self.failPresentation(.timeout, "The contact picker didn't appear.")
            }
        }
    }

    /// The top-most controller that can present right now, or nil while
    /// an earlier picker is still around. A settled picker may not have started sliding
    /// away yet, and stacking ours on it would take ours down with it.
    private func findIdlePresenter(from viewController: UIViewController) -> UIViewController? {
        var presenter = viewController
        while let presented = presenter.presentedViewController {
            if presented.isBeingDismissed || presented is CNContactPickerViewController {
                return nil
            }
            presenter = presented
        }
        return presenter.transitionCoordinator == nil ? presenter : nil
    }

    /// Settles a pick whose picker never showed, so it can't block the next one.
    private func failPresentation(_ error: ContactsError, _ message: String) {
        finishPick()?.reject(message, error.code)
    }

    // MARK: - Implicit permission handling

    /// Ensures Contacts access (full, or limited on iOS 18+), then runs
    /// `work` off the main thread. Rejects with `OS-PLUG-CONT-0020` when
    /// access is refused.
    private func withAccess(_ call: CAPPluginCall, work: @escaping () -> Void) {
        if implementation.isAuthorized() {
            DispatchQueue.global(qos: .userInitiated).async { work() }
            return
        }
        implementation.requestAccess { granted in
            if granted {
                DispatchQueue.global(qos: .userInitiated).async { work() }
            } else {
                self.reject(call, .permissionDenied)
            }
        }
    }

    private func reject(_ call: CAPPluginCall, _ error: ContactsError) {
        call.reject(error.message, error.code)
    }
}

// MARK: - CNContactPickerDelegate

extension ContactsPlugin: CNContactPickerDelegate {
    public func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
        // Only the active picker may settle the call.
        guard picker === activePicker, let call = finishPick() else { return }
        // When the store is readable, re-fetch by identifier for the full key
        // set. Without access (picker needs none), map the picker's contact
        // directly; the mapper guards every key with `isKeyAvailable`.
        if implementation.isAuthorized(), let full = implementation.getContact(byId: contact.identifier) {
            call.resolve(full)
        } else {
            call.resolve(implementation.contactToDictionary(contact, desiredFields: []))
        }
    }

    public func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        // Only the active picker may settle the call.
        guard picker === activePicker, let call = finishPick() else { return }
        call.reject(ContactsError.operationCancelled.message, ContactsError.operationCancelled.code)
    }
}

/// Delegate for `pickContactField`. Implements only the property-selection
/// callback: also implementing `didSelect contact:` would make the picker
/// select whole contacts and never report a property.
private final class FieldPickerDelegate: NSObject, CNContactPickerDelegate {
    private let onSelect: (CNContactProperty) -> Void
    private let onCancel: () -> Void

    /// - Parameters:
    ///   - onSelect: called with the property the user tapped.
    ///   - onCancel: called when the user dismisses the picker.
    init(onSelect: @escaping (CNContactProperty) -> Void, onCancel: @escaping () -> Void) {
        self.onSelect = onSelect
        self.onCancel = onCancel
    }

    func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
        onSelect(contactProperty)
    }

    func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        onCancel()
    }
}
