import 'dart:typed_data';

import '../../lock/lock_controller.dart';
import '../../lock/lock_texts.dart';
import '../core/otp_account.dart';
import '../totp_texts.dart';
import '../vault/totp_vault.dart';
import '../vault/vault_key_store.dart';
import 'backup_files.dart';
import 'backup_format.dart';
import 'passphrase.dart';

/// Why a backup was not made or read, in words for the user. Never the passphrase, a name or a secret.
class BackupRefused implements Exception {
  const BackupRefused(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What opening a backup found: the accounts it would add, and how many the vault already has.
class ImportPreview {
  ImportPreview(this.toAdd, this.duplicates, {this.replaces = false});

  final List<OtpAccount> toAdd;
  final int duplicates;

  /// After a change of the phone's biometrics: the accounts on this phone cannot be opened any more, so [toAdd] replaces them. False: they stay, and [toAdd] joins them.
  final bool replaces;

  /// Wipes the decrypted accounts.
  void wipe() {
    for (final a in toAdd) {
      a.wipe();
    }
  }
}

/// Export and import of the encrypted backup. Both start with a fresh biometric; the passphrase is used for one derivation and is not kept. A saved seed reaches a file only through [BackupCodec]; nothing here shows it.
class BackupService {
  BackupService({
    required this.lock,
    required this.vault,
    required this.files,
    BackupCodec? codec,
    DateTime Function()? clock,
  })  : codec = codec ?? BackupCodec(),
        _clock = clock ?? DateTime.now;

  final LockController lock;
  final TotpVault vault;
  final BackupFiles files;
  final BackupCodec codec;
  final DateTime Function() _clock;

  /// Makes the backup of every account in the vault and offers it through the share sheet. Returns how many accounts it holds.
  Future<int> export(String passphrase, String confirmation) async {
    final verdict = Passphrase.check(passphrase, confirmation: confirmation);
    if (!verdict.accepted) throw BackupRefused(verdict.problem!);
    if (!await lock.reauthenticate(TotpTexts.of().text('exportReason'))) {
      throw BackupRefused(TotpTexts.of().text('exportAuthFailed'));
    }
    final infos = await vault.list();
    if (infos.isEmpty) {
      throw BackupRefused(TotpTexts.of().text('nothingToBackUp'));
    }
    final accounts = <OtpAccount>[];
    try {
      for (final info in infos) {
        accounts.add(await vault.readSecret(info.id));
      }
      final file = await codec.encrypt(accounts, passphrase);
      final offered = await files.share(file, BackupCodec.fileName(_clock()));
      if (!offered) {
        throw BackupRefused(TotpTexts.of().text('shareClosed'));
      }
      return accounts.length;
    } on VaultBiometricsChanged {
      // Noticed here first: the app closes as it does when the Codes tab or the unlock notices it.
      lock.markBiometricsChanged();
      rethrow;
    } finally {
      for (final a in accounts) {
        a.wipe();
      }
    }
  }

  /// Opens a backup the user picks: a fresh biometric first, then the picker, then the passphrase. Null when the picker was closed. [existing] are the accounts already in the app (for the duplicate count); the preview's accounts are the caller's to wipe.
  Future<ImportPreview?> open(String passphrase,
      {List<OtpAccount> existing = const []}) async {
    if (!await lock.reauthenticate(TotpTexts.of().text('restoreReason'))) {
      throw BackupRefused(TotpTexts.of().text('readAuthFailed'));
    }
    return _read(passphrase, existing);
  }

  /// The same as [open], for the screen shown after the phone's biometrics changed: the app is locked then, so the fresh biometric comes from the lock's own restore check.
  Future<ImportPreview?> openAfterBiometricsChanged(String passphrase) async {
    final bool replaces;
    try {
      if (!await lock.verifyForRestore()) {
        throw BackupRefused(TotpTexts.of().text('readAuthFailed'));
      }
      // Now, right after the biometric: later it would take another one.
      replaces = await _lost() || await _unreadable();
    } on VaultAuthFailed {
      throw BackupRefused(TotpTexts.of().text('readAuthFailed'));
    } on VaultNotOpening {
      throw BackupRefused(LockTexts.of().text('unclear'));
    } on KeysNotOpening {
      throw BackupRefused(LockTexts.of().text('unclear'));
    }
    return _read(passphrase, const [], replaces: replaces);
  }

  /// Whether the accounts on this phone cannot be opened any more. Throws when that is not known, unless it has not been known since before a restart: the user, who is told that such accounts are lost, then decides by going on.
  Future<bool> _lost() async {
    if (lock.givesUpKeys) return true;
    try {
      return await vault.secretsLost();
    } on VaultNotOpening {
      if (await lock.unclearLasts()) return true;
      rethrow;
    }
  }

  /// A damaged vault takes no account, so a restore replaces it as well.
  Future<bool> _unreadable() async {
    try {
      await vault.list();
      return false;
    } on VaultCorrupt {
      return true;
    }
  }

  /// Gives up the device keys and the history, and the vault if [reset]. Killed in between, the next start still knows that the biometrics changed: until the change is accepted, one sign of it is there.
  Future<void> _giveUp({required bool reset}) async {
    // Where nothing says that they changed, the device keys may be the last to say so later, and they go last.
    final vaultFirst = lock.givesUpKeys;
    if (reset && vaultFirst) await vault.resetAll();
    await lock.prepareToAccept();
    if (reset && !vaultFirst) await vault.resetAll();
  }

  Future<ImportPreview?> _read(String passphrase, List<OtpAccount> existing,
      {bool replaces = false}) async {
    final Uint8List? file = await files.pick();
    if (file == null) return null;
    final opened = await codec.decrypt(file, passphrase);
    final fresh = <OtpAccount>[];
    var duplicates = 0;
    for (final a in opened) {
      final already = existing.any((e) => !e.isWiped && a.isDuplicateOf(e)) ||
          fresh.any((e) => a.isDuplicateOf(e));
      if (already) {
        duplicates++;
        a.wipe();
      } else {
        fresh.add(a);
      }
    }
    return ImportPreview(fresh, duplicates, replaces: replaces);
  }

  /// After the biometrics changed: [preview]'s accounts are put into a new vault if the old one cannot be opened any more, else they are added to it, without those that are there already; and the app goes back to its lock screen. Returns how many were added.
  ///
  /// The preview is wiped only when every account was saved, so a failure part-way (a cancelled prompt, a full disk) can be retried from the same preview: each try starts again from an empty vault, or from what is there now. An empty backup is refused, so it can never leave the user with nothing.
  Future<int> restoreIntoFreshVault(ImportPreview preview) async {
    if (preview.toAdd.isEmpty) {
      throw BackupRefused(TotpTexts.of().text('nothingToRestore'));
    }
    // Read before anything is given up.
    final here = preview.replaces ? const <OtpAccount>[] : await _readable();
    var n = 0;
    try {
      await _giveUp(reset: preview.replaces);
      for (final a in preview.toAdd) {
        // What is here is never replaced: the same name with another secret is an account of its own.
        if (here.any(a.isDuplicateOf)) continue;
        await vault.add(a);
        n++;
      }
    } finally {
      for (final a in here) {
        a.wipe();
      }
    }
    // Before the preview goes, so a failure can be tried again.
    await lock.acceptBiometrics();
    preview.wipe();
    return n;
  }

  /// The accounts on this phone, with their secrets: the caller wipes them. A damaged one is like nothing in the backup, and stays.
  Future<List<OtpAccount>> _readable() async {
    final accounts = <OtpAccount>[];
    try {
      for (final info in await vault.list()) {
        try {
          accounts.add(await vault.readSecret(info.id));
        } on VaultCorrupt {
          continue;
        }
      }
      return accounts;
    } on Object {
      for (final a in accounts) {
        a.wipe();
      }
      rethrow;
    }
  }

  /// After the biometrics changed, without a backup file (or with nothing to restore): asks for a fresh biometric, gives up the accounts that cannot be opened any more, and lets the app open again. Accounts whose key still works are kept. False when the biometric was refused; nothing was changed then, and neither when it throws [KeysNotOpening] or [VaultNotOpening].
  Future<bool> continueWithoutBackup() async {
    if (!await lock.verifyForRestore(TotpTexts.of().text('continueReason'))) {
      return false;
    }
    await _giveUp(reset: await _lost());
    await lock.acceptBiometrics();
    return true;
  }
}
