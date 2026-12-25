import Flutter
import Foundation
import LocalAuthentication
import Security
import UIKit

/// The app's biometric lock (channel io.biatec.authenticator/biometric): Face ID or Touch ID and nothing else.
///
/// The policy is `deviceOwnerAuthenticationWithBiometrics`, which never offers the passcode, and the fallback button is hidden
/// (`localizedFallbackTitle = ""`). The device passcode cannot open the app. Nothing here logs a result or an error text.
///
/// status -> available | changed | unclear | none_enrolled | no_hardware | unavailable. changed: Face ID or Touch ID is set up, but not with the faces or fingers the app was last
///   opened with (`evaluatedPolicyDomainState` differs from the one kept at the first unlock). It is read without a prompt. unclear: what was kept could not be read.
/// authenticate(reason) -> success | cancelled | failed | lockout | none_enrolled | unavailable
/// cancel closes the prompt the app has open, whichever part of the app asked (the app locked under it).
/// accept makes the faces and fingers enrolled now the ones that count, after the data of the old set was given up or replaced.
/// forget deletes what is kept about them ("Erase everything").
/// Calls screenLocked on the channel when protected data becomes unavailable (the screen locked).
public class BiometricChannel: NSObject, FlutterPlugin {
    private let channel: FlutterMethodChannel

    // The context of the prompt this app has open. The approval key and the vault ask from other threads.
    private static let openLock = NSLock()
    private static let openContexts = NSHashTable<LAContext>.weakObjects()
    private static var cancelCount = 0

    /// How often the app closed its prompts. Read it on the main thread when a request comes in, and give it to `opened`.
    static var cancels: Int {
        openLock.lock()
        defer { openLock.unlock() }
        return cancelCount
    }

    /// To be called right before `context` may show a prompt. False when the app locked since the request came in (`asked`): then nothing may be asked with it.
    static func opened(_ context: LAContext, _ asked: Int) -> Bool {
        openLock.lock()
        defer { openLock.unlock() }
        guard asked == cancelCount else { return false }
        openContexts.add(context)
        return true
    }

    private static func cancelOpen() {
        openLock.lock()
        cancelCount += 1
        let contexts = openContexts.allObjects
        openContexts.removeAllObjects()
        openLock.unlock()
        contexts.forEach { $0.invalidate() }
    }

    init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()
        // The device locking is a lock of the app, whatever the background delay is.
        NotificationCenter.default.addObserver(
            self, selector: #selector(deviceLocked),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "io.biatec.authenticator/biometric", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(BiometricChannel(channel: channel), channel: channel)
    }

    @objc private func deviceLocked() {
        DispatchQueue.main.async { self.channel.invokeMethod("screenLocked", arguments: nil) }
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "status":
            result(status())
        case "cancel":
            BiometricChannel.cancelOpen()
            result(nil)
        case "accept":
            let context = newContext()
            _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
            forgetSet()
            remember(context.evaluatedPolicyDomainState)
            result(nil)
        case "forget":
            let status = SecItemDelete(setQuery as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                return result(FlutterError(code: "keystore_error", message: "The keychain did not delete it", details: nil))
            }
            result(nil)
        case "authenticate":
            // The words of the prompt come from Dart, in the app's language. An empty reason is refused by the system, so nothing is asked without them.
            let args = call.arguments as? [String: Any]
            guard let reason = args?["reason"] as? String, !reason.isEmpty, let cancel = args?["cancel"] as? String, !cancel.isEmpty else {
                return result(FlutterError(code: "bad_args", message: "reason and cancel are required", details: nil))
            }
            authenticate(reason: reason, cancel: cancel, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func newContext() -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        return context
    }

    private func status() -> String {
        var error: NSError?
        let context = newContext()
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            guard let isChanged = self.changed(context.evaluatedPolicyDomainState) else { return "unclear" }
            return isChanged ? "changed" : "available"
        }
        switch (error as? LAError)?.code {
        case .biometryNotEnrolled?, .passcodeNotSet?: return "none_enrolled"
        case .biometryNotAvailable?: return "no_hardware"
        default: return "unavailable"
        }
    }

    // MARK: the enrolled set

    /// Kept on this phone only. It is an opaque value of the system, no biometric data.
    private let setQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.biatec.authenticator.lock.biometrics",
        kSecAttrAccount as String: "set",
    ]

    /// `clear` is false when the keychain gave no answer, which is not the same as nothing being kept.
    private func knownSet() -> (set: Data?, clear: Bool) {
        var q = setQuery
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess: return (item as? Data, item is Data)
        case errSecItemNotFound: return (nil, true)
        default: return (nil, false)
        }
    }

    private func forgetSet() { SecItemDelete(setQuery as CFDictionary) }

    private func remember(_ set: Data?) {
        let kept = knownSet()
        guard let set = set, kept.clear, kept.set == nil else { return }
        var item = setQuery
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = set
        SecItemAdd(item as CFDictionary, nil)
    }

    /// An install from before the set was kept has none yet: the vault's own key tells there, and the set is kept at the next successful unlock.
    /// Nil when it cannot be said.
    private func changed(_ now: Data?) -> Bool? {
        let kept = knownSet()
        guard kept.clear else { return nil }
        guard let known = kept.set else { return VaultPlugin.secretLost() }
        guard let now = now else { return nil }
        return now != known
    }

    private func authenticate(reason: String, cancel: String, result: @escaping FlutterResult) {
        let context = newContext()
        context.localizedCancelTitle = cancel
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            switch (error as? LAError)?.code {
            case .biometryNotEnrolled?, .passcodeNotSet?: return result("none_enrolled")
            case .biometryLockout?: return result("lockout")
            default: return result("unavailable")
            }
        }
        guard BiometricChannel.opened(context, BiometricChannel.cancels) else { return result("cancelled") }
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, err in
            let answer: String
            if ok {
                // Kept once, and never while the set is known to have changed.
                if self.changed(context.evaluatedPolicyDomainState) == false { self.remember(context.evaluatedPolicyDomainState) }
                answer = "success"
            } else {
                switch (err as? LAError)?.code {
                case .userCancel?, .systemCancel?, .appCancel?: answer = "cancelled"
                case .biometryLockout?: answer = "lockout"
                case .biometryNotEnrolled?: answer = "none_enrolled"
                case .biometryNotAvailable?: answer = "unavailable"
                default: answer = "failed"
                }
            }
            DispatchQueue.main.async { result(answer) }
        }
    }
}
