/// Asks the user to prove presence with a fresh strong biometric before the device key signs, or before a security setting changes. The app's implementation is `LockBiometricGate` (`lib/lock/lock_controller.dart`), which refuses while the app is locked.
abstract class BiometricGate {
  /// True only when the user passed the check. Never throws.
  Future<bool> confirm(String reason);

  /// Runs [ask], which opens a prompt of its own (the signature with the approval key), if the app is open at that moment. While it is locked nothing is asked: throws `KeyPromptCancelled`.
  Future<T> whileOpen<T>(Future<T> Function() ask);
}
