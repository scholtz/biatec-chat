import 'dart:async';

import 'package:flutter/services.dart';

import '../keys/key_texts.dart';
import '../lock/biometric_authenticator.dart';
import 'pin_prompt.dart';

/// The strong-biometric policy of the app, through the native channel `io.biatec.authenticator/biometric`.
///
/// Android uses `BiometricPrompt` with `BIOMETRIC_STRONG` (Class 3) only; iOS uses the `LAContext` policy `deviceOwnerAuthenticationWithBiometrics`, which excludes the passcode, with the fallback button hidden. The device PIN, pattern and password never open anything, and there is no other way in. (`local_auth` is not used: on Android its biometric-only mode also accepts weak biometrics.)
///
/// The native side answers `status` with `available`, `changed`, `unclear`, `none_enrolled`, `no_hardware` or `unavailable`, and `authenticate` (arguments `reason` and `cancel`, the word on the button that closes the prompt) with `success`, `unclear`, `cancelled`, `failed`, `lockout`, `none_enrolled` or `unavailable`. It calls `screenLocked` on the channel when the screen locks. `cancel` closes an open prompt and `accept` makes the enrolled set the known one, `forget` deletes what is kept about it. A Windows build has only `forget`, which deletes the app's PIN, and never answers `changed` or `unclear`: Windows Hello does not tell an app that a face or finger was added. A Windows build on a computer without Windows Hello answers `authenticate` with `pin_required`: the app then asks for its own PIN ([askPin]) and calls again with the argument `pin`, which the TPM checks.
class PlatformBiometricAuthenticator implements BiometricAuthenticator {
  PlatformBiometricAuthenticator(
      [this._channel =
          const MethodChannel('io.biatec.authenticator/biometric')]) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'screenLocked') _screenLocked.add(null);
      return null;
    });
  }

  final MethodChannel _channel;
  final StreamController<void> _screenLocked = StreamController.broadcast();

  @override
  Stream<void> get screenLocked => _screenLocked.stream;

  @override
  Future<BiometricStatus> status() async {
    try {
      return switch (await _channel.invokeMethod<String>('status')) {
        'available' => BiometricStatus.available,
        'changed' => BiometricStatus.changed,
        'unclear' => BiometricStatus.unclear,
        'none_enrolled' => BiometricStatus.noneEnrolled,
        'no_hardware' => BiometricStatus.noHardware,
        // Anything else, including an answer this version does not know, is not "available".
        _ => BiometricStatus.unavailable,
      };
    } on Object {
      return BiometricStatus.unavailable;
    }
  }

  @override
  Future<void> cancel() async {
    closePinDialog();
    try {
      await _channel.invokeMethod<void>('cancel');
    } on Object {
      // No prompt to close here. A late answer is not used anyway: the lock counts its attempts.
    }
  }

  @override
  Future<void> acceptChange() async {
    try {
      await _channel.invokeMethod<void>('accept');
    } on MissingPluginException {
      // A platform that never reports a change.
    }
  }

  /// What opens the app is its own PIN: the last check that said so either way. One that says "unavailable" does not.
  bool _opensWithPin = false;
  bool _pinForgotten = false;

  @override
  bool get pinForgotten => _pinForgotten;

  @override
  Future<void> forget() async {
    // Read before the call: its answer may come after another check, which finds the PIN gone.
    final pin = _opensWithPin;
    try {
      await _channel.invokeMethod<void>('forget');
      if (pin) _pinForgotten = true;
    } on MissingPluginException {
      // A platform that keeps nothing about them.
    }
  }

  @override
  Future<BiometricOutcome> authenticate(String reason) async {
    final closed = pinDialogsClosed;
    try {
      final cancel = KeyTexts.of().text('cancelButton');
      var answer = await _channel.invokeMethod<String>('authenticate', {'reason': reason, 'cancel': cancel});
      if (answer == 'success') _opensWithPin = false;
      if (answer == 'pin_required') {
        _opensWithPin = true;
        // A Windows enrollment without Windows Hello: the app asks for its own PIN, and the TPM checks it.
        final pin = await askPin(create: false, reason: reason, closed: closed);
        if (pin == null) return BiometricOutcome.cancelled;
        answer = await _channel.invokeMethod<String>('authenticate', {'reason': reason, 'cancel': cancel, 'pin': pin});
      }
      // There is something to ask with again.
      if (answer == 'success') _pinForgotten = false;
      return switch (answer) {
        'success' => BiometricOutcome.success,
        'unclear' => BiometricOutcome.unclear,
        'cancelled' => BiometricOutcome.cancelled,
        'lockout' => BiometricOutcome.lockout,
        'none_enrolled' => BiometricOutcome.noneEnrolled,
        'unavailable' => BiometricOutcome.unavailable,
        _ => BiometricOutcome.failed,
      };
    } on Object {
      // Fails closed: an error is never a success.
      return BiometricOutcome.failed;
    }
  }
}
