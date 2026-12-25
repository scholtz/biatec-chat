import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';

import '../security/pin_prompt.dart';
import 'key_security_level.dart';
import 'key_texts.dart';

/// What a device key is used for (protocol 1.1, `biatec_key_use`).
enum KeyUse {
  /// The approval key: bound to the operating system's biometric check for every signature. Signs `approve` receipts, settings changes and approvals of new devices.
  approve('approve'),

  /// The presence key: usable while the phone is unlocked, no prompt. Signs device proofs, `deny` and `code_failed` receipts.
  presence('presence');

  const KeyUse(this.wire);
  final String wire;
}

/// Public half of one device key, as the JWK the enrollment call sends.
class DeviceKey {
  const DeviceKey({
    required this.kid,
    required this.x,
    required this.y,
    required this.securityLevel,
    this.authBound = false,
    this.appGated = false,
  });

  /// The key's public half with a [kid] derived from it: a prefix for the use and the first 32 characters of the RFC 7638 thumbprint, so the
  /// kid is unique per key, stable across loads and needs no storage of its own.
  factory DeviceKey.fromParts(KeyUse use,
      {required String x,
      required String y,
      required KeySecurityLevel securityLevel,
      bool authBound = false,
      bool appGated = false}) {
    return DeviceKey(
      kid: 'biatec-${use.wire}-${jwkThumbprint(x, y).substring(0, 32)}',
      x: x,
      y: y,
      securityLevel: securityLevel,
      authBound: authBound,
      appGated: appGated,
    );
  }

  /// Identifier of the key on the server (the enrollment names it).
  final String kid;

  /// Base64url P-256 coordinates.
  final String x;
  final String y;

  /// Where the keystore says the private key lives (BCHAT-032).
  final KeySecurityLevel securityLevel;

  /// The keystore says the key needs the operating system's biometric check for every signature, and is invalidated when the biometrics change (read back from the key after it was created, never assumed). Only the approval key has it.
  final bool authBound;

  /// The key is not bound by the hardware to a biometric (see [authBound]) but the native key store uses it only behind the user's check, made by its own code in the same call that signs (a Windows build: Windows Hello in front of the TPM key, or the app's PIN, which the TPM checks). A weaker guarantee than [authBound], said as it is.
  final bool appGated;

  /// Whether this approval key is used only after the user's check, by either guarantee. Policy that asks "can this device approve" reads this.
  bool get gestureRequired => authBound || appGated;

  Map<String, String> toJwk() => {'kty': 'EC', 'crv': 'P-256', 'x': x, 'y': y};

  /// RFC 7638 thumbprint of the public key.
  String get thumbprint => jwkThumbprint(x, y);
}

/// RFC 7638 thumbprint of a P-256 public key: base64url of the SHA-256 of the JWK with its members in alphabetical order and no spaces.
String jwkThumbprint(String x, String y) {
  final json = '{"crv":"P-256","kty":"EC","x":${jsonEncode(x)},"y":${jsonEncode(y)}}';
  return base64Url.encode(sha256.convert(utf8.encode(json)).bytes).replaceAll('=', '');
}

/// Both device keys, created together (protocol 1.1, two keys per device).
class DeviceKeys {
  const DeviceKeys({required this.approval, required this.presence});

  final DeviceKey approval;
  final DeviceKey presence;
}

/// What the keystore says about this device's keys, without asking the user for anything.
enum KeysState {
  /// Both keys are there and usable.
  ok('ok'),

  /// The approval key was invalidated (a fingerprint or face was added, or the biometrics were removed), or is gone after it was made here. Approvals stop; Deny and the presence key still work. The device has to enroll again.
  approvalKeyInvalidated('approval_key_invalidated'),

  /// No keys (a new install, or one from before the two keys).
  missing('missing');

  const KeysState(this.wire);
  final String wire;

  /// An answer this app does not know is [missing]: it fails closed.
  static KeysState fromWire(Object? value) {
    for (final s in values) {
      if (s.wire == value) return s;
    }
    return missing;
  }
}

/// What the key store of this computer can do, read before anything is made (a desktop build). A phone is always [ready].
enum KeyStoreStatus {
  /// Keys can be made and used.
  ready,

  /// This computer has no key store that can hold the keys: neither a TPM nor the software key store of Windows.
  noTpm,
}

/// The user dismissed the biometric prompt (or pressed Cancel). Nothing was signed.
class KeyPromptCancelled implements Exception {
  const KeyPromptCancelled();
  @override
  String toString() => KeyTexts.of().text('cancelled');
}

/// The biometric prompt could not give a signature: [code] is `no_biometrics`, `locked_out`, `no_activity`, `prompt_active` (another approval prompt is open: try again) or `auth_failed`.
class KeyPromptFailed implements Exception {
  const KeyPromptFailed(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

/// The approval key was invalidated by a change of the phone's biometrics (or is gone). The key can never sign again.
class ApprovalKeyInvalidated implements Exception {
  const ApprovalKeyInvalidated();
  /// In the language of the device (T-251).
  static String get message => KeyTexts.of().text('invalidated');
  @override
  String toString() => message;
}

/// The device keys are not on this phone (a restore, or something removed them): nothing can be signed.
class ApprovalKeysMissing implements Exception {
  const ApprovalKeysMissing();
  /// In the language of the device (T-251).
  static String get message => KeyTexts.of().text('missing');
  @override
  String toString() => message;
}

/// The two hardware-backed device keys (Secure Enclave on iOS, StrongBox or the TEE on Android).
///
/// The private keys are generated inside the keystore and are never readable: the interface has no way to export them, only to sign.
///
///  * The **approval key** is created so that the operating system itself requires a strong biometric for every signature and invalidates the key when the biometrics change. [signApproval] is the only call that prompts, and the prompt and the signature are one operation: nothing in this app can sign with this key without the prompt, whatever the Dart side believes. There is no fallback to a software key or to the device PIN.
///  * The **presence key** is usable while the phone is unlocked and never prompts ([signPresence]).
///
/// The level each key got is reported in [DeviceKey.securityLevel] and [DeviceKey.authBound]; enrollment refuses keys that are not in hardware and an approval key that is not bound.
abstract class DeviceKeyStore {
  /// Whether this computer can hold and use the keys, without making any. Phones answer [KeyStoreStatus.ready]; a Windows build is ready with a TPM, and without one too (the keys are then kept by the Windows account, and the app warns the user); without Windows Hello it asks for a PIN of the app, so that is not a refusal either. Throws [MissingPluginException] on a platform that has no key store at all.
  Future<KeyStoreStatus> status();

  /// Creates both key pairs, or returns the existing ones. Throws [PlatformException] with code `insecure_key` when the keystore could not make a hardware key (for the approval key: bound to the biometrics) and `no_biometrics` when no strong biometric is enrolled on the phone.
  Future<DeviceKeys> generateKeys();

  /// Single-key mode: creates ONLY the prompt-free key (no approval key, no biometric requirement), or returns the existing one.
  Future<DeviceKey> generatePresenceKey();

  /// The prompt-free key of an install from BEFORE the two keys, under its old random alias (the alias is the key's kid). Null when there is none.
  Future<DeviceKey?> loadLegacy(String alias);

  /// Signs with that old key (ES256, raw r||s). Never prompts.
  Future<Uint8List> signLegacy(String alias, Uint8List data);

  /// The existing approval key, or null when there is none (never made, or gone).
  Future<DeviceKey?> loadApproval();

  /// The existing presence key, or null when there is none.
  Future<DeviceKey?> loadPresence();

  /// Whether the keys are usable, without a prompt.
  Future<KeysState> keysState();

  /// Signs [data] (ES256, raw r||s) with the presence key. Never prompts.
  Future<Uint8List> signPresence(Uint8List data);

  /// Signs [data] (ES256, raw r||s) with the approval key. The operating system asks the user for a strong biometric for this one signature, with [promptTitle] and [promptSubtitle] on the prompt. Throws [KeyPromptCancelled] when the user dismisses it, [ApprovalKeyInvalidated] when the key is invalidated and [KeyPromptFailed] for anything else.
  Future<Uint8List> signApproval(Uint8List data,
      {required String promptTitle, required String promptSubtitle});

  /// Removes both keys (after a failed enrollment, a sign-out or an erase). A Windows computer that uses the app's PIN loses that too, unless [keepLock]: an erase keeps what opens the app until the rest is gone (`BiometricAuthenticator.forget`).
  Future<void> deleteKeys({bool keepLock = false});

  /// Removes the single key of an install from before the two keys, by its alias.
  Future<void> deleteLegacyKey(String alias);
}

/// The value of the `use` argument of the channel call `load`: `approval` or `presence`. This is the CHANNEL vocabulary, which KeystorePlugin.kt and
/// KeystorePlugin.swift read; it is not the protocol's `biatec_key_use` ([KeyUse.wire] is `approve` or `presence`). `test/keys/device_key_store_test.dart` pins it.
String channelUse(KeyUse use) => use == KeyUse.approve ? 'approval' : 'presence';

/// Talks to the native keystore code over a platform channel.
///
/// The native side (`KeystorePlugin` for Android and iOS, `key_channels.cpp` for Windows, which also answers `probe`) implements `generateKeys`, `load` (argument `use`), `keysState`, `signPresence`, `signApproval` (arguments `data`, `title`, `subtitle`, and on Windows `pin` after the answer `pin_required`, as for `generateKeys` and `generatePresence`), `deleteKeys` (on Windows with `keepLock`, which leaves the app's PIN) and `delete` (argument `alias`, for the single key of old installs). A key is `{x, y, securityLevel, authBound, appGated}` (coordinates base64url, level as in [KeySecurityLevel.wire]).
class PlatformDeviceKeyStore implements DeviceKeyStore {
  const PlatformDeviceKeyStore(
      [this._channel =
          const MethodChannel('io.biatec.authenticator/keystore')]);

  final MethodChannel _channel;

  @override
  Future<KeyStoreStatus> status() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('probe');
      final map = (raw as Map).cast<String, Object?>();
      // Only an explicit yes counts: an answer this app does not understand is not "ready".
      // A computer without a usable TPM keeps the keys in the software key store of Windows (`software`), with a warning for the user.
      if (map['tpm'] != true && map['software'] != true) return KeyStoreStatus.noTpm;
      // Windows Hello is not needed: where it cannot be used, the native side asks for a PIN of the app that the key store checks.
      return KeyStoreStatus.ready;
    } on MissingPluginException {
      // A phone's plugin has no `probe`: its plain `keysState` read says whether there is a key store (and throws MissingPluginException when there is none).
      await _channel.invokeMethod<Object?>('keysState');
      return KeyStoreStatus.ready;
    }
  }

  DeviceKey _parse(Object? raw, KeyUse use) {
    try {
      final map = (raw as Map).cast<String, Object?>();
      return DeviceKey.fromParts(
        use,
        x: map['x'] as String,
        y: map['y'] as String,
        securityLevel: KeySecurityLevel.fromWire(map['securityLevel']),
        // Only an explicit true counts, and only the approval key can be bound.
        authBound: use == KeyUse.approve && map['authBound'] == true,
        // Only a Windows key store can say this (its approval check is the app's own); on a phone the hardware binds the gesture or the key is not accepted.
        appGated: use == KeyUse.approve && map['appGated'] == true && defaultTargetPlatform == TargetPlatform.windows,
      );
    } on Object {
      throw const FormatException('The keystore returned malformed key data.');
    }
  }

  /// Makes keys with [method]. A Windows computer without Windows Hello answers `pin_required`: the user is asked for a new PIN of the app and the call is made
  /// again with it (the key store checks it from then on). No PIN chosen is `cancelled`, and nothing was made.
  Future<Object?> _generate(String method) async {
    try {
      return await _channel.invokeMethod<Object?>(method);
    } on PlatformException catch (e) {
      if (e.code != 'pin_required') rethrow;
      final pin = await askPin(create: true);
      if (pin == null) throw PlatformException(code: 'cancelled', message: 'No PIN was chosen.'); // l10n-ignore: the code is read, not the message
      return _channel.invokeMethod<Object?>(method, {'pin': pin});
    }
  }

  @override
  Future<DeviceKeys> generateKeys() async {
    final raw = await _generate('generateKeys');
    try {
      final map = (raw as Map).cast<String, Object?>();
      return DeviceKeys(
        approval: _parse(map['approval'], KeyUse.approve),
        presence: _parse(map['presence'], KeyUse.presence),
      );
    } on FormatException {
      rethrow;
    } on Object {
      throw const FormatException('The keystore returned malformed key data.');
    }
  }

  Future<DeviceKey?> _load(KeyUse use) async {
    final raw =
        await _channel.invokeMethod<Object?>('load', {'use': channelUse(use)});
    return raw == null ? null : _parse(raw, use);
  }

  @override
  Future<DeviceKey> generatePresenceKey() async =>
      _parse(await _generate('generatePresence'), KeyUse.presence);

  @override
  Future<DeviceKey?> loadLegacy(String alias) async {
    final raw = await _channel.invokeMethod<Object?>('loadLegacy', {'alias': alias});
    if (raw == null) return null;
    final key = _parse(raw, KeyUse.presence);
    // The old key's kid is its alias, not a derived one.
    return DeviceKey(
        kid: alias, x: key.x, y: key.y, securityLevel: key.securityLevel);
  }

  @override
  Future<Uint8List> signLegacy(String alias, Uint8List data) async {
    try {
      final raw = await _channel
          .invokeMethod<Uint8List>('signLegacy', {'alias': alias, 'data': data});
      return raw!;
    } on PlatformException catch (e) {
      throw await _presenceProblem(e);
    }
  }

  @override
  Future<DeviceKey?> loadApproval() => _load(KeyUse.approve);

  @override
  Future<DeviceKey?> loadPresence() => _load(KeyUse.presence);

  @override
  Future<KeysState> keysState() async => KeysState.fromWire(
      await _channel.invokeMethod<Object?>('keysState'));

  @override
  Future<Uint8List> signPresence(Uint8List data) async {
    try {
      final raw =
          await _channel.invokeMethod<Uint8List>('signPresence', {'data': data});
      return raw!;
    } on PlatformException catch (e) {
      throw await _presenceProblem(e);
    }
  }

  /// Why the key that never prompts did not sign. A key that is gone cannot sign by trying again: the device has to enroll again. Nothing is deleted here.
  Future<Exception> _presenceProblem(PlatformException e) async {
    final couldNotSign = KeyPromptFailed('auth_failed', KeyTexts.of().text('couldNotSign'));
    switch (e.code) {
      // Windows: the key is not there.
      case 'key_missing':
        return const ApprovalKeysMissing();
      // The phones. iOS says it for every key it cannot read, so the state of the keys is asked: only when that is not good either is the key called gone.
      // `approval_key_invalidated` counts too: a restore can keep the mark that there was an approval key, and that state needs a new enrollment as well.
      case 'no_key':
        try {
          return await keysState() == KeysState.ok ? couldNotSign : const ApprovalKeysMissing();
        } on Object {
          return couldNotSign; // The key store gave no answer: nothing is known to be gone.
        }
      case 'phone_locked':
        return KeyPromptFailed(e.code, _promptProblem(e.code));
      // The Windows key store: a refusal of the TPM, said without its internal status.
      case 'sign_failed':
      case 'key_failed':
      case 'no_tpm':
        return couldNotSign;
    }
    return e;
  }

  /// What the user is told about a prompt that gave no signature, in the app's language. The platform's own message is for the log and is always English.
  static String _promptProblem(String code) => KeyTexts.of().text(switch (code) {
        'no_biometrics' => 'noBiometrics',
        'locked_out' => defaultTargetPlatform == TargetPlatform.windows
            ? 'lockedOutComputer'
            : 'lockedOut',
        'no_activity' => 'noScreen',
        'prompt_active' => 'promptActive',
        'phone_locked' => 'phoneLocked',
        _ => 'checkFailed',
      });

  @override
  Future<Uint8List> signApproval(Uint8List data,
      {required String promptTitle, required String promptSubtitle}) async {
    Future<Uint8List?> sign(String? pin) => _channel.invokeMethod<Uint8List>('signApproval',
        {
          'data': data,
          'title': promptTitle,
          'subtitle': promptSubtitle,
          'cancel': KeyTexts.of().text('cancelButton'),
          if (pin != null) 'pin': pin,
        });
    final closed = pinDialogsClosed;
    try {
      try {
        return (await sign(null))!;
      } on PlatformException catch (e) {
        // A Windows enrollment that uses the PIN of the app: the user is asked for it, and the TPM checks it in the call that signs.
        if (e.code != 'pin_required') rethrow;
        final pin = await askPin(create: false, reason: '$promptTitle\n$promptSubtitle'.trim(), closed: closed);
        if (pin == null) throw const KeyPromptCancelled();
        return (await sign(pin))!;
      }
    } on PlatformException catch (e) {
      switch (e.code) {
        case 'cancelled':
          throw const KeyPromptCancelled();
        case 'approval_key_invalidated':
          throw const ApprovalKeyInvalidated();
        case 'no_biometrics':
        case 'locked_out':
        case 'no_activity':
        case 'prompt_active':
        case 'phone_locked':
        case 'auth_failed':
          throw KeyPromptFailed(e.code, _promptProblem(e.code));
        // The Windows key store could not sign (the TPM refused, or the key vanished between the check and the signature): a plain failure, never its internal status.
        case 'key_missing':
        // Android and iOS: said only when the key store answered that there is no such key.
        case 'no_key':
          // The same answer as for a vanished presence key: the keys are gone and the device has to enroll again.
          throw const ApprovalKeysMissing();
        case 'sign_failed':
        case 'key_failed':
        case 'no_tpm':
          throw KeyPromptFailed('auth_failed', KeyTexts.of().text('couldNotSign'));
      }
      rethrow;
    }
  }

  @override
  Future<void> deleteKeys({bool keepLock = false}) => _channel.invokeMethod(
      'deleteKeys', keepLock ? {'keepLock': true} : null);

  @override
  Future<void> deleteLegacyKey(String alias) =>
      _channel.invokeMethod('delete', {'alias': alias});
}
