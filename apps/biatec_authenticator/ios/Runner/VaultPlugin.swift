import CryptoKit
import Flutter
import Foundation
import LocalAuthentication
import Security

/// Secure Enclave sealing for the two-factor vault (channel io.biatec.authenticator/vault).
///
/// Two P-256 keys are created inside the Secure Enclave (kSecAttrTokenIDSecureEnclave), so they cannot be exported:
///  - metadata: usable without the user, so the account list shows before the user proves anything;
///  - secret: access control `biometryCurrentSet` (a prompt for every use, and the key stops working when a fingerprint or face is added or
///    removed), accessible only on this device (`ThisDeviceOnly`), never in a backup.
/// A value is sealed with ECIES (`eciesEncryptionCofactorVariableIVX963SHA256AESGCM`: a fresh ephemeral key and a fresh AES-GCM nonce for every
/// seal). That scheme has no associated-data input, so the associated data goes in as a SHA-256 prefix of the plaintext and is compared when the
/// value is opened: a sealed value only opens for the account id it was sealed for. Nothing here logs a key, a secret or an error text.
public class VaultPlugin: NSObject, FlutterPlugin {
    private static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "io.biatec.authenticator/vault", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(VaultPlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let method = call.method
        let args = call.arguments as? [String: Any]
        let asked = BiometricChannel.cancels
        // Secure Enclave work and the biometric prompt block: off the main thread, with the result posted back to it.
        DispatchQueue.global(qos: .userInitiated).async {
            let value = self.run(method, args, asked)
            DispatchQueue.main.async { result(value) }
        }
    }

    private func run(_ method: String, _ args: [String: Any]?, _ asked: Int) -> Any? {
        switch method {
        case "endSession":
            // The app locked: the authenticated context is dropped, so the next secret read asks for Face ID or Touch ID again.
            sharedContext?.invalidate()
            sharedContext = nil
            return nil
        case "secretLost":
            guard let lost = VaultPlugin.secretLost() else {
                return FlutterError(code: "keystore_error", message: "The keychain gave no answer", details: nil)
            }
            return lost
        case "deleteKeys":
            for purpose in ["metadata", "secret"] {
                for query in [keyQuery(purpose), markerQuery(purpose)] {
                    let status = SecItemDelete(query as CFDictionary)
                    guard status == errSecSuccess || status == errSecItemNotFound else {
                        return FlutterError(code: "keystore_error", message: "The keychain did not delete the key", details: nil)
                    }
                }
            }
            return nil
        case "seal", "open":
            guard let purpose = args?["purpose"] as? String, purpose == "metadata" || purpose == "secret",
                  let data = (args?["data"] as? FlutterStandardTypedData)?.data,
                  let aad = (args?["aad"] as? FlutterStandardTypedData)?.data else {
                return FlutterError(code: "bad_args", message: "purpose, data and aad are required", details: nil)
            }
            if method == "seal" { return seal(purpose, data, aad) }
            // The words of the prompt for the secret key, in the app's language.
            guard let title = args?["title"] as? String, !title.isEmpty, let cancel = args?["cancel"] as? String, !cancel.isEmpty else {
                return FlutterError(code: "bad_args", message: "title and cancel are required", details: nil)
            }
            // The account list needs no prompt; a secret asks for nothing once the app locked.
            let context = currentContext(title, cancel)
            guard purpose == "metadata" || BiometricChannel.opened(context, asked) else {
                return FlutterError(code: "auth_failed", message: "The app locked", details: nil)
            }
            return open(purpose, data, aad, context)
        default:
            return FlutterMethodNotImplemented
        }
    }

    // MARK: keys

    private func tag(_ purpose: String) -> Data { Data("io.biatec.authenticator.vault.\(purpose)".utf8) }

    private func keyQuery(_ purpose: String) -> [String: Any] {
        [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag(purpose), kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom]
    }

    /// A keychain item that says the key for [purpose] was created here, so a key that has gone missing since (the biometric set changed) is told apart from one never made.
    private func markerQuery(_ purpose: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "io.biatec.authenticator.vault.marker", kSecAttrAccount as String: purpose]
    }

    /// Whether the secret key was made here and is gone, or no longer there for the faces and fingers enrolled now. Asks the user for nothing.
    /// Nil when the keychain gave no answer.
    static func secretLost() -> Bool? {
        let vault = VaultPlugin()
        switch SecItemCopyMatching(vault.markerQuery("secret") as CFDictionary, nil) {
        case errSecSuccess: break
        case errSecItemNotFound: return false
        default: return nil
        }
        let context = LAContext()
        context.interactionNotAllowed = true
        var q = vault.keyQuery("secret")
        q[kSecReturnRef as String] = true
        q[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecItemNotFound: return true
        case errSecSuccess, errSecInteractionNotAllowed: return false
        default: return nil
        }
    }

    private func markerExists(_ purpose: String) -> Bool {
        SecItemCopyMatching(markerQuery(purpose) as CFDictionary, nil) == errSecSuccess
    }

    private func writeMarker(_ purpose: String) {
        var item = markerQuery(purpose)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = Data([1])
        SecItemAdd(item as CFDictionary, nil)
    }

    /// One authenticated context is reused for 30 seconds, so the codes of every account open after a single Face ID or Touch ID check instead of one per account.
    private var sharedContext: LAContext?
    private var sharedContextMade: UInt64 = 0

    /// Seconds since the phone started, time asleep included. The user cannot set it back, unlike the clock.
    private static func steadySeconds() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000_000 }

    private func currentContext(_ title: String, _ cancel: String) -> LAContext {
        if let context = sharedContext, VaultPlugin.steadySeconds() - sharedContextMade < 30 {
            return context
        }
        let context = LAContext()
        context.localizedReason = title
        context.localizedCancelTitle = cancel
        context.touchIDAuthenticationAllowableReuseDuration = 30
        sharedContext = context
        sharedContextMade = VaultPlugin.steadySeconds()
        return context
    }

    /// `gone` is true only when the keychain says that there is no such key; a keychain that gives no answer is not that.
    private func existingKey(_ purpose: String, _ context: LAContext?, gone: inout Bool) -> SecKey? {
        var q = keyQuery(purpose)
        q[kSecReturnRef as String] = true
        if let context = context { q[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        gone = status == errSecItemNotFound
        return status == errSecSuccess ? (item as! SecKey) : nil
    }

    private func createKey(_ purpose: String) -> SecKey? {
        var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
        if purpose == "secret" { flags.insert(.biometryCurrentSet) }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, nil) else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag(purpose),
                kSecAttrAccessControl as String: access,
            ],
        ]
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, nil) else { return nil }
        writeMarker(purpose)
        return key
    }

    // MARK: seal and open

    private func prefix(_ aad: Data) -> Data { Data(SHA256.hash(data: aad)) }

    private func seal(_ purpose: String, _ data: Data, _ aad: Data) -> Any? {
        var gone = false
        var key = existingKey(purpose, nil, gone: &gone)
        if key == nil && gone {
            // A key that was made here and is gone was invalidated by a change of biometrics; a new one is not made in its place, or the old vault would be unreadable.
            if markerExists(purpose) { return FlutterError(code: "biometrics_changed", message: "The vault key was invalidated", details: nil) }
            key = createKey(purpose)
        }
        guard let privateKey = key, let publicKey = SecKeyCopyPublicKey(privateKey),
              SecKeyIsAlgorithmSupported(publicKey, .encrypt, VaultPlugin.algorithm) else {
            return FlutterError(code: "keystore_error", message: "The keystore could not do that", details: nil)
        }
        var plain = prefix(aad) + data
        defer { plain.resetBytes(in: 0..<plain.count) }
        guard let sealed = SecKeyCreateEncryptedData(publicKey, VaultPlugin.algorithm, plain as CFData, nil) as Data? else {
            return FlutterError(code: "keystore_error", message: "The keystore could not do that", details: nil)
        }
        return FlutterStandardTypedData(bytes: sealed)
    }

    private func open(_ purpose: String, _ sealed: Data, _ aad: Data, _ context: LAContext) -> Any? {
        var gone = false
        guard let key = existingKey(purpose, context, gone: &gone) else {
            guard gone else { return FlutterError(code: "keystore_error", message: "The keychain gave no answer", details: nil) }
            if markerExists(purpose) { return FlutterError(code: "biometrics_changed", message: "The vault key was invalidated", details: nil) }
            return FlutterError(code: "bad_data", message: "No key for this value", details: nil)
        }
        var err: Unmanaged<CFError>?
        guard var plain = SecKeyCreateDecryptedData(key, VaultPlugin.algorithm, sealed as CFData, &err) as Data? else {
            let failure = err?.takeRetainedValue()
            // LocalAuthentication errors (cancelled, locked out, no biometry) are an auth failure the user can retry, never a damaged vault.
            if let failure = failure, CFErrorGetDomain(failure) as String == LAError.errorDomain {
                return FlutterError(code: "auth_failed", message: "The biometric check did not succeed", details: nil)
            }
            let code = failure.map { CFErrorGetCode($0) } ?? 0
            switch Int32(truncatingIfNeeded: code) {
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable:
                return FlutterError(code: "auth_failed", message: "The biometric check did not succeed", details: nil)
            case errSecItemNotFound:
                return FlutterError(code: "biometrics_changed", message: "The vault key was invalidated", details: nil)
            case errSecDecode, errSecParam:
                return FlutterError(code: "bad_data", message: "A sealed value did not verify", details: nil)
            default:
                // Not known: it must not count as damaged, or the user would be offered to give up accounts that may open the next time.
                return FlutterError(code: "keystore_error", message: "The keystore could not do that", details: nil)
            }
        }
        defer { plain.resetBytes(in: 0..<plain.count) }
        let expected = prefix(aad)
        guard plain.count >= expected.count else {
            return FlutterError(code: "bad_data", message: "A sealed value did not verify", details: nil)
        }
        // Compared without stopping at the first different byte.
        var diff: UInt8 = 0
        for i in 0..<expected.count { diff |= plain[i] ^ expected[i] }
        guard diff == 0 else {
            return FlutterError(code: "bad_data", message: "A sealed value did not verify", details: nil)
        }
        return FlutterStandardTypedData(bytes: plain.subdata(in: expected.count..<plain.count))
    }
}
