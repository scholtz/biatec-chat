import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The secure storage every part of the authenticator uses.
///
/// The iOS default accessibility of `flutter_secure_storage` is `unlocked`, which lets the keychain items travel in an encrypted backup and
/// be restored on another device. The device token, the enrollment record and the approval history are bound to this device, so they are kept
/// `unlocked_this_device`: never in a backup, never restored elsewhere (BCHAT-009). Android is unaffected by the option.
const FlutterSecureStorage deviceBoundStorage = FlutterSecureStorage(
  iOptions: IOSOptions(accessibility: KeychainAccessibility.unlocked_this_device),
);

/// The keys the authenticator keeps in [deviceBoundStorage]. The stores use these constants, and the migration below walks this list, so a
/// key added here is migrated too.
const enrollmentStorageKey = 'biatec.enrollment';
const enrollmentAliasStorageKey = 'biatec.enrollment.alias';
const historyStorageKey = 'biatec.approvals.history';

/// Set while the enrollment was given up after the phone's biometrics changed (`DeviceRelease`): the history does not show then.
const releasedStorageKey = 'biatec.enrollment.released';
const secureStorageKeys = [
  enrollmentStorageKey,
  enrollmentAliasStorageKey,
  historyStorageKey,
  releasedStorageKey,
];

/// Puts the changes of one secure storage that read a value and write it back one after another, and the erase of the whole storage among them, so no change is
/// lost and nothing that was waiting is written after an erase. For one isolate.
class SecureStorageQueue {
  SecureStorageQueue._();

  static final Expando<SecureStorageQueue> _queues = Expando();

  /// The queue of [storage]: one for every user of it.
  static SecureStorageQueue of(FlutterSecureStorage storage) =>
      _queues[storage] ??= SecureStorageQueue._();

  /// How long an erase waits for a change that was already being written.
  static const eraseWait = Duration(seconds: 5);

  /// The end of the last step, or null when nothing runs.
  Future<void>? _last;
  int _erases = 0;

  /// How many erases were started. A change that began before one must not be written after it.
  int get erases => _erases;

  /// Runs [step] when every step before it has ended, also one that failed.
  Future<T> run<T>(Future<T> Function() step) => _append(_last, step);

  /// Runs [wipe] next. What waits from before is not written any more (see [write]); a step that is being written now is waited for, though not for ever.
  Future<void> erase(Future<void> Function() wipe) {
    _erases++;
    return _append(_last?.timeout(eraseWait, onTimeout: () {}), wipe);
  }

  Future<T> _append<T>(Future<void>? before, Future<T> Function() step) {
    final result = before == null ? step() : before.then((_) => step());
    late final Future<void> end;
    end = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_last, end)) _last = null;
    });
    _last = end;
    return result;
  }

  /// Writes [value] inside a step that began when [erases] was [since]: not after an erase, and taken back when the erase began during a write it did not wait
  /// for.
  Future<void> write(FlutterSecureStorage storage, String key, String value,
      {required int since}) async {
    if (_erases != since) return;
    await storage.write(key: key, value: value);
    if (_erases != since) await storage.delete(key: key);
  }
}

const _migratedKey = 'biatec.storage.v2';
const _stagingSuffix = '.migrating';

/// Items written before the accessibility was set keep the old one until they are written again, and an update does not necessarily change it.
/// So once, at start, each existing item is written again under the current options. Nothing is lost if that fails half way: the value is first
/// copied to a staging item, then the original is deleted and written back, then the staging item goes; a leftover staging item (the app
/// died, the keychain was locked) is restored on the next run. Each key stands alone. The marker is written only when every key went through.
/// Returns how many items were rewritten.
Future<int> rewriteWithDeviceBoundAccessibility(
    [FlutterSecureStorage storage = deviceBoundStorage]) async {
  final queue = SecureStorageQueue.of(storage);
  final since = queue.erases;
  var rewritten = 0;
  var clean = true;
  try {
    if (await storage.read(key: _migratedKey) != null) return 0;
  } on Object {
    return 0; // the keychain is unavailable (device locked, the app started by a push): start anyway, try again at the next launch
  }
  for (final key in secureStorageKeys) {
    try {
      // In the queue: the start of the app waits for this only a few seconds, so on a slow keystore the app is already used while it runs.
      final found = await queue.run(() async {
        if (queue.erases != since) return false;
        final staging = key + _stagingSuffix;
        final value = await storage.read(key: key) ?? await storage.read(key: staging);
        if (value == null) return false;
        await queue.write(storage, staging, value, since: since);
        await storage.delete(key: key);
        await queue.write(storage, key, value, since: since);
        await storage.delete(key: staging);
        return true;
      });
      if (found) rewritten++;
    } on Object {
      clean = false; // the staging copy, if it was made, is restored at the next launch
    }
  }
  if (clean) {
    try {
      await storage.write(key: _migratedKey, value: '1');
    } on Object {
      // not marked: the next launch rewrites the items again, which is harmless
    }
  }
  return rewritten;
}
