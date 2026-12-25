import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../enrollment/enrollment_store.dart';
import '../keys/device_key_store.dart';
import '../lock/biometric_authenticator.dart';
import '../lock/lock_controller.dart';
import '../security/secure_storage.dart';
import '../security/windows_secure_storage.dart' show UnreadableStorage;
import '../totp/backup/backup_files.dart';
import '../totp/vault/vault_key_store.dart';
import '../totp/vault/vault_storage.dart';
import 'privacy_texts.dart';

/// Removes everything the app keeps in its secure storage (the keychain on iOS, encrypted preferences on Android): the enrollment, the history, the preferences, the vault's version counter.
abstract class SecureWipe {
  Future<void> deleteAll();
}

class DeviceBoundSecureWipe implements SecureWipe {
  const DeviceBoundSecureWipe([this._storage = deviceBoundStorage]);

  final FlutterSecureStorage _storage;

  @override
  Future<void> deleteAll() =>
      // Not beside a change of the history that is being saved: that would be written back after the erase.
      SecureStorageQueue.of(_storage).erase(_storage.deleteAll);
}

/// The result of an erase: what could not be removed, in words. Empty when everything went.
class EraseResult {
  const EraseResult(this.failed);

  final List<String> failed;

  bool get complete => failed.isEmpty;
}

/// "Erase everything on this phone": after a fresh biometric, deletes the copies of backup files, the "Stay connected" choice, the notifications, the two-factor accounts and their hardware keys and the device key; only when those are gone does it wipe the secure storage, then what the lock keeps, and sign the device out.
///
/// The order is the point. The alias of the device key lives in the storage that is wiped last, so a failure in the first steps leaves everything needed to try again. After any step that failed the app stays on the Privacy screen, says what is left and can be asked again: it is never signed out with something still on the phone. Every step can run again on what an earlier one left. What opens the app (on Windows its PIN) goes after the storage that holds the enrollment: stopped before that, the user can still open the app and repeat the erase; stopped after it, the next start is a first start. Without the device keys nothing can be approved in between. Each step has a time limit, and a step that runs out counts as failed. This removes data on the phone only: Biatec OIDC keeps its record of the device, which can no longer approve because its keys are gone.
class PhoneEraser {
  PhoneEraser({
    required this.lock,
    required this.vaultKeys,
    required this.vaultStorage,
    required this.vaultVersions,
    required this.deviceKeys,
    required this.enrollment,
    required this.secure,
    required this.backupFiles,
    this.forgetStayConnected,
    this.clearNotifications,
    this.afterWipe,
    this.stepTimeout = const Duration(seconds: 15),
  });

  final LockController lock;
  final VaultKeyStore vaultKeys;
  final VaultStorage vaultStorage;
  final VaultVersionStore vaultVersions;
  final DeviceKeyStore deviceKeys;
  final EnrollmentStore enrollment;
  final SecureWipe secure;

  /// Its copies in the app's temporary folders go. Files the user saved or sent are out of reach, and the Privacy screen says so.
  final BackupFiles backupFiles;

  /// Stops the Android service and forgets its choice and texts (`StayConnectedController.forget`).
  final Future<void> Function()? forgetStayConnected;

  /// Removes the notifications the app has shown.
  final Future<void> Function()? clearNotifications;

  /// Runs right after the secure storage was wiped, whatever the steps after it do, to put back what must outlive an erase (the lowest build Biatec OIDC accepts: erasing must not reopen a build that has to be updated).
  final Future<void> Function()? afterWipe;

  /// How long one step may take. A keystore that never answers must not hold the whole erase (and the screen) for good: the step counts as failed.
  final Duration stepTimeout;

  /// The secure storage was wiped: only what the lock keeps may be left, nothing that a fresh biometric protects.
  bool _wiped = false;

  /// A fresh biometric, or none when an earlier try already removed everything it protects and there is nothing left to ask with (the PIN of a Windows computer goes with what the lock keeps). While the phone can ask, it asks, also when the erase is repeated.
  Future<bool> _confirmed(String reason) async {
    if (_wiped) {
      final status = await lock.authenticator.status();
      if (status == BiometricStatus.noneEnrolled ||
          status == BiometricStatus.noHardware) {
        return true;
      }
      // A phone that says "unavailable" is busy or locked out, and is asked. Not a computer whose app PIN is gone; one with Windows Hello says "available".
      if (status == BiometricStatus.unavailable &&
          lock.authenticator.pinForgotten) {
        return true;
      }
    }
    return lock.reauthenticate(reason);
  }

  /// Null when the fresh biometric was refused (nothing was removed); otherwise what happened.
  ///
  /// What failed is named in the phone's language, the language of the Privacy screen that shows it.
  Future<EraseResult?> erase() async {
    final t = PrivacyTexts.of();
    if (!await _confirmed(t.text('eraseReason'))) return null;
    final failed = <String>[];
    Future<void> step(String what, Future<void> Function() run) async {
      try {
        await run().timeout(stepTimeout);
      } on Object {
        failed.add(what);
      }
    }

    // What is shown on screen goes first.
    try {
      lock.clearSecretsFromMemory();
    } on Object {
      failed.add(t.text('stepCodes'));
    }
    // First, so that nothing runs in the background that writes while the rest goes.
    if (forgetStayConnected != null) {
      await step(t.text('stepStayConnected'), forgetStayConnected!);
    }
    if (clearNotifications != null) {
      await step(t.text('stepNotifications'), clearNotifications!);
    }
    await step(t.text('stepBackups'), backupFiles.deleteCopies);
    await step(t.text('stepAccounts'), () async {
      // The counter as well: it lies in the storage that is wiped last, and without the file it would call the accounts missing, so damaged, while a later step still has to be repeated.
      try {
        await vaultVersions.write(0);
      } on UnreadableStorage {
        // Nothing can be read there any more, the counter neither. The storage itself is wiped below.
      } finally {
        await vaultStorage.delete();
      }
    });
    await step(t.text('stepVaultKeys'), () async {
      await vaultKeys.deleteKeys();
      await vaultKeys.endSession();
    });
    await step(t.text('stepDeviceKey'), () async {
      await deviceKeys.deleteKeys(keepLock: true);
      // The single key of an install from before the two keys, if there is one.
      try {
        final alias = await enrollment.readAlias();
        if (alias != null) await deviceKeys.deleteLegacyKey(alias);
      } on UnreadableStorage {
        // Only on Windows, which never had such a key.
      }
    });
    // Anything left means the alias and the enrollment stay, so that trying again can find the key.
    if (failed.isNotEmpty) return EraseResult(failed);
    await step(t.text('stepStorage'), secure.deleteAll);
    if (failed.isNotEmpty) return EraseResult(failed);
    _wiped = true;
    // At once: a later step that fails, or an app that is closed now, must not leave the phone without it.
    if (afterWipe != null) await step(t.text('stepUpdate'), afterWipe!);
    if (failed.isNotEmpty) return EraseResult(failed);
    // Only now: it opens the app, and tells a changed set of fingerprints, while there is something to protect.
    await step(t.text('stepLock'), lock.authenticator.forget);
    // Still on the Privacy screen, which says what is left: nobody would be told on the enrollment screen.
    if (failed.isNotEmpty) return EraseResult(failed);
    // Last: this is what moves the app to the enrollment screen.
    await step(t.text('stepEnrollment'), () async {
      await enrollment.clearAlias();
      await enrollment.clear();
    });
    // The next enrollment has something to protect again.
    if (failed.isEmpty) _wiped = false;
    return EraseResult(failed);
  }
}
