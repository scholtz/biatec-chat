// T-292: no change of the stored data, and no interruption of one, loses a value on Windows. The rules are tested on every system; on Windows with its real
// encryption, and the file of the plugin (also in the workflow authenticator-windows.yml). Only the tests of the time limit have a short one: a slow computer must not
// fail the others.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:biatec_authenticator/privacy/phone_eraser.dart';
import 'package:biatec_authenticator/security/windows_secure_storage.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_windows/flutter_secure_storage_windows.dart';
import 'package:flutter_test/flutter_test.dart';

/// Notices any change, as DPAPI does, and names a key.
class _TestCipher implements StorageCipher {
  const _TestCipher();

  @override
  Uint8List seal(Uint8List plain) =>
      Uint8List.fromList(
          [...sha256.convert(plain).bytes, ...Uint8List(16), ...plain]);

  @override
  Uint8List open(Uint8List sealed) {
    if (sealed.length < 48) throw const DamagedStorage();
    final plain = sealed.sublist(48);
    if ('${sha256.convert(plain)}' != '${Digest(sealed.sublist(0, 32))}') {
      throw const DamagedStorage();
    }
    if (sealed.sublist(32, 48).any((b) => b != 0)) throw const ClosedStorage();
    return plain;
  }
}

final StorageCipher _cipher =
    Platform.isWindows ? const DpapiCipher() : const _TestCipher();

/// [sealed], as if it needed a key that Windows does not have (now). In a DPAPI file bytes 24 to 39 name the key; [_TestCipher] has one there too.
Uint8List _otherKey(Uint8List sealed) =>
    Uint8List.fromList(sealed)..[33] ^= 0x41;

const _busy = FileSystemException('used by another program');

/// The disk under the storage: what is not told otherwise is real.
base class _Disk extends IOOverrides {
  /// The next write puts half of its bytes on the disk and then waits for this.
  Completer<void>? stopsHalfWay;
  final halfWay = Completer<void>();

  /// The late end of that write.
  final wrote = Completer<void>();

  /// Every write: the file, and whether it was flushed.
  final writes = <(String, bool)>[];

  /// How many reads, renames and deletes are refused.
  int refuseReads = 0, refuseRenames = 0, refuseDeletes = 0;

  @override
  File createFile(String path) => _File(this, super.createFile(path));
}

class _File implements File {
  _File(this._disk, this._real);

  final _Disk _disk;
  final File _real;

  @override
  String get path => _real.path;
  @override
  Directory get parent => _real.parent;
  @override
  bool existsSync() => _real.existsSync();
  @override
  Future<bool> exists() => _real.exists();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async {
    await _real.create(recursive: recursive, exclusive: exclusive);
    return this;
  }

  @override
  Future<Uint8List> readAsBytes() async {
    if (_disk.refuseReads-- > 0) throw _busy;
    return _real.readAsBytes();
  }

  @override
  Future<File> writeAsBytes(List<int> bytes,
      {FileMode mode = FileMode.write, bool flush = false}) async {
    _disk.writes.add((path, flush));
    final stop = _disk.stopsHalfWay;
    _disk.stopsHalfWay = null;
    if (stop != null) {
      await _real.writeAsBytes(bytes.sublist(0, bytes.length ~/ 2), flush: true);
      _disk.halfWay.complete();
      await stop.future;
    }
    await _real.writeAsBytes(bytes, mode: mode, flush: flush);
    if (stop != null) _disk.wrote.complete();
    return this;
  }

  @override
  File renameSync(String newPath) {
    if (_disk.refuseRenames-- > 0) throw _busy;
    return _real.renameSync(newPath);
  }

  @override
  void deleteSync({bool recursive = false}) {
    if (_disk.refuseDeletes-- > 0) throw _busy;
    _real.deleteSync(recursive: recursive);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    deleteSync(recursive: recursive);
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory folder;
  late File file;
  late _Disk disk;
  late FlutterSecureStoragePlatform before;

  /// A storage as after a start of the app.
  WindowsSecureStorage start([Duration limit = const Duration(minutes: 2)]) =>
      WindowsSecureStorage(
          folder: () async => folder, cipher: _cipher, limit: limit);

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('storage');
    file = File('${folder.path}${Platform.pathSeparator}${WindowsSecureStorage.fileName}');
    disk = _Disk();
    IOOverrides.global = disk;
    before = FlutterSecureStoragePlatform.instance;
  });
  tearDown(() async {
    IOOverrides.global = null;
    FlutterSecureStoragePlatform.instance = before;
    // A virus scanner may still have a file open.
    for (var n = 1;; n++) {
      try {
        await folder.delete(recursive: true);
        break;
      } on FileSystemException {
        if (n == 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<String?> read(FlutterSecureStoragePlatform s, String key) =>
      s.read(key: key, options: const {});
  Future<void> write(FlutterSecureStoragePlatform s, String key, String value) =>
      s.write(key: key, value: value, options: const {});
  List<String> names() =>
      [for (final e in folder.listSync()) e.uri.pathSegments.last];

  /// A file as a storage of this app writes it.
  Uint8List sealed(Object? json) =>
      _cipher.seal(utf8.encode(jsonEncode(json)));

  test('changes at the same time, through different objects, are all kept', () async {
    FlutterSecureStoragePlatform.instance = start();
    // Not const: two objects.
    final storages = [
      FlutterSecureStorage(iOptions: IOSOptions(accountName: 'a'.toUpperCase())),
      FlutterSecureStorage(iOptions: IOSOptions(accountName: 'b'.toUpperCase())),
    ];
    await storages[0].write(key: 'gone', value: 'x');
    final writes = [
      for (var i = 0; i < 20; i++)
        storages[i % 2].write(key: 'k$i', value: '$i'),
      storages[1].delete(key: 'gone'),
    ];
    final after = storages[1].read(key: 'k19');
    await Future.wait(writes);
    expect(await storages[0].readAll(), {for (var i = 0; i < 20; i++) 'k$i': '$i'});
    expect(await after, '19', reason: 'a read sees what was asked for before it');
    expect(disk.writes, hasLength(22));
    expect(disk.writes.every((w) => w.$2), isTrue, reason: 'on the disk before it takes the place of the old file');
    expect({file.path, for (final w in disk.writes) w.$1}, hasLength(23), reason: 'every write has a file of its own');
  });

  test('the computer stops half way through a write: the old values are there, and what the write left is deleted', () async {
    final s = start();
    await write(s, 'enrollment', 'RECORD');
    disk.stopsHalfWay = Completer(); // never goes on
    unawaited(write(s, 'theme', 'dark').then((_) {}, onError: (Object _) {}));
    await disk.halfWay.future;

    final next = start();
    expect(await read(next, 'enrollment'), 'RECORD');
    expect(await read(next, 'theme'), isNull);
    expect(names(), [WindowsSecureStorage.fileName]);
  });

  test('a leftover copy brings nothing back, with and without the file', () async {
    final leftover = File('${file.path}.7.tmp')._realFile;
    leftover.writeAsBytesSync(sealed({'enrollment': 'OLD', 'minimumBuild': '1'}));
    expect(await start().readAll(options: const {}), isEmpty);
    expect(leftover.existsSync(), isFalse);

    file.writeAsBytesSync(sealed({'minimumBuild': '9'}));
    leftover.writeAsBytesSync(sealed({'enrollment': 'OLD', 'minimumBuild': '1'}));
    expect(await start().readAll(options: const {}), {'minimumBuild': '9'});
    expect(leftover.existsSync(), isFalse);
  });

  const damaged = DamagedStorage(), closed = ClosedStorage();
  for (final (name, damage, problem) in <(String, Uint8List Function(Uint8List), UnreadableStorage)>[
    ('damaged: empty', (_) => Uint8List(0), damaged),
    ('damaged: its first bytes', (whole) => whole.sublist(0, 10), damaged),
    ('damaged: cut off', (whole) => whole.sublist(0, whole.length ~/ 2), damaged),
    ('damaged: all zeros', (whole) => Uint8List(whole.length), damaged),
    ('damaged: one byte', (whole) => Uint8List.fromList(whole)..last ^= 1, damaged),
    ('damaged: not an object', (_) => sealed(['x']), damaged),
    ('damaged: not text values', (_) => sealed({'enrollment': 1}), damaged),
    ('whole, but its key is refused', _otherKey, closed),
  ]) {
    final refused = throwsA(predicate((e) => identical(e, problem)));
    test('a file that is not opened ($name) is not "nothing stored", and stays until the user gives it up', () async {
      await write(start(), 'enrollment', 'RECORD');
      final bytes = damage(file.readAsBytesSync());
      file.writeAsBytesSync(bytes);

      final s = start();
      FlutterSecureStoragePlatform.instance = s;
      for (var i = 0; i < 2; i++) {
        await expectLater(read(s, 'enrollment'), refused);
        await expectLater(write(s, 'theme', 'dark'), refused);
        await expectLater(s.delete(key: 'theme', options: const {}), refused);
      }
      expect(file.readAsBytesSync(), bytes);
      expect(await const SavedData().problem(), same(problem));
      await const SavedData().discard(problem == damaged ? closed : damaged);
      expect(file.readAsBytesSync(), bytes, reason: 'the user was not told that');

      await const SavedData().discard(problem);
      expect(await const SavedData().problem(), isNull);
      expect(await read(s, 'enrollment'), isNull);
      await write(s, 'enrollment', 'NEW');
      expect(await read(start(), 'enrollment'), 'NEW');
    });
  }

  test('a file that can be read again is not given up', () async {
    FlutterSecureStoragePlatform.instance = start();
    await write(FlutterSecureStoragePlatform.instance, 'a', '1');
    await const SavedData().discard(damaged);
    await const SavedData().discard(closed);
    expect(await read(start(), 'a'), '1');
  });

  test('a file that another program holds is neither damaged nor closed, and is not given up', () async {
    FlutterSecureStoragePlatform.instance = start();
    await write(FlutterSecureStoragePlatform.instance, 'a', '1');
    disk.refuseReads = 1 << 30;
    await Future.wait([
      expectLater(const SavedData().problem(), throwsA(isA<FileSystemException>())),
      expectLater(const SavedData().discard(damaged), throwsA(isA<FileSystemException>())),
      expectLater(const SavedData().discard(closed), throwsA(isA<FileSystemException>())),
    ]);
    disk.refuseReads = 0;
    expect(await read(start(), 'a'), '1');
  });

  test('a damaged file that asks for a dialog of Windows opens none', () async {
    final bytes = _cipher.seal(utf8.encode('{}'))..[40] ^= 0x41;
    // In an isolate of its own: the call waits for the dialog, and the test must not.
    await expectLater(Isolate.run(() => const DpapiCipher().open(bytes)).timeout(const Duration(seconds: 15)),
        throwsA(isA<UnreadableStorage>()));
  }, skip: Platform.isWindows ? false : 'needs Windows');

  group('the error of Windows can get lost:', () {
    final plain = Uint8List.fromList([1]);
    for (final (name, answers, result, calls) in <(String, List<int>, Object, int)>[
      ('asked again until it is seen twice', [0, 13, 13], damaged, 3),
      ('lost in between', [13, 0, 87], damaged, 3),
      ('two that do not agree', [13, 0x8009000B], closed, 2),
      ('another one', [0x8009000B], closed, 1),
      ('never seen', [0], closed, 6),
      ('seen once only', [13, 0], closed, 6),
      ('and then it opens', [13, 0, -1], plain, 3),
    ]) {
      test('$name $answers', () {
        var n = 0;
        Object got;
        try {
          got = DpapiCipher.settle(() {
            final error = answers[n < answers.length ? n : answers.length - 1];
            n++;
            return error == -1 ? (plain, 0) : (null, error);
          });
        } on UnreadableStorage catch (e) {
          got = e;
        }
        expect(got, same(result));
        expect(n, calls);
      });
    }

    test('a slow call is not repeated', () {
      var n = 0;
      expect(() => DpapiCipher.settle(() {
            n++;
            sleep(const Duration(milliseconds: 1100));
            return (null, 13);
          }), throwsA(same(closed)));
      expect(n, 1);
    });
  });

  test('a phone has no answer', () async {
    FlutterSecureStorage.setMockInitialValues({'a': '1'});
    expect(await const SavedData().problem(), isNull);
    await const SavedData().discard(damaged);
    expect(await const FlutterSecureStorage().read(key: 'a'), '1');
  });

  test('a file that another program holds open is waited for, and then told: never read as empty, never written over', () async {
    final s = start();
    await write(s, 'a', '1');
    disk.refuseReads = 2;
    expect(await read(s, 'a'), '1');
    disk.refuseRenames = 2;
    await write(s, 'b', '2');
    expect(await s.readAll(options: const {}), {'a': '1', 'b': '2'});

    disk.refuseReads = 1 << 30;
    await expectLater(write(s, 'c', '3'), throwsA(isA<FileSystemException>()));
    disk.refuseReads = 0;
    disk.refuseRenames = 1 << 30;
    await expectLater(write(s, 'c', '3'), throwsA(isA<FileSystemException>()));
    disk.refuseRenames = 0;
    expect(await start().readAll(options: const {}), {'a': '1', 'b': '2'});
    expect(names(), [WindowsSecureStorage.fileName]);
  });

  test('a write that is stuck ends with an error, does not stop the next one, and changes nothing when the disk answers at last', () async {
    final s = start(const Duration(seconds: 6));
    await write(start(), 'a', 'old');
    final disc = disk.stopsHalfWay = Completer<void>();
    final stuck = write(s, 'a', 'stuck');
    final refused = expectLater(stuck, throwsA(isA<TimeoutException>()));
    // The next one has the time that is left after the stuck one was given up: these five seconds.
    await Future<void>.delayed(const Duration(seconds: 5));
    final behind = write(s, 'a', 'new');
    await refused;
    await behind;
    expect(await read(start(), 'a'), 'new');

    disc.complete();
    await disk.wrote.future;
    await pumpEventQueue();
    expect(names(), [WindowsSecureStorage.fileName]);
    expect(await read(start(), 'a'), 'new');
  });

  test('a call that ended with an error is not carried out later', () async {
    final s = start(const Duration(milliseconds: 300));
    final disc = disk.stopsHalfWay = Completer<void>();
    final stuck = expectLater(write(s, 'a', '1'), throwsA(isA<TimeoutException>()));
    // Its time ends with the one before it; when it gets its turn just before that, it may still succeed, and then says so.
    final behind = write(s, 'b', '2').then((_) => true, onError: (Object _) => false);
    await stuck;
    final saved = await behind;
    disc.complete();
    await disk.wrote.future;
    await pumpEventQueue();
    expect(await start().readAll(options: const {}), {if (saved) 'b': '2'});

    // The same when what holds it up is another program that has the file open.
    await write(start(), 'a', '1');
    disk.refuseRenames = 1 << 30;
    await expectLater(write(s, 'a', 'late'), throwsA(isA<TimeoutException>()));
    disk.refuseRenames = 0;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await read(start(), 'a'), '1');
    expect(names(), [WindowsSecureStorage.fileName]);
  });

  test('a call that was given up leaves the file of a later write alone', () async {
    final slow = Completer<void>();
    final s = WindowsSecureStorage(
        folder: () async {
          await slow.future;
          return folder;
        },
        cipher: _cipher,
        limit: const Duration(milliseconds: 100));
    await expectLater(s.delete(key: 'a', options: const {}), throwsA(isA<TimeoutException>()));
    final later = File('${file.path}.7.tmp')._realFile..writeAsBytesSync([1]);
    slow.complete();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(later.existsSync(), isTrue);
  });

  group('an erase', () {
    late DeviceBoundSecureWipe wipe;
    setUp(() {
      FlutterSecureStoragePlatform.instance = start();
      wipe = const DeviceBoundSecureWipe();
    });

    test('takes the file, a damaged one too, and every leftover', () async {
      file.writeAsBytesSync([1, 2, 3]);
      File('${file.path}.7.tmp')._realFile.writeAsBytesSync([1]);
      await wipe.deleteAll();
      expect(names(), isEmpty);
      await wipe.deleteAll(); // nothing there is not an error
    });

    test('that leaves the file fails, and works when it is asked again', () async {
      await write(FlutterSecureStoragePlatform.instance, 'a', '1');
      disk.refuseDeletes = 1 << 30;
      await expectLater(wipe.deleteAll(), throwsA(isA<FileSystemException>()));
      expect(file.existsSync(), isTrue);
      disk.refuseDeletes = 0;
      await wipe.deleteAll();
      expect(names(), isEmpty);
    });

    test('and a sign-out fail when a leftover copy stays', () async {
      final s = FlutterSecureStoragePlatform.instance;
      await write(s, 'enrollment', 'RECORD');
      final held = File('${file.path}.7.tmp')._realFile.openSync(mode: FileMode.write);
      try {
        await expectLater(s.delete(key: 'enrollment', options: const {}), throwsA(isA<FileSystemException>()));
        expect(await read(s, 'enrollment'), isNull);
        await expectLater(wipe.deleteAll(), throwsA(isA<FileSystemException>()));
      } finally {
        held.closeSync();
      }
      await s.delete(key: 'enrollment', options: const {});
      expect(names(), isEmpty, reason: 'the wipe took the file itself');
    }, skip: Platform.isWindows ? false : 'an open file can be deleted here');

    test('of a file that another program really holds open fails', () async {
      await write(FlutterSecureStoragePlatform.instance, 'a', '1');
      final held = File(file.path)._realFile.openSync();
      try {
        await expectLater(wipe.deleteAll(), throwsA(isA<FileSystemException>()));
      } finally {
        held.closeSync();
      }
      expect(await read(start(), 'a'), '1');
    }, skip: Platform.isWindows ? false : 'an open file can be deleted here');
  });

  test('what the plugin stored is read, and the plugin reads what is stored here', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => folder.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final options = WindowsOptions.defaultOptions.params;
    final plugin = FlutterSecureStorageWindows();
    const values = {'biatec.enrollment': '{"name":"Žofia"}', 'biatec.minimumBuild': '7'};
    for (final MapEntry(:key, :value) in values.entries) {
      await plugin.write(key: key, value: value, options: options);
    }
    expect(names(), [WindowsSecureStorage.fileName]);
    // As the app makes it: the same folder, found the same way.
    WindowsSecureStorage.register();
    const app = FlutterSecureStorage();
    expect(await app.readAll(), values);
    await app.write(key: 'biatec.theme', value: 'dark');
    expect(await FlutterSecureStorageWindows().readAll(options: options), {...values, 'biatec.theme': 'dark'});
  }, skip: Platform.isWindows ? false : 'needs Windows');

  test('the app uses this storage on Windows, before anything is read', () {
    final main = File('lib/main.dart')._realFile.readAsStringSync();
    final registered = main.indexOf('if (Platform.isWindows) WindowsSecureStorage.register();');
    expect(registered, isPositive);
    expect(registered, lessThan(main.indexOf('await ')));
  });
}

extension on File {
  /// Past the test's own disk.
  File get _realFile => switch (this) { final _File f => f._real, _ => this };
}
