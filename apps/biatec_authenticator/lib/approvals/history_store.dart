import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../security/secure_storage.dart';

/// The receipt as the history keeps it: the code the user typed (`signed.binding_code`) is a one-time secret of that request and has no
/// use afterwards, so it is not stored; the entry says so (`redacted`). Everything else, the signature included, is kept. The stored copy is for
/// reading: it no longer verifies against its signature (the signed bytes held the code), and the `redacted` note is not signed. Biatec OIDC
/// holds the receipt that verifies.
Map<String, Object?> redactReceipt(Map<String, Object?> receipt) {
  final signed = receipt['signed'];
  if (signed is! Map || !signed.containsKey('binding_code')) return receipt;
  return {
    ...receipt,
    'signed': {...signed.cast<String, Object?>()}..remove('binding_code'),
    'redacted': const ['signed.binding_code'],
  };
}

/// One decision this device signed and Biatec OIDC accepted, with the signed
/// receipt (without the one-time binding code, see [redactReceipt]) so the
/// user can look at what was signed.
class HistoryEntry {
  const HistoryEntry({
    required this.authReqId,
    required this.decision,
    required this.summary,
    required this.clientLabel,
    required this.decidedAt,
    required this.receipt,
  });

  final String authReqId;

  /// `approve`, `deny` or `code_failed`.
  final String decision;

  /// One line describing the action, as shown on the card.
  final String summary;
  final String clientLabel;
  final DateTime decidedAt;
  final Map<String, Object?> receipt;

  Map<String, Object?> toJson() => {
        'auth_req_id': authReqId,
        'decision': decision,
        'summary': summary,
        'client': clientLabel,
        'decided_at': decidedAt.toUtc().millisecondsSinceEpoch,
        'receipt': receipt,
      };

  factory HistoryEntry.fromJson(Map<String, Object?> json) => HistoryEntry(
        authReqId: json['auth_req_id'] as String,
        decision: json['decision'] as String,
        summary: json['summary'] as String,
        clientLabel: json['client'] as String,
        decidedAt: DateTime.fromMillisecondsSinceEpoch(
            json['decided_at'] as int,
            isUtc: true),
        // Entries written before the code was dropped lose it here, and on disk at the next write.
        receipt:
            redactReceipt((json['receipt'] as Map).cast<String, Object?>()),
      );

  /// This entry with the binding code removed from its receipt.
  HistoryEntry redacted() => HistoryEntry(
        authReqId: authReqId,
        decision: decision,
        summary: summary,
        clientLabel: clientLabel,
        decidedAt: decidedAt,
        receipt: redactReceipt(receipt),
      );
}

/// Local approval history, newest first, capped at [maxEntries].
abstract class HistoryStore {
  static const maxEntries = 100;

  Future<List<HistoryEntry>> read();

  /// How often this store was erased. Read it when a decision begins and give it to [add] when the decision is through.
  int get erases;

  /// Adds [entry]. With [erases], nothing is added when the store was erased since: a decision that was still on its way does not come back after "Erase
  /// everything on this phone".
  Future<void> add(HistoryEntry entry, {int? erases});
}

List<HistoryEntry> _prepend(List<HistoryEntry> list, HistoryEntry e) => [
      e.redacted(),
      ...list.where((x) => x.authReqId != e.authReqId),
    ].take(HistoryStore.maxEntries).toList();

/// The history in the secure storage, as one value.
///
/// Every change reads the whole list and writes it back, so changes go one after another through [SecureStorageQueue], shared by all stores over the same
/// storage. Only the app itself keeps a history: the background service (`stayConnectedMain`) runs in an isolate of its own and has none (a test checks it).
///
/// One change is one write of the whole list, so an app that is closed between its steps keeps the old list or the new one. Whether a write that is cut off half way
/// can leave a damaged value is up to the platform's storage; a damaged list reads as empty and the next decision starts a new one.
class SecureHistoryStore implements HistoryStore {
  SecureHistoryStore([FlutterSecureStorage? storage])
      : _storage = storage ?? deviceBoundStorage;

  static const _key = historyStorageKey;
  final FlutterSecureStorage _storage;

  SecureStorageQueue get _queue => SecureStorageQueue.of(_storage);

  @override
  int get erases => _queue.erases;

  /// Not in the queue: a read never waits for a write that hangs.
  @override
  Future<List<HistoryEntry>> read() async {
    final (list, holdsCode) = _parse(await _storage.read(key: _key));
    if (holdsCode) {
      try {
        await _change((list) => list, onlyIfCode: true);
      } on Object {
        // The storage is full or locked. The list is still good, and the next read tries again.
      }
    }
    return list;
  }

  @override
  Future<void> add(HistoryEntry entry, {int? erases}) =>
      _change((list) => _prepend(list, entry), erases: erases);

  /// Reads the list as it is now, changes it and writes it back, with nothing else in between. [onlyIfCode]: writes only when a binding code is still stored
  /// (another change may have removed it meanwhile).
  Future<void> _change(List<HistoryEntry> Function(List<HistoryEntry>) change,
      {int? erases, bool onlyIfCode = false}) {
    final since = erases ?? this.erases;
    return _queue.run(() async {
      if (this.erases != since) return;
      final (list, holdsCode) = _parse(await _storage.read(key: _key));
      if (onlyIfCode && !holdsCode) return;
      await _queue.write(
          _storage, _key, jsonEncode([for (final e in change(list)) e.toJson()]),
          since: since);
    });
  }

  /// The entries of the stored value, and whether it still holds a binding code (an entry from before the code was dropped, or one that cannot be read).
  static (List<HistoryEntry>, bool) _parse(String? raw) {
    if (raw == null) return (const [], false);
    final out = <HistoryEntry>[];
    var holdsCode = false;
    try {
      for (final item in jsonDecode(raw) as List) {
        try {
          final entry =
              HistoryEntry.fromJson((item as Map).cast<String, Object?>());
          out.add(entry);
          // An entry that already says "redacted" names the code without holding it.
          final signed = (item['receipt'] as Map)['signed'];
          if (signed is Map && signed.containsKey('binding_code')) {
            holdsCode = true;
          }
        } on Object {
          // Skip a corrupt entry; a rewrite drops it.
          if (jsonEncode(item).contains('"binding_code":')) holdsCode = true;
        }
      }
    } on Object {
      return (const [], false); // corrupt history reads as empty
    }
    return (out, holdsCode);
  }
}

class MemoryHistoryStore implements HistoryStore {
  List<HistoryEntry> _list = const [];

  @override
  int erases = 0;

  @override
  Future<List<HistoryEntry>> read() async => _list;

  @override
  Future<void> add(HistoryEntry entry, {int? erases}) async {
    if (erases != null && erases != this.erases) return;
    _list = _prepend(_list, entry);
  }
}
