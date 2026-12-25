// T-282 (BCHAT-083): a damaged vault has a way on that gives up only what is damaged, and only a value that does not verify counts as damaged.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/totp/vault/totp_vault.dart';
import 'package:biatec_authenticator/totp/vault/vault_key_store.dart';
import 'package:biatec_authenticator/totp/vault/vault_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

class _Killed implements Exception {}

class Rig {
  final keys = FakeVaultKeyStore();
  final storage = MemoryVaultStorage();
  final versions = MemoryVersionStore();
  late final vault = TotpVault(keys: keys, storage: storage, versions: versions);

  Map<String, Object?> get file =>
      (jsonDecode(utf8.decode(storage.bytes!)) as Map).cast<String, Object?>();

  void put(Map<String, Object?> f) =>
      storage.bytes = Uint8List.fromList(utf8.encode(jsonEncode(f)));

  Future<List<String>> issuers() async =>
      [for (final i in await vault.list()) i.issuer];

  /// Changes one byte of the record of account [index].
  Future<void> damageRecord(int index) async {
    final id = (await vault.list())[index].id;
    final f = file;
    final records = (f['records'] as Map).cast<String, Object?>();
    final bytes = base64.decode(records[id] as String);
    bytes[bytes.length - 1] ^= 1;
    records[id] = base64.encode(bytes);
    put({...f, 'records': records});
  }

  static Future<Rig> withAccounts() async {
    final r = Rig();
    for (final (i, name) in ['A', 'B', 'C'].indexed) {
      await r.vault.add(account(issuer: name, seed: i + 1));
    }
    return r;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('starting over', () {
    test('keeps every account that still opens, and can be added to', () async {
      final r = await Rig.withAccounts();
      await r.damageRecord(1);
      await expectLater(r.vault.list(), throwsA(isA<VaultCorrupt>()));
      expect(await r.vault.startOver(), isTrue);
      expect(await r.issuers(), ['A', 'C']);
      final c = (await r.vault.list()).last;
      expect((await r.vault.readSecret(c.id)).copySecret(),
          account(seed: 3).copySecret());
      await r.vault.add(account(issuer: 'New', seed: 9));
      expect(await r.issuers(), ['A', 'C', 'New']);
    });

    final whole = <String, Future<void> Function(Rig)>{
      'garbage': (r) async => r.storage.bytes = Uint8List.fromList([1, 2, 3]),
      'a missing file': (r) async => r.storage.bytes = null,
      'an index that does not verify': (r) async =>
          r.put({...r.file, 'version': (r.file['version'] as int) + 5}),
      'an older version put back': (r) async {
        final old = r.storage.bytes;
        await r.vault.add(account(issuer: 'D', seed: 4));
        r.storage.bytes = old;
      },
    };
    for (final MapEntry(key: what, value: damage) in whole.entries) {
      test('trusts nothing from $what, and the vault works again', () async {
        final r = await Rig.withAccounts();
        await damage(r);
        await expectLater(
            r.vault.add(account(seed: 8)), throwsA(isA<VaultCorrupt>()));
        expect(await r.vault.startOver(), isTrue);
        expect(await r.vault.list(), isEmpty);
        await r.vault.add(account(issuer: 'New', seed: 9));
        expect(await r.issuers(), ['New']);
      });
    }

    test('a file of a newer version of the app is not damaged, and nothing of it is given up', () async {
      final r = await Rig.withAccounts();
      r.put({...r.file, 'format': 2, 'records': 'something else'});
      final before = r.storage.bytes;
      for (final use in <Future<Object?> Function()>[
        r.vault.list,
        r.vault.readable,
        r.vault.startOver,
        r.vault.secretsLost,
        () => r.vault.add(account(seed: 8)),
      ]) {
        await expectLater(use(), throwsA(isA<VaultNewer>()));
      }
      expect(r.storage.bytes, before);
    });

    test('never reopens an older version', () async {
      final r = await Rig.withAccounts();
      final before = r.storage.bytes;
      final seen = r.versions.version;
      r.storage.bytes = Uint8List(4);
      await r.vault.startOver();
      expect(r.versions.version, greaterThan(seen));
      r.storage.bytes = before;
      await expectLater(r.vault.list(), throwsA(isA<VaultRolledBack>()));
    });

    test('does not touch a vault that is whole', () async {
      final r = await Rig.withAccounts();
      final before = r.storage.bytes;
      expect(await r.vault.startOver(), isFalse);
      expect(r.storage.bytes, before);
    });

    final passing = <String, (void Function(Rig), void Function(Rig))>{
      'a refused biometric': (
        (r) => r.keys.denyAuth = true,
        (r) => r.keys.denyAuth = false
      ),
      'a key that does not open now': (
        (r) => r.keys.platform.notOpening = true,
        (r) => r.keys.platform.notOpening = false
      ),
      'a keystore that fails half way': (
        (r) => r.keys.platform.secretCallsLeft = 1,
        (r) => r.keys.platform.secretCallsLeft = null
      ),
      'a file that is not written': (
        (r) => r.storage.failWrites = true,
        (r) => r.storage.failWrites = false
      ),
    };
    for (final MapEntry(key: what, value: (on, off)) in passing.entries) {
      test('$what changes nothing, and it can be tried again', () async {
        final r = await Rig.withAccounts();
        await r.damageRecord(0);
        final before = r.storage.bytes;
        final version = r.versions.version;
        on(r);
        await expectLater(r.vault.startOver(), throwsA(anything));
        expect(r.storage.bytes, before);
        expect(r.versions.version, version);
        off(r);
        expect(await r.vault.startOver(), isTrue);
        expect(await r.issuers(), ['B', 'C']);
      });
    }

    test('closed between the file and the counter: the new vault is there',
        () async {
      final r = await Rig.withAccounts();
      await r.damageRecord(0);
      r.versions.afterWrite = null;
      final failing = _FailingVersions(r.versions);
      final vault = TotpVault(keys: r.keys, storage: r.storage, versions: failing);
      await expectLater(vault.startOver(), throwsA(isA<_Killed>()));
      expect(await r.issuers(), ['B', 'C']);
    });

    test('deletes no key', () async {
      final r = await Rig.withAccounts();
      r.keys.platform.afterDeleteKeys = () => fail('a key was deleted');
      r.storage.bytes = Uint8List(4);
      await r.vault.startOver();
    });
  });

  test('a reset that is cut off after its first step has given up nothing',
      () async {
    final r = await Rig.withAccounts();
    r.versions.afterWrite = () => throw _Killed();
    await expectLater(r.vault.resetAll(), throwsA(isA<_Killed>()));
    r.versions.afterWrite = null;
    expect(await r.issuers(), ['A', 'B', 'C']);
  });

  test('secrets that are lost are found in a damaged vault too', () async {
    final r = await Rig.withAccounts();
    await r.damageRecord(0);
    expect(await r.vault.secretsLost(), isFalse, reason: 'only damaged');
    r.keys.platform
      ..invalidated = true
      ..hidesLoss = true;
    expect(await r.vault.secretsLost(), isTrue);
  });

  test('one damaged record is skipped when the accounts are read', () async {
    final r = await Rig.withAccounts();
    await r.damageRecord(1);
    final read = await r.vault.readable();
    expect([for (final a in read) a.issuer], ['A', 'C']);
  });

  test('a keystore that answers nothing is no damage', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('test/vault'), (_) async => null);
    const keys = PlatformVaultKeyStore(MethodChannel('test/vault'));
    await expectLater(
        keys.open(VaultKeyPurpose.metadata, Uint8List(40), Uint8List(1)),
        throwsA(isA<VaultException>()
            .having((e) => e is VaultCorrupt, 'damage', isFalse)));
  });

  test('a secret that comes after the time limit of the prompt is wiped',
      () async {
    final r = await Rig.withAccounts();
    final late = _Late(r.keys);
    final vault = TotpVault(
        keys: late,
        storage: r.storage,
        versions: r.versions,
        promptTimeout: const Duration(milliseconds: 20));
    final id = (await vault.list()).first.id;
    await expectLater(vault.readSecret(id), throwsA(isA<VaultAuthFailed>()));
    final secret = Uint8List.fromList(List.filled(20, 7));
    late.answer.complete(secret);
    await pumpEventQueue();
    expect(secret, everyElement(0));
  });

  group('the vault file', () {
    late Directory dir;
    late File file;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vault');
      file = File('${dir.path}/vault.bin');
    });
    tearDown(() => dir.delete(recursive: true));

    test('has its new name before the folder is flushed', () async {
      file.writeAsBytesSync([1]);
      final seen = <String>[];
      await FileVaultStorage(file, sync: (folder) {
        seen.add('${folder.path == dir.path} ${file.readAsBytesSync()} '
            '${File('${file.path}.tmp').existsSync()}');
      }).write(Uint8List.fromList([2]));
      expect(seen, ['true [2] false']);
    });

    test('a flush that fails is told', () async {
      await expectLater(
          FileVaultStorage(file, sync: (_) => throw const FileSystemException())
              .write(Uint8List(1)),
          throwsA(isA<FileSystemException>()));
    });
  });
}

/// The app is closed before the counter is written.
class _FailingVersions implements VaultVersionStore {
  _FailingVersions(this.inner);
  final VaultVersionStore inner;
  @override
  Future<int> read() => inner.read();
  @override
  Future<void> write(int version) async => throw _Killed();
}

/// A prompt that is answered long after it was asked.
class _Late extends PlatformVaultKeyStore {
  _Late(this.inner);
  final FakeVaultKeyStore inner;
  final answer = Completer<Uint8List>();

  @override
  Future<Uint8List> open(
          VaultKeyPurpose purpose, Uint8List sealed, Uint8List aad) =>
      purpose == VaultKeyPurpose.secret
          ? answer.future
          : inner.open(purpose, sealed, aad);
}
