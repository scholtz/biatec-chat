// T-280 (BCHAT-079): no decision is lost from the history, and nothing comes back after an erase.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/approvals/approval_controller.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/privacy/phone_eraser.dart';
import 'package:biatec_authenticator/security/secure_storage.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'approval_test.dart' show Harness, vectorRequest;

/// A storage in memory whose next write or read can be held, and whose writes can fail.
class _Storage extends FlutterSecureStorage {
  final Map<String, String> items = {};
  int writes = 0;
  bool full = false;

  /// The next write waits for this before it takes effect.
  Completer<void>? holdWrite;

  Future<void> _held() async {
    final hold = holdWrite;
    holdWrite = null;
    await hold?.future;
  }

  @override
  Future<String?> read({required String key, iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async => items[key];

  @override
  Future<void> write({required String key, required String? value, iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async {
    writes++;
    await _held();
    if (full) throw StateError('no space left');
    items[key] = value!;
  }

  @override
  Future<void> delete({required String key, iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async => items.remove(key);

  @override
  Future<void> deleteAll({iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async => items.clear();
}

HistoryEntry _entry(String id) => HistoryEntry(
      authReqId: id,
      decision: 'approve',
      summary: 's',
      clientLabel: 'c',
      decidedAt: DateTime.utc(2030),
      receipt: {
        'signature': 'x',
        'signed': {'auth_req_id': id, 'binding_code': '483920'},
      },
    );

/// An entry as it was stored before the code was dropped.
Map<String, Object?> _old(String id) =>
    {..._entry(id).toJson(), 'receipt': _entry(id).receipt};

void main() {
  late _Storage storage;
  late SecureHistoryStore store;
  setUp(() {
    storage = _Storage();
    store = SecureHistoryStore(storage);
  });

  Future<List<String>> ids() async =>
      [for (final e in await store.read()) e.authReqId];

  test('reading does not write once the code is gone', () async {
    await store.add(_entry('a'));
    final before = storage.writes;
    await store.read();
    await store.read();
    expect(storage.writes, before);
  });

  test('a rewrite of old entries does not overwrite a decision saved meanwhile', () async {
    storage.items[historyStorageKey] = jsonEncode([_old('old')]);
    final hold = storage.holdWrite = Completer<void>();
    final reading = store.read();
    await pumpEventQueue();
    final adding = store.add(_entry('new'));
    await pumpEventQueue();
    hold.complete();
    await Future.wait([reading, adding]);
    expect(await ids(), ['new', 'old']);
    expect(storage.items[historyStorageKey], isNot(contains('483920')));
  });

  test('decisions saved at the same time, also through two stores, are all kept', () async {
    final other = SecureHistoryStore(storage);
    await Future.wait([
      for (var i = 0; i < 10; i++) (i.isEven ? store : other).add(_entry('$i')),
    ]);
    expect(await ids(), unorderedEquals([for (var i = 0; i < 10; i++) '$i']));
  });

  test('a full storage: the old list stays, the next change goes through, and old entries can still be read', () async {
    storage.items[historyStorageKey] = jsonEncode([_old('old')]);
    storage.full = true;
    expect(await ids(), ['old'], reason: 'the rewrite failed, the read did not');
    await pumpEventQueue();
    await expectLater(store.add(_entry('lost')), throwsStateError);
    storage.full = false;
    await store.add(_entry('next'));
    expect(await ids(), ['next', 'old']);
  });

  test('a read does not wait for a write that hangs', () async {
    await store.add(_entry('a'));
    final hold = storage.holdWrite = Completer<void>();
    final adding = store.add(_entry('b'));
    await pumpEventQueue();
    expect(await ids(), ['a']);
    hold.complete();
    await adding;
    expect(await ids(), ['b', 'a']);
  });

  test('a read does not wait for the rewrite it starts', () async {
    storage.items[historyStorageKey] = jsonEncode([_old('old')]);
    storage.holdWrite = Completer<void>(); // never ends
    expect(await ids(), ['old']);
    expect(await ids(), ['old']);
  });

  group('a first step that never ends', () {
    /// Runs [body] with an open request while the first change of the history does not end.
    void stuck(void Function(FakeAsync async, Harness h, ApprovalController c, Completer<void> hold) body) =>
        fakeAsync((async) {
          storage.items[historyStorageKey] = '[]';
          final hold = storage.holdWrite = Completer<void>();
          store.add(_entry('stuck'));
          final h = Harness(vectorRequest('stepup-transaction-approve'), history: store);
          late ApprovalController c;
          h.open().then((opened) => c = opened);
          async.flushMicrotasks();
          body(async, h, c, hold);
        });

    for (final (name, status, phase) in [
      ('approve', 'approved', ApprovalPhase.approved),
      ('deny', 'denied', ApprovalPhase.denied),
    ]) {
      test('$name: the result is shown at once, the user is told, and nothing is lost when the step ends', () {
        stuck((async, h, c, hold) {
          name == 'deny' ? c.deny() : c.approve('483920');
          async.flushMicrotasks();
          expect(h.oidc.status, status);
          expect(c.phase, phase);
          expect(c.recordNotSaved, isFalse);
          async.elapse(HistoryRecorder.patience);
          expect(c.recordNotSaved, isTrue);
          hold.complete();
          async.flushMicrotasks();
          expect(c.recordNotSaved, isFalse);
          List<String>? saved;
          ids().then((v) => saved = v);
          async.flushMicrotasks();
          expect(saved, [h.oidc.request['auth_req_id'], 'stuck']);
        });
      });
    }

    test('three wrong codes: the end of the request is shown', () {
      stuck((async, h, c, hold) {
        for (var i = 0; i < 3; i++) {
          c.approve('000000');
          async.flushMicrotasks();
        }
        expect(c.phase, ApprovalPhase.codeFailed);
        expect(c.error, isNull);
        async.elapse(HistoryRecorder.patience);
        expect(c.recordNotSaved, isTrue);
      });
    });
  });

  test('a storage that fails: the decision is shown, and that it is not in the history', () async {
    storage.full = true;
    final h = Harness(vectorRequest('stepup-transaction-approve'), history: store);
    final c = await h.open();
    await c.deny();
    expect(c.phase, ApprovalPhase.denied);
    expect(c.recordNotSaved, isTrue);
  });

  test('an entry that cannot be read and holds a code is dropped from the storage', () async {
    storage.items[historyStorageKey] = jsonEncode([
      {'receipt': {'signed': {'binding_code': '483920'}}},
      _entry('good').redacted().toJson(),
    ]);
    expect(await ids(), ['good']);
    await pumpEventQueue(); // a read does not wait for the rewrite it starts
    expect(storage.items[historyStorageKey], isNot(contains('483920')));
  });

  test('damaged history reads as empty and does not stop the next decision', () async {
    storage.items[historyStorageKey] = '[{"auth_req';
    expect(await ids(), isEmpty);
    await store.add(_entry('a'));
    expect(await ids(), ['a']);
  });

  group('an erase', () {
    late DeviceBoundSecureWipe wipe;
    setUp(() => wipe = DeviceBoundSecureWipe(storage));

    test('waits for the change that is being written, and what waited behind it is not written', () async {
      await store.add(_entry('a'));
      final hold = storage.holdWrite = Completer<void>();
      final first = store.add(_entry('b'));
      final second = store.add(_entry('c'));
      await pumpEventQueue();
      final erasing = wipe.deleteAll();
      await pumpEventQueue();
      expect(storage.items, isNotEmpty, reason: 'the erase waits');
      hold.complete();
      await Future.wait([first, second, erasing]);
      expect(storage.items, isEmpty);
    });

    test('a write that hangs does not stop it, and is taken back when it ends', () {
      fakeAsync((async) {
        final hold = storage.holdWrite = Completer<void>();
        store.add(_entry('b'));
        async.flushMicrotasks();
        var erased = false;
        wipe.deleteAll().then((_) => erased = true);
        async.elapse(SecureStorageQueue.eraseWait);
        expect(erased, isTrue);
        hold.complete();
        async.flushMicrotasks();
        expect(storage.items, isEmpty);
      });
    });

    test('a rewrite that a read started does not bring the list back', () async {
      storage.items[historyStorageKey] = jsonEncode([_old('old')]);
      final hold = storage.holdWrite = Completer<void>();
      final reading = store.read();
      await pumpEventQueue();
      final erasing = wipe.deleteAll();
      hold.complete();
      await Future.wait([reading, erasing]);
      expect(storage.items, isEmpty);
    });

    test('the move to device-bound items does not bring them back', () async {
      storage.items.addAll({enrollmentStorageKey: 'RECORD', historyStorageKey: '[]'});
      final hold = storage.holdWrite = Completer<void>();
      final moving = rewriteWithDeviceBoundAccessibility(storage);
      await pumpEventQueue();
      final erasing = wipe.deleteAll();
      hold.complete();
      await Future.wait([moving, erasing]);
      expect(storage.items.keys, isNot(contains(startsWith('biatec.enrollment'))));
      expect(storage.items.keys, isNot(contains(startsWith('biatec.approvals'))));
    });

    test('a decision that began before it is not recorded after it; the next one is', () async {
      final before = store.erases;
      await wipe.deleteAll();
      await store.add(_entry('on its way'), erases: before);
      expect(storage.items, isEmpty);
      await store.add(_entry('new'), erases: store.erases);
      expect(await ids(), ['new']);
    });

    test('the controller gives the erases of the time the decision began', () async {
      final h = Harness(vectorRequest('stepup-transaction-approve'));
      final c = await h.open();
      final denying = c.deny();
      (h.history as MemoryHistoryStore).erases++;
      await denying;
      expect(h.oidc.receipts, hasLength(1));
      expect(await h.history.read(), isEmpty);
    });

    test('one that fails is told, and the history goes on', () async {
      await store.add(_entry('a'));
      await expectLater(
          SecureStorageQueue.of(storage).erase(() async => throw StateError('locked')),
          throwsStateError);
      await store.add(_entry('b'));
      expect(await ids(), ['b', 'a']);
    });
  });

  test('the stores and the erase the app is built with share one queue', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final history = SecureHistoryStore();
    final before = history.erases;
    final adding = history.add(_entry('a'));
    final erasing = const DeviceBoundSecureWipe().deleteAll();
    await Future.wait([adding, erasing]);
    expect(SecureHistoryStore().erases, before + 1);
    expect(await SecureHistoryStore().read(), isEmpty);
    await SecureHistoryStore().add(_entry('b'));
    expect((await history.read()).single.authReqId, 'b');
  });

  test('only the app itself keeps a history: the queue is for one isolate, and the background service has none', () {
    final users = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') &&
            RegExp(r'SecureHistoryStore\(\)|ApprovalServices\.fromConfig\(').hasMatch(f.readAsStringSync()))
          f.uri.pathSegments.last
    ];
    expect(users, unorderedEquals(['approval_services.dart', 'main.dart']));
    expect(File('lib/channel/background_main.dart').readAsStringSync(), isNot(contains('istory')));
  });
}
