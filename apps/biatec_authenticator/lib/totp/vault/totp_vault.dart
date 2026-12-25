import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/otp_account.dart';
import '../totp_texts.dart';
import 'vault_key_store.dart';
import 'vault_storage.dart';

/// What the vault lists for an account: everything but the secret. Needs no biometric.
class VaultAccountInfo {
  const VaultAccountInfo({
    required this.id,
    required this.issuer,
    required this.label,
    required this.algorithm,
    required this.digits,
    required this.period,
    required this.type,
    required this.counter,
  });

  final String id;
  final String issuer;
  final String label;
  final OtpAlgorithm algorithm;
  final int digits;
  final int period;
  final OtpType type;
  final int counter;

  /// Names no issuer or label: they are usually an email address.
  @override
  String toString() => 'VaultAccountInfo(id $id, ${type.name})';
}

class _Entry {
  _Entry(this.info, this.record);
  final VaultAccountInfo info;

  /// The sealed secret, as stored.
  final Uint8List record;
}

class _State {
  _State(this.version, this.entries, {this.damage});
  final int version;
  final List<_Entry> entries;

  /// What is wrong with the file. [entries] are then the ones that are still whole.
  final VaultCorrupt? damage;
}

/// The encrypted store of two-factor accounts.
///
/// Each secret is sealed on its own under the hardware secret key (a biometric to add or read one) with the account id as associated data, so a record cannot be moved to another account. Issuer, label and parameters are sealed together in an index under the metadata key (no biometric), which also carries a digest of every record, and is bound to the file's version number. The version is mirrored in [VaultVersionStore], so a file that is changed, cut short, swapped or replaced by an older one is refused, never decrypted. Writes are atomic.
///
/// Nothing here logs, prints or puts a secret in an exception. Secrets that pass through are wiped when the call is done.
class TotpVault {
  TotpVault({
    required this.keys,
    required this.storage,
    required this.versions,
    Random? random,
    this.promptTimeout = const Duration(minutes: 2),
  }) : _random = random ?? Random.secure();

  final VaultKeyStore keys;
  final VaultStorage storage;
  final VaultVersionStore versions;
  final Random _random;

  /// How long a biometric prompt may stay open. A prompt that never answers (the screen was destroyed under it) must not hold the queue for good, so the metadata calls behind it still run.
  final Duration promptTimeout;

  static const _format = 1;

  // One operation at a time: each reads the file and writes the next version.
  Future<void> _tail = Future.value();

  Future<T> _serial<T>(Future<T> Function() op) {
    final done = _tail.then((_) => op());
    _tail = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  /// Asked right before each call that may open a prompt: false (the app is locked) and nothing is asked. The app sets it (`CodesServices`).
  bool Function() mayPrompt = () => true;

  Future<Uint8List> _prompted(Future<Uint8List> Function() op) async {
    if (!mayPrompt()) throw const VaultAuthFailed();
    final running = op();
    return running.timeout(
      promptTimeout,
      onTimeout: () {
        // Nobody waits for a secret that comes after that.
        unawaited(running.then<void>((late) => late.fillRange(0, late.length, 0),
            onError: (Object _) {}));
        throw const VaultAuthFailed();
      },
    );
  }

  Uint8List _indexAad(int version) =>
      Uint8List.fromList(utf8.encode('biatec.vault.index.v1|$version'));

  Uint8List _recordAad(String id) =>
      Uint8List.fromList(utf8.encode('biatec.vault.secret.v1|$id'));

  String _newId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  String _digest(Uint8List record) =>
      base64.encode(sha256.convert(record).bytes);

  // ---- reading and writing the file ----

  Future<_State> _load() async {
    final state = await _inspect();
    final damage = state.damage;
    if (damage != null) throw damage;
    return state;
  }

  /// Reads the file, and what is still whole of a damaged one: the accounts that the index lists and whose record is the one it names. Nothing is trusted that does not verify, so of a file whose index does not, or of an older one, that is nothing. Throws [VaultNewer] for a file this version of the app cannot read.
  Future<_State> _inspect() async {
    final bytes = await storage.read();
    final seen = await versions.read();
    _State nothing(VaultCorrupt damage) => _State(seen, [], damage: damage);
    if (bytes == null) {
      if (seen > 0) return nothing(const VaultCorrupt('The vault file is missing.'));
      return _State(0, []);
    }
    final int version;
    final Uint8List sealedIndex;
    final Map<String, Object?> records;
    try {
      final file =
          (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
      final format = file['format'];
      if (format is int && format > _format) throw const VaultNewer();
      if (format != _format) throw const FormatException();
      version = file['version'] as int;
      sealedIndex = base64.decode(file['index'] as String);
      records = (file['records'] as Map).cast<String, Object?>();
    } on VaultNewer {
      rethrow;
    } on Object {
      return nothing(const VaultCorrupt('The vault file is damaged.'));
    }
    if (version < seen) return nothing(const VaultRolledBack());
    final Uint8List plain;
    try {
      plain = await keys.open(
          VaultKeyPurpose.metadata, sealedIndex, _indexAad(version));
    } on VaultCorrupt {
      return nothing(const VaultCorrupt('The vault index did not verify.'));
    }
    var whole = true;
    try {
      final index =
          (jsonDecode(utf8.decode(plain)) as Map).cast<String, Object?>();
      final entries = <_Entry>[];
      final ids = <String>{};
      for (final raw in (index['accounts'] as List)) {
        final a = (raw as Map).cast<String, Object?>();
        final id = a['id'] as String;
        if (!ids.add(id)) throw const FormatException();
        final record = _recordOf(records[id]);
        if (record == null || _digest(record) != a['digest']) {
          whole = false;
          continue;
        }
        entries.add(_Entry(
            VaultAccountInfo(
              id: id,
              issuer: a['issuer'] as String,
              label: a['label'] as String,
              algorithm: OtpAlgorithm.values.byName(a['algorithm'] as String),
              digits: a['digits'] as int,
              period: a['period'] as int,
              type: OtpType.values.byName(a['type'] as String),
              counter: a['counter'] as int,
            ),
            record));
      }
      // A record the index does not list was added from outside.
      if (records.keys.any((k) => !ids.contains(k))) whole = false;
      return _State(version, entries,
          damage: whole ? null : const VaultCorrupt('The vault is damaged.'));
    } on Object {
      return nothing(const VaultCorrupt('The vault is damaged.'));
    }
  }

  static Uint8List? _recordOf(Object? stored) {
    try {
      return Uint8List.fromList(base64.decode(stored as String));
    } on Object {
      return null;
    }
  }

  Future<void> _save(_State state, List<_Entry> entries) async {
    final version = state.version + 1;
    final index = utf8.encode(jsonEncode({
      'accounts': [
        for (final e in entries)
          {
            'id': e.info.id,
            'issuer': e.info.issuer,
            'label': e.info.label,
            'algorithm': e.info.algorithm.name,
            'digits': e.info.digits,
            'period': e.info.period,
            'type': e.info.type.name,
            'counter': e.info.counter,
            'digest': _digest(e.record),
          }
      ]
    }));
    final sealedIndex = await keys.seal(VaultKeyPurpose.metadata,
        Uint8List.fromList(index), _indexAad(version));
    final file = utf8.encode(jsonEncode({
      'format': _format,
      'version': version,
      'index': base64.encode(sealedIndex),
      'records': {for (final e in entries) e.info.id: base64.encode(e.record)},
    }));
    // The file first, then the counter: a crash between them leaves a file newer than the counter, which is fine; the other order would call the previous file a rollback.
    await storage.write(Uint8List.fromList(file));
    await versions.write(version);
  }

  // ---- the API ----

  /// Replaces the vault with an empty one: the file goes, the version counter starts again and both hardware keys are deleted (new ones are made when the first account is added). For restoring a backup after the phone's biometrics changed and the old keys stopped working. Nothing that was in the old vault is kept.
  ///
  /// The counter goes first: cut off after it, the old vault is still whole and nothing was given up; the other order would leave a vault that is "missing".
  Future<void> resetAll() => _serial(() async {
        await versions.write(0);
        await storage.delete();
        await keys.deleteKeys();
        await keys.endSession();
      });

  /// Whether a secret cannot be opened any more because the phone's biometrics changed: what the keystore says, and else each secret is tried, so an account that nothing opens never keeps the app closed. Call it right after a successful biometric, or it asks for one.
  ///
  /// Throws when that cannot be told now ([VaultNotOpening], a refused biometric): then it is not known, and nothing may be given up.
  Future<bool> secretsLost() => _serial(() async {
        if (await keys.secretLost()) return true;
        try {
          // Of a damaged vault, what is whole: it is not lost for being damaged. The Codes tab says what is wrong and offers the way on.
          for (final e in (await _inspect()).entries) {
            final secret = await _openWhole(e);
            secret?.fillRange(0, secret.length, 0);
          }
        } on VaultBiometricsChanged {
          return true;
        }
        return false;
      });

  /// The secret of [e], or null when its record is damaged. Any other failure is not a damage, and is thrown.
  Future<Uint8List?> _openWhole(_Entry e) async {
    try {
      return await _prompted(() =>
          keys.open(VaultKeyPurpose.secret, e.record, _recordAad(e.info.id)));
    } on VaultCorrupt {
      return null;
    }
  }

  /// The accounts that still open, with their secrets, also those of a damaged vault. The caller wipes them. Throws when that cannot be told now (a refused biometric, a keystore that does not answer).
  Future<List<OtpAccount>> readable() => _serial(() async {
        final accounts = <OtpAccount>[];
        try {
          for (final e in (await _inspect()).entries) {
            final secret = await _openWhole(e);
            if (secret == null) continue;
            try {
              accounts.add(_account(e.info, secret));
            } finally {
              secret.fillRange(0, secret.length, 0);
            }
          }
          return accounts;
        } on Object {
          for (final a in accounts) {
            a.wipe();
          }
          rethrow;
        }
      });

  /// Makes a damaged vault one that can be used again: every account that still opens is kept, what is damaged is given up. True when something was damaged; a vault that is whole is not touched.
  ///
  /// Whether it is damaged is looked at anew here, and only a value that does not verify counts: when the keystore does not answer, or the biometric is refused, this throws and nothing has changed. The new vault takes the place of the damaged one in one write; no key is deleted. Cut off before it, the damaged vault is still there; cut off after it, the new one is.
  Future<bool> startOver() => _serial(() async {
        final state = await _inspect();
        final keep = <_Entry>[];
        for (final e in state.entries) {
          final secret = await _openWhole(e);
          if (secret == null) continue;
          secret.fillRange(0, secret.length, 0);
          keep.add(e);
        }
        if (state.damage == null && keep.length == state.entries.length) {
          return false;
        }
        await _save(state, keep);
        return true;
      });

  /// Moves the secrets of a phone with Android 9 or 10 from the key the first releases made there, which the phone's PIN opens too, to a proper one, and deletes the old key.
  ///
  /// Every secret is opened and sealed again, then the file is written once, and only then does the old key go. Cut off before the write, the old file and its key are still there; cut off after it, the next run finds nothing left to seal and deletes the key. An account whose biometric is refused stops it: nothing was changed, and the next unlock tries again. Nothing to do costs one question to the keystore.
  Future<void> upgradeKeys() => _serial(() async {
        if (!await keys.hasWeakKey()) return;
        final state = await _load();
        final next = <_Entry>[];
        var changed = false;
        for (final e in state.entries) {
          final record =
              await _prompted(() => keys.reseal(e.record, _recordAad(e.info.id)));
          changed = changed || _digest(record) != _digest(e.record);
          next.add(_Entry(e.info, record));
        }
        if (changed) await _save(state, next);
        // What is on the disk is what counts: the old key is the last way to anything that did not get there.
        final saved = {
          for (final e in (await _load()).entries) e.info.id: _digest(e.record)
        };
        if (next.any((e) => saved[e.info.id] != _digest(e.record))) {
          throw const VaultCorrupt('The accounts were not saved.');
        }
        await keys.dropWeakKey(sealedAgain: next.isNotEmpty);
      });

  /// The accounts in their order, without secrets. Needs no biometric.
  Future<List<VaultAccountInfo>> list() =>
      _serial(() async => [for (final e in (await _load()).entries) e.info]);

  /// Stores [account] (the secret key is used, which asks for a biometric on Android; iOS seals with the public half and asks only when a secret is read) and returns what was stored, with its new id. The caller wipes its own account.
  Future<VaultAccountInfo> add(OtpAccount account) => _serial(() async {
        final state = await _load();
        final id = _newId();
        final secret = account.copySecret();
        final Uint8List record;
        try {
          record = await _prompted(
              () => keys.seal(VaultKeyPurpose.secret, secret, _recordAad(id)));
        } finally {
          secret.fillRange(0, secret.length, 0);
        }
        final info = VaultAccountInfo(
          id: id,
          issuer: account.issuer,
          label: account.label,
          algorithm: account.algorithm,
          digits: account.digits,
          period: account.period,
          type: account.type,
          counter: account.counter,
        );
        await _save(state, [...state.entries, _Entry(info, record)]);
        return info;
      });

  /// The account with its secret (a biometric is asked). The caller calls [OtpAccount.wipe] when done. Throws [VaultBiometricsChanged] when the biometric key was invalidated.
  Future<OtpAccount> readSecret(String id) => _serial(() async {
        final state = await _load();
        final entry = _find(state, id);
        final secret = await _prompted(
            () => keys.open(VaultKeyPurpose.secret, entry.record, _recordAad(id)));
        try {
          return _account(entry.info, secret);
        } finally {
          secret.fillRange(0, secret.length, 0);
        }
      });

  OtpAccount _account(VaultAccountInfo i, Uint8List secret) => OtpAccount(
        issuer: i.issuer,
        label: i.label,
        secret: secret,
        algorithm: i.algorithm,
        digits: i.digits,
        period: i.period,
        type: i.type,
        counter: i.counter,
        id: i.id,
      );

  _Entry _find(_State state, String id) {
    for (final e in state.entries) {
      if (e.info.id == id) return e;
    }
    throw ArgumentError('No such account.');
  }

  VaultAccountInfo _with(VaultAccountInfo i,
          {String? issuer, String? label, int? counter}) =>
      VaultAccountInfo(
        id: i.id,
        issuer: issuer ?? i.issuer,
        label: label ?? i.label,
        algorithm: i.algorithm,
        digits: i.digits,
        period: i.period,
        type: i.type,
        counter: counter ?? i.counter,
      );

  /// Renames an account. Needs no biometric.
  Future<VaultAccountInfo> update(String id, {String? issuer, String? label}) =>
      _serial(() async {
        final state = await _load();
        final entry = _find(state, id);
        final i = OtpLimits.normalizeName(issuer ?? entry.info.issuer);
        final l = OtpLimits.normalizeName(label ?? entry.info.label);
        if (l.isEmpty ||
            i.length > OtpLimits.maxTextLength ||
            l.length > OtpLimits.maxTextLength ||
            OtpLimits.hasUnsafeCharacters(i) ||
            OtpLimits.hasUnsafeCharacters(l)) {
          throw OtpAccountException(
              OtpAccountProblem.name, TotpTexts.of().text('nameNotAllowed'));
        }
        final next = _with(entry.info, issuer: i, label: l);
        await _save(state, [
          for (final e in state.entries)
            if (e.info.id == id) _Entry(next, e.record) else e
        ]);
        return next;
      });

  /// Removes an account. Needs no biometric.
  Future<void> delete(String id) => _serial(() async {
        final state = await _load();
        _find(state, id);
        await _save(state, [
          for (final e in state.entries)
            if (e.info.id != id) e
        ]);
      });

  /// Puts the accounts in [ids] order, which must list every account once.
  Future<void> reorder(List<String> ids) => _serial(() async {
        final state = await _load();
        final byId = {for (final e in state.entries) e.info.id: e};
        if (ids.length != byId.length ||
            ids.toSet().length != ids.length ||
            ids.any((i) => !byId.containsKey(i))) {
          throw ArgumentError('The order must list every account once.');
        }
        await _save(state, [for (final i in ids) byId[i]!]);
      });

  /// Moves a counter-based account to its next counter and returns it. Needs no biometric: the counter is not secret.
  Future<int> incrementCounter(String id) => _serial(() async {
        final state = await _load();
        final entry = _find(state, id);
        if (entry.info.type != OtpType.hotp) {
          throw ArgumentError('Only a counter-based account has a counter.');
        }
        final next = entry.info.counter + 1;
        if (!OtpLimits.validCounter(next)) {
          throw OtpAccountException(
              OtpAccountProblem.counter, OtpLimits.counterMessage);
        }
        final info = _with(entry.info, counter: next);
        await _save(state, [
          for (final e in state.entries)
            if (e.info.id == id) _Entry(info, e.record) else e
        ]);
        return next;
      });
}
