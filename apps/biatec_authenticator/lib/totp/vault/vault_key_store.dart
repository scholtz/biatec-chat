import 'package:flutter/services.dart';

import '../../keys/key_texts.dart';

/// Which hardware key a value is sealed under.
enum VaultKeyPurpose {
  /// Issuer, label and parameters: listed without a biometric, so the Codes tab can show the accounts before the user proves anything.
  metadata,

  /// The seed of one account: every use needs the user's strong biometric, and the key is invalidated when the set of fingerprints or faces changes.
  secret,
}

/// Why the vault refused. The text never holds a secret, a name or a key.
class VaultException implements Exception {
  const VaultException(this.message);
  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// The biometric key was invalidated because the phone's biometrics changed (a finger or face was added or removed). Every read of a secret reports this; the vault file is left as it is, for a later restore.
class VaultBiometricsChanged extends VaultException {
  const VaultBiometricsChanged()
      : super('The phone\'s biometrics changed, so the vault key was '
            'invalidated.');
}

/// The user cancelled the biometric prompt, or it failed or is locked out. Nothing was read or written.
class VaultAuthFailed extends VaultException {
  const VaultAuthFailed() : super('The biometric check did not succeed.');
}

/// The biometric succeeded and the platform still does not open the key, without saying why (a phone that was last unlocked with a weaker face check, say). Nothing is lost: it may open after the phone was locked and unlocked with its PIN.
class VaultNotOpening extends VaultException {
  const VaultNotOpening() : super('The keystore does not open the key now.');
}

/// The vault file or one of its records is not what the vault wrote: changed, cut short, swapped, or an older version. Nothing from it is used.
class VaultCorrupt extends VaultException {
  const VaultCorrupt(super.message);
}

/// The file is an older version than the phone has seen (a restored copy).
class VaultRolledBack extends VaultCorrupt {
  const VaultRolledBack()
      : super('The vault file is older than a version already seen.');
}

/// The vault file was written by a newer version of the app. It is not damaged: nothing may be given up, and the app must be updated.
class VaultNewer extends VaultException {
  const VaultNewer() : super('The vault file is of a newer version.');
}

/// Hardware-backed AES-256-GCM, used by the vault to seal values.
///
/// The keys never leave the keystore. [seal] returns an opaque sealed value (on Android `nonce || ciphertext || tag`, on iOS an ECIES message) made with a fresh nonce inside the platform, never one the caller chose; [aad] is authenticated with it, so a sealed value only opens with the same [aad] it was sealed with. Opening a [VaultKeyPurpose.secret] value (and sealing one) needs the user's biometric.
///
/// The list a call returns is the caller's own and can be modified, so whoever opened a secret wipes it when done.
abstract class VaultKeyStore {
  Future<Uint8List> seal(
      VaultKeyPurpose purpose, Uint8List plaintext, Uint8List aad);

  /// Throws [VaultBiometricsChanged], [VaultAuthFailed] or [VaultCorrupt] (the tag did not match).
  Future<Uint8List> open(
      VaultKeyPurpose purpose, Uint8List sealed, Uint8List aad);

  /// The app locked: whatever the platform remembers of the last biometric (an authenticated context) is dropped, so the next secret read asks again.
  Future<void> endSession();

  /// Whether the secret key stopped working because the phone's biometrics changed. Asks the user for nothing.
  Future<bool> secretLost();

  /// Whether secrets may still be sealed with a key that the phone's PIN opens and a new fingerprint does not end: the key the first releases made on Android 9 and 10. [TotpVault.upgradeKeys] seals them again.
  Future<bool> hasWeakKey();

  /// [sealed], a secret of the weak key, sealed with the proper one; a value that already is comes back as it was. Asks for the biometric unless one was just given.
  Future<Uint8List> reseal(Uint8List sealed, Uint8List aad);

  /// Deletes the weak key. Whatever is still sealed with it is lost. With [sealedAgain] there are secrets that now open only with the proper key: the platform refuses unless that one is safely stored.
  Future<void> dropWeakKey({required bool sealedAgain});

  /// Removes both keys, for a reset. The vault file can no longer be opened afterwards.
  Future<void> deleteKeys();
}

/// Talks to the native vault key code over a platform channel.
///
/// The native side (`VaultPlugin.kt`, `VaultPlugin.swift`) implements `seal`, `open`, `secretLost`, `endSession` and `deleteKeys` (Android also `hasWeakKey`, `reseal` and `dropWeakKey`), each `seal` and `open` taking `purpose` (`metadata` or `secret`), `data`, `aad`, and the words of the prompt that opens the secret key, `title` and `cancel`, in the language of the app. It answers errors with the codes `biometrics_changed`, `auth_failed`, `not_opening` and `bad_data`.
class PlatformVaultKeyStore implements VaultKeyStore {
  const PlatformVaultKeyStore(
      [this._channel = const MethodChannel('io.biatec.authenticator/vault')]);

  final MethodChannel _channel;

  Future<Uint8List> _call(String method, VaultKeyPurpose purpose,
      Uint8List data, Uint8List aad) async {
    try {
      final texts = KeyTexts.of();
      final out = await _channel.invokeMethod<Uint8List>(method, {
        'purpose': purpose.name,
        'data': data,
        'aad': aad,
        'title': texts.text('unlockVault'),
        'cancel': texts.text('cancelButton'),
      });
      if (out == null) {
        // Says nothing about the value: it must not count as damaged.
        throw const VaultException('The keystore returned nothing.');
      }
      // The engine hands over a reply as a view that cannot be modified (seen on Android), and the caller has to be able to wipe an opened secret: it gets its own copy. What stays behind cannot be wiped from here: the engine's reply buffer, the arrays of the native side and the encoded message of a [seal] live until their memory is reused.
      return Uint8List.fromList(out);
    } on PlatformException catch (e) {
      // The platform message is dropped: it can name keys.
      switch (e.code) {
        case 'biometrics_changed':
          throw const VaultBiometricsChanged();
        case 'auth_failed':
          throw const VaultAuthFailed();
        case 'not_opening':
          throw const VaultNotOpening();
        case 'bad_data':
          throw const VaultCorrupt('A sealed value did not verify.');
        default:
          throw const VaultException('The keystore could not do that.');
      }
    }
  }

  @override
  Future<Uint8List> seal(
          VaultKeyPurpose purpose, Uint8List plaintext, Uint8List aad) =>
      _call('seal', purpose, plaintext, aad);

  @override
  Future<Uint8List> open(
          VaultKeyPurpose purpose, Uint8List sealed, Uint8List aad) =>
      _call('open', purpose, sealed, aad);

  Future<bool> _ask(String method) async {
    try {
      return await _channel.invokeMethod<bool>(method) ?? false;
    } on MissingPluginException {
      // iOS has no weak key, and a Windows build neither: its keys are not tied to the biometrics.
      return false;
    } on PlatformException catch (e) {
      if (e.code == 'not_opening') throw const VaultNotOpening();
      throw const VaultException('The keystore could not do that.');
    }
  }

  @override
  Future<bool> secretLost() => _ask('secretLost');

  @override
  Future<bool> hasWeakKey() => _ask('hasWeakKey');

  @override
  Future<Uint8List> reseal(Uint8List sealed, Uint8List aad) =>
      _call('reseal', VaultKeyPurpose.secret, sealed, aad);

  @override
  Future<void> dropWeakKey({required bool sealedAgain}) async {
    try {
      await _channel
          .invokeMethod<void>('dropWeakKey', {'sealedAgain': sealedAgain});
    } on PlatformException {
      throw const VaultException('The keystore could not do that.');
    }
  }

  @override
  Future<void> endSession() async {
    try {
      await _channel.invokeMethod('endSession');
    } on Object {
      // Nothing to end on a platform without the native side.
    }
  }

  @override
  Future<void> deleteKeys() async {
    try {
      await _channel.invokeMethod('deleteKeys');
    } on MissingPluginException {
      // A Windows build has no vault keys, so there is nothing to delete.
    } on PlatformException {
      throw const VaultException('The keystore could not do that.');
    }
  }
}
