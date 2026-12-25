/// Whether the phone can check a strong biometric right now.
enum BiometricStatus {
  /// A strong biometric (Android Class 3, Face ID or Touch ID) is enrolled and usable.
  available,

  /// A strong biometric is enrolled, but a fingerprint or face was added or removed since the app was last opened with one. Whoever is asked now may not be the owner.
  changed,

  /// A strong biometric is enrolled, and the platform gives no clear answer to whether the set changed. It says nothing about the keys: the app stays closed and keeps everything.
  unclear,

  /// The phone has the hardware but no fingerprint or face is enrolled.
  noneEnrolled,

  /// The phone has no strong biometric hardware.
  noHardware,

  /// The hardware cannot be used right now (locked out, busy, or an update is needed).
  unavailable,
}

/// What a biometric prompt came to. Only [success] opens anything.
enum BiometricOutcome {
  success,

  /// The check matched, but the platform cannot say whether this fingerprint or face belongs to the set the app's keys were made for. The app stays closed and keeps everything.
  unclear,

  /// The user closed the prompt.
  cancelled,

  /// The check ran and did not match, or failed for a reason the platform did not name.
  failed,

  /// Too many wrong tries: the operating system refuses further checks for a while.
  lockout,

  /// No fingerprint or face is enrolled (any more).
  noneEnrolled,

  /// The hardware cannot be used right now.
  unavailable,
}

/// A strong-biometric check and nothing else: no device PIN, pattern or password, and no fallback after failed tries. The platform implementation is in `lib/security/biometric_policy.dart`; tests use a fake.
abstract class BiometricAuthenticator {
  Future<BiometricStatus> status();

  /// Asks for the fingerprint or face. Never throws: anything unexpected is [BiometricOutcome.failed].
  Future<BiometricOutcome> authenticate(String reason);

  /// Closes the prompt the app has open, if any (the approval key's and the vault's too): the app locked under it. Never throws.
  Future<void> cancel();

  /// The biometrics enrolled now are the ones that count from here on: [BiometricStatus.changed] ends. Throws when the platform could not note it.
  Future<void> acceptChange();

  /// Deletes what the app keeps about the enrolled biometrics (on a Windows computer without Windows Hello: the app's PIN), for "Erase everything". The next unlock starts anew, as on a fresh install. Throws when something stayed.
  Future<void> forget();

  /// What opened the app was a PIN of its own (a Windows computer without Windows Hello), and [forget] deleted it: nothing is left to ask with, whatever [status] says ("unavailable" on such a computer when a policy switched Windows Hello off, or when its check fails). True also when [forget] was given up waiting for and finished later. Always false on a phone, where "unavailable" passes.
  bool get pinForgotten;

  /// Fires when the screen locks. Native code reports it (a screen-off broadcast on Android, protected data becoming unavailable on iOS).
  Stream<void> get screenLocked;
}
