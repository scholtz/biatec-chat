// T-282 (BCHAT-084): the copies of backup files in the app's own temporary folders go, and nobody else's file does.
import 'dart:io';
import 'dart:typed_data';

import 'package:biatec_authenticator/totp/backup/backup_files.dart';
import 'package:biatec_authenticator/totp/backup/backup_format.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../codes/support.dart';

void main() {
  // T-290: the app that has the file reports its size, and may be wrong.
  test('the whole copy of the picked file is read, whatever size was reported', () async {
    final folder = await Directory.systemTemp.createTemp('biatec-picked');
    addTearDown(() => folder.delete(recursive: true));
    final copy = File('${folder.path}${Platform.pathSeparator}a.biatecbackup');
    final whole = Uint8List.fromList(List.generate(100, (i) => i));
    await copy.writeAsBytes(whole);
    XFile picked(int size, String path) =>
        XFile.fromData(Uint8List.sublistView(whole, 0, size), length: size, path: path);
    expect(await readPicked(picked(10, copy.path)), whole);
    // Without a copy there is only what the picker holds.
    expect(await readPicked(picked(10, '')), whole.sublist(0, 10));
    // A copy that is larger than any backup is not read, also when a small size was reported.
    final large = File('${folder.path}${Platform.pathSeparator}large');
    final sink = await large.open(mode: FileMode.write);
    await sink.truncate(const BackupPolicy().maxFileBytes + 1);
    await sink.close();
    expect(await readPicked(picked(10, large.path)), isEmpty);
  });

  late Directory root;
  late Directory cache;
  late Directory inbox;
  final sep = Platform.pathSeparator;

  File put(Directory dir, String name, {Duration age = Duration.zero}) {
    final f = File('${dir.path}$sep${name.replaceAll('/', sep)}')
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    f.setLastModifiedSync(DateTime.now().subtract(age));
    return f;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('copies');
    cache = Directory('${root.path}${sep}cache')..createSync();
    inbox = Directory('${root.path}${sep}tmp')..createSync();
  });
  tearDown(() => root.delete(recursive: true));

  const ours = 'biatec-authenticator-backup-20261106.biatecbackup';
  const picked = '0f8fad5b-d9cb-369f-a165-70867728950e/mine.bak';

  test('on a phone: ours, the share sheet\'s and the picker\'s, nothing else', () async {
    final copies = BackupCopies([cache, inbox], private: true);
    final gone = [
      put(cache, ours),
      put(cache, 'renamed.biatecbackup'),
      put(cache, 'share_plus/$ours'),
      put(cache, picked),
      put(inbox, 'io.biatec.authenticator-Inbox/$ours'),
    ];
    final stays = [put(cache, 'code_cache/other'), put(cache, 'note.txt')];
    await copies.delete();
    for (final f in gone) {
      expect(f.existsSync(), isFalse, reason: f.path);
    }
    for (final f in stays) {
      expect(f.existsSync(), isTrue, reason: f.path);
    }
    await copies.delete(); // nothing there is not an error
    await BackupCopies([Directory('${root.path}${sep}none')], private: true).delete();
  });

  test('on a computer, whose folder is everybody\'s: only the name this app gives', () async {
    final copies = BackupCopies([cache], private: false);
    final mine = put(cache, ours);
    final stays = [
      put(cache, 'my own.biatecbackup'),
      put(cache, picked),
      put(cache, 'share_plus/$ours'),
    ];
    await copies.delete();
    expect(mine.existsSync(), isFalse);
    for (final f in stays) {
      expect(f.existsSync(), isTrue, reason: f.path);
    }
    await copies.forgetPicked(stays.first.path);
    expect(stays.first.existsSync(), isTrue, reason: 'the user\'s own file');
  });

  test('a fresh copy stays while the other app may read it', () async {
    final copies = BackupCopies([cache], private: true);
    final fresh = put(cache, 'share_plus/$ours');
    final old = put(cache, ours, age: const Duration(hours: 2));
    final future = put(cache, 'b.biatecbackup', age: const Duration(days: -9));
    await copies.delete(olderThan: const Duration(hours: 1));
    expect(fresh.existsSync(), isTrue);
    expect(old.existsSync(), isFalse);
    expect(future.existsSync(), isFalse, reason: 'written while the clock was fast');
  });

  test('the picked copy goes once it was read, a file elsewhere does not', () async {
    final copies = BackupCopies([cache], private: true);
    final copy = put(cache, picked);
    final shared = put(cache, 'share_plus/$ours');
    final elsewhere = put(root, 'Downloads/$ours');
    await copies.forgetPicked(copy.path);
    await copies.forgetPicked(elsewhere.path);
    await copies.forgetPicked('${root.path}${sep}none');
    expect(copy.existsSync(), isFalse);
    expect(shared.existsSync(), isTrue);
    expect(elsewhere.existsSync(), isTrue);
  });

  test('a copy that cannot be deleted is told, and the others go', () async {
    final stuck = put(cache, ours);
    final other = put(inbox, 'x-Inbox/$ours');
    await IOOverrides.runZoned(() async {
      await expectLater(
          BackupCopies([_Stuck(cache, stuck), inbox], private: true).delete(),
          throwsA(isA<BackupCopyLeft>()));
    });
    expect(other.existsSync(), isFalse);
  });

  test('every unlock deletes the copies that are older than an hour', () async {
    final rig = await CodesRig.create();
    rig.services;
    rig.lock.lock();
    await rig.lock.unlock();
    await pumpEventQueue();
    expect(rig.files.deleted, [const Duration(hours: 1)]);
    rig.files.failDelete = true;
    rig.lock.lock();
    await rig.lock.unlock();
    await pumpEventQueue();
    expect(rig.lock.isUnlocked, isTrue);
  });
}

/// A folder with one file that cannot be deleted.
class _Stuck implements Directory {
  _Stuck(this.inner, this.stuck);
  final Directory inner;
  final File stuck;
  @override
  String get path => inner.path;
  @override
  Future<bool> exists() async => true;
  @override
  Stream<FileSystemEntity> list(
          {bool recursive = false, bool followLinks = true}) =>
      Stream.value(_StuckFile(stuck.path));
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _StuckFile implements File {
  _StuckFile(this.path);
  @override
  final String path;
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      throw const FileSystemException('busy');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
