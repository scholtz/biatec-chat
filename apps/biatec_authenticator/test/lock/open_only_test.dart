// T-281: a prompt is opened only while the app is open, whatever the caller waited for, and the first start after an update gives up what belonged to the old biometrics.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_controller.dart';
import 'package:biatec_authenticator/approvals/approval_services.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/keys/device_key_store.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/totp/backup/backup_service.dart';
import 'package:biatec_authenticator/totp/vault/totp_vault.dart';
import 'package:biatec_authenticator/totp/vault/vault_key_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../approvals/approval_test.dart' show vectorRequest;
import '../codes/damaged_codes_test.dart' show VaultHelper, WatchingVault;
import '../codes/support.dart';
import '../security/fake_proof.dart';
import '../settings/support.dart';
import '../totp/backup/backup_service_test.dart'
    show FakeFiles, cheapCodec, pass, serviceOf;
import '../totp/vault/support.dart' show account;
import 'support.dart';

/// A phone updated from a version without the binding: only the vault's key shows that the set changed.
class _Updated extends FakeAuthenticator {
  late CodesRig rig;

  @override
  Future<BiometricStatus> status() async =>
      changed || await rig.keys.secretLost()
          ? BiometricStatus.changed
          : BiometricStatus.available;
}

/// A phone with Android 9 or 10 after the update, still with the key of the first releases: a dead approval key is all that shows the new finger, until the change is noted (`BiometricBinding.arm`).
class _WeakPhone extends FakeAuthenticator {
  late CodesRig rig;
  bool approvalKeyDead = true;
  bool noted = false;
  bool get isChanged => approvalKeyDead || noted;

  @override
  Future<BiometricStatus> status() async =>
      isChanged ? BiometricStatus.changed : BiometricStatus.available;

  @override
  Future<BiometricOutcome> authenticate(String reason) async {
    if (isChanged) noted = true;
    return super.authenticate(reason);
  }

  @override
  Future<void> acceptChange() async {
    await super.acceptChange();
    if (await rig.keys.hasWeakKey()) throw StateError('the old key is there');
    noted = false;
  }
}

class _Killed implements Exception {}

/// What the Codes tab does at every unlock.
Future<void> _opened(CodesRig rig, LockController lock, TotpVault vault) async {
  await pumpEventQueue();
  if (lock.isUnlocked) await vault.upgradeKeys();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('an approval', () {
    late FakeAuthenticator auth;
    late LockController lock;
    late SettingsRig settings;
    late ApprovalServices services;
    late ApprovalController card;
    Completer<void>? network;
    final posted = <String>[];

    setUp(() async {
      auth = FakeAuthenticator();
      lock = LockController(authenticator: auth, store: MemoryLockStore());
      addTearDown(lock.dispose);
      await lock.unlock();
      network = null;
      posted.clear();
      settings = SettingsRig();
      final request = vectorRequest('stepup-transaction-approve');
      services = ApprovalServices(
        client: ApprovalClient(
            proof: const FakeDeviceProof(),
            baseUrl: 'http://oidc.test',
            client: MockClient((req) async {
              await network?.future;
              if (req.method == 'POST') {
                posted.add(req.body);
                return http.Response('{"status":"approved"}', 200);
              }
              return http.Response(
                  jsonEncode(req.url.path == '/devices/requests'
                      ? {
                          'requests': [request]
                        }
                      : request),
                  200);
            })),
        keys: settings.keys,
        enrollment: settings.enrollment,
        gate: LockBiometricGate(lock),
        history: MemoryHistoryStore(),
        clock: () => DateTime.fromMillisecondsSinceEpoch(1792425620 * 1000,
            isUtc: true),
      );
      card = services.controllerFor(request['auth_req_id'] as String);
      await card.load();
      expect(card.phase, ApprovalPhase.ready, reason: '${card.error}');
    });

    test('whose fetch ends after the app locked opens no prompt', () async {
      network = Completer();
      final going = card.approve('123456');
      await pumpEventQueue();
      lock.lock();
      network!.complete();
      await going;
      expect(settings.keys.prompts, isEmpty);
      expect(posted, isEmpty);
      expect(card.phase, ApprovalPhase.ready, reason: 'it can be tried again');

      network = null;
      await lock.unlock();
      await card.approve('123456');
      expect(settings.keys.prompts, hasLength(1));
      expect(posted, hasLength(1));
    });

    test('that was confirmed before the lock is still sent, once', () async {
      settings.keys.whenConfirmed = lock.lock;
      await card.approve('123456');
      expect(lock.isUnlocked, isFalse);
      expect(settings.keys.prompts, hasLength(1));
      expect(posted, hasLength(1));
      expect(card.phase, ApprovalPhase.approved);
    });

    test('and every other signature with that key go through the same gate; the enrollment does not', () async {
      lock.lock();
      Future<void> sign(DeviceKeyStore keys) => keys.signApproval(
          utf8.encode('x'),
          promptTitle: 't',
          promptSubtitle: 's');
      await expectLater(
          sign(services.keys), throwsA(isA<KeyPromptCancelled>()));
      expect(settings.keys.prompts, isEmpty);
      await services.keys.signPresence(utf8.encode('x'));
      await sign(services.enrollmentKeys);
      expect(settings.keys.prompts, hasLength(1));
    });
  });

  test('codes asked for as the app locks open no prompt over the lock', () async {
    final rig = await CodesRig.create();
    rig.services;
    await rig.addAccount(account(seed: 1));
    final id = (await rig.vault.list()).single.id;
    final prompts = rig.keys.prompts;
    final reading = rig.vault.readSecret(id);
    rig.lock.lock();
    await expectLater(reading, throwsException);
    expect(rig.keys.prompts, prompts);
  });

  group('the first start after an update, with changed biometrics:', () {
    late _Updated auth;
    late LockController lock;
    late CodesRig rig;
    late List<String> events;

    setUp(() async {
      auth = _Updated();
      lock = LockController(authenticator: auth, store: MemoryLockStore());
      addTearDown(lock.dispose);
      rig = await CodesRig.create(lock: lock);
      auth.rig = rig;
      await rig.addAccount(account(seed: 1));
      rig.keys.invalidated = true;
      await lock.unlock();
      expect(lock.state, AppLockState.biometricsChanged);
      events = [];
      lock.beforeAccepting = () async => events.add(
          await rig.keys.secretLost() ? 'released first' : 'released late');
    });

    test('going on without a backup releases the device keys, before the vault is given up', () async {
      expect(await serviceOf(rig, FakeFiles()).continueWithoutBackup(), isTrue);
      await pumpEventQueue();
      expect(events, ['released first']);
      expect(lock.isUnlocked, isTrue);
      expect(await rig.vault.list(), isEmpty);
    });

    test('so does restoring a backup', () async {
      final files = FakeFiles()
        ..next = await cheapCodec().encrypt([account(seed: 2)], pass);
      final service = serviceOf(rig, files);
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      expect(await service.restoreIntoFreshVault(preview), 1);
      await pumpEventQueue();
      expect(events, ['released first']);
      expect(lock.isUnlocked, isTrue);
    });

    test('when they cannot be released, nothing is given up', () async {
      lock.beforeAccepting = () async => throw StateError('busy');
      await expectLater(serviceOf(rig, FakeFiles()).continueWithoutBackup(),
          throwsStateError);
      expect(lock.state, AppLockState.biometricsChanged);
      expect(await rig.vault.list(), hasLength(1));
      expect(await rig.keys.secretLost(), isTrue, reason: 'still told at the next start');
    });
  });

  group('the old weak key after a changed set, closed', () {
    late _WeakPhone phone;
    late CodesRig rig;

    /// The app starts: a new lock and vault over what is stored.
    (LockController, TotpVault, BackupService) start([FakeFiles? files]) {
      final lock = LockController(authenticator: phone, store: MemoryLockStore());
      addTearDown(lock.dispose);
      lock.beforeAccepting = () async => phone.approvalKeyDead = false;
      final vault = TotpVault(
          keys: rig.keys, storage: rig.storage, versions: rig.versions);
      return (
        lock,
        vault,
        BackupService(
            lock: lock,
            vault: vault,
            files: files ?? FakeFiles(),
            codec: cheapCodec())
      );
    }

    setUp(() async {
      phone = _WeakPhone();
      rig = await CodesRig.create();
      phone.rig = rig;
      rig.keys.platform.beOldAndroid();
      await rig.addAccount(account(issuer: 'Old', seed: 1));
      rig.keys.platform
        ..oldRelease = false
        ..setChanged = () => phone.isChanged;
    });

    final steps = <String, void Function(LockController)>{
      'after the release': (lock) {
        final release = lock.beforeAccepting!;
        lock.beforeAccepting = () async {
          await release();
          throw _Killed();
        };
      },
      'where the vault cannot be deleted': (_) => rig.storage.failDeletes = true,
      'after the vault file': (_) =>
          rig.storage.afterDelete = () => throw _Killed(),
      'after the version': (_) =>
          rig.versions.afterWrite = () => throw _Killed(),
      'after the keys': (_) =>
          rig.keys.platform.afterDeleteKeys = () => throw _Killed(),
      'before the new set is accepted': (_) => phone.failAccept = true,
    };
    for (final restore in [false, true]) {
      for (final MapEntry(key: step, value: fail) in steps.entries) {
        test('$step, does not open the codes to the new finger (${restore ? 'restore' : 'continue'})', () async {
          final files = FakeFiles()
            ..next = await cheapCodec()
                .encrypt([account(issuer: 'Backup', seed: 2)], pass);
          Future<void> goOn(BackupService service) async => restore
              ? await service.restoreIntoFreshVault(
                  (await service.openAfterBiometricsChanged(pass))!)
              : await service.continueWithoutBackup();

          var (lock, vault, service) = start(files);
          await lock.unlock();
          expect(lock.state, AppLockState.biometricsChanged);
          fail(lock);
          await expectLater(goOn(service), throwsA(anything));
          expect(lock.state, AppLockState.biometricsChanged);
          if (step == 'where the vault cannot be deleted') {
            // The same screen, once more.
            expect(await vault.secretsLost(), isTrue);
          }
          // Closed here. What failed works from now on.
          rig.storage
            ..failDeletes = false
            ..afterDelete = null;
          rig.versions.afterWrite = null;
          rig.keys.platform.afterDeleteKeys = null;
          phone.failAccept = false;

          (lock, vault, service) = start(files);
          await lock.unlock();
          await _opened(rig, lock, vault);
          expect(lock.state, AppLockState.biometricsChanged,
              reason: 'the change is still known');
          await goOn(service);
          await _opened(rig, lock, vault);
          expect(lock.isUnlocked, isTrue);
          expect([for (final i in await vault.list()) i.issuer],
              [if (restore) 'Backup']);
          expect(phone.noted, isFalse);
        });
      }
    }
  });

  group('the set changed and the vault key still works:', () {
    late CodesRig rig;
    late FakeFiles files;
    late BackupService service;

    setUp(() async {
      rig = await CodesRig.create();
      files = FakeFiles();
      service = serviceOf(rig, files);
      await rig.addAccount(account(issuer: 'Newer than the backup', seed: 1));
      await rig.addAccount(account(issuer: 'Same', label: 'mine', seed: 2));
      files.next = await cheapCodec().encrypt([
        account(issuer: 'Same', label: 'mine', seed: 2),
        account(issuer: 'Newer than the backup', seed: 7),
        account(issuer: 'Only in the backup', seed: 3),
      ], pass);
      rig.lock.lock();
      rig.auth.changed = true;
      await rig.lock.unlock();
      expect(rig.lock.state, AppLockState.biometricsChanged);
    });

    Future<List<(String, String)>> all() async => [
          for (final i in await rig.vault.list())
            (i.issuer, '${(await rig.vault.readSecret(i.id)).copySecret()}')
        ];
    String seed(int n) => '${account(seed: n).copySecret()}';

    test('a restore adds to what is there, skips what is there already and overwrites nothing', () async {
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      expect(preview.replaces, isFalse);
      expect(await service.restoreIntoFreshVault(preview), 2);
      await pumpEventQueue();
      expect(rig.lock.isUnlocked, isTrue);
      expect(await all(), [
        ('Newer than the backup', seed(1)),
        ('Same', seed(2)),
        ('Newer than the backup', seed(7)),
        ('Only in the backup', seed(3)),
      ]);
    });

    test('a restore that stopped half way goes on without doubling an account', () async {
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      rig.auth.failAccept = true;
      await expectLater(
          service.restoreIntoFreshVault(preview), throwsStateError);
      expect(await rig.vault.list(), hasLength(4));
      rig.auth.failAccept = false;
      await service.restoreIntoFreshVault(preview);
      expect(await rig.vault.list(), hasLength(4));
    });

    test('the preview counts only what will be added', () async {
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      expect([for (final a in preview.toAdd) a.issuer],
          ['Newer than the backup', 'Only in the backup']);
      expect(preview.duplicates, 1);
    });

    test('no secret of this phone is in memory while the file is picked', () async {
      files.waiting = Completer();
      final vault = WatchingVault(rig);
      final done = BackupService(
              lock: rig.lock, vault: vault, files: files, codec: cheapCodec())
          .openAfterBiometricsChanged(pass);
      await pumpEventQueue();
      expect(files.picks, 1);
      expect(vault.read, hasLength(2));
      expect(vault.read.every((a) => a.isWiped), isTrue);
      files.waiting!.complete(files.next);
      expect((await done)!.duplicates, 1);
    });

    test('accounts of a newer version of the app are not given up', () async {
      final file = (jsonDecode(utf8.decode(rig.storage.bytes!)) as Map)
          .cast<String, Object?>();
      final newer = rig.storage.bytes = Uint8List.fromList(
          utf8.encode(jsonEncode({...file, 'format': 2})));
      await expectLater(
          service.openAfterBiometricsChanged(pass),
          throwsA(isA<BackupRefused>().having(
              (e) => e.message, 'message', contains('Update the app'))));
      await expectLater(
          service.continueWithoutBackup(), throwsA(isA<VaultNewer>()));
      expect(rig.storage.bytes, newer);
      expect(rig.lock.state, AppLockState.biometricsChanged);
    });

    test('what still opens of a damaged vault stays', () async {
      final helper = VaultHelper(rig);
      await helper.damageRecord(0);
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      expect((preview.replaces, preview.repairs), (false, true));
      expect(await service.restoreIntoFreshVault(preview), 2);
      await pumpEventQueue();
      expect(await all(), [
        ('Same', seed(2)),
        ('Newer than the backup', seed(7)),
        ('Only in the backup', seed(3)),
      ]);
    });

    test('a restart later, a keystore that still does not say gives the accounts up', () async {
      var up = const Duration(hours: 5);
      final lock = LockController(
          authenticator: rig.auth, store: MemoryLockStore(), steady: () => up);
      addTearDown(lock.dispose);
      await lock.unlock();
      expect(lock.state, AppLockState.biometricsChanged);
      rig.keys.platform.lossUnclear = true;
      final service = BackupService(
          lock: lock, vault: rig.vault, files: files, codec: cheapCodec());
      await expectLater(
          service.continueWithoutBackup(), throwsA(isA<VaultNotOpening>()));
      expect(await rig.vault.list(), hasLength(2));
      up = const Duration(minutes: 1);
      expect(await service.continueWithoutBackup(), isTrue);
      expect(await rig.vault.list(), isEmpty);
    });

    test('a damaged vault is replaced: nothing could be added to it', () async {
      rig.storage.bytes = Uint8List.fromList([1, 2, 3]);
      final preview = (await service.openAfterBiometricsChanged(pass))!;
      expect(preview.replaces, isTrue);
      expect(await service.restoreIntoFreshVault(preview), 3);
    });

    for (final (what, unknown) in [
      ('the keystore does not say', () => rig.keys.platform.lossUnclear = true),
      ('the key does not open', () => rig.keys.platform.notOpening = true),
      ('the biometric is refused', () => rig.keys.denyAuth = true),
    ]) {
      test('$what: nothing is given up, and the user is told what helps', () async {
        var released = 0;
        rig.lock.beforeAccepting = () async => released++;
        unknown();
        final refused = what == 'the biometric is refused';
        await expectLater(
            service.openAfterBiometricsChanged(pass),
            throwsA(isA<BackupRefused>().having((e) => e.message, 'message',
                contains(refused ? 'did not pass' : 'restart the phone'))));
        await expectLater(service.continueWithoutBackup(),
            throwsA(refused ? isA<VaultAuthFailed>() : isA<VaultNotOpening>()));
        expect(released, 0);
        expect(files.picks, 0);
        expect(rig.lock.state, AppLockState.biometricsChanged);
        rig.keys.platform
          ..lossUnclear = false
          ..notOpening = false
          ..denyAuth = false;
        expect(await rig.vault.list(), hasLength(2));
      });
    }
  });

  group('keys that give no clear answer', () {
    late CodesRig rig;
    late FakeAuthenticator auth;
    late MemoryLockStore store;
    late LockController lock;
    late List<String> events;
    var wall = DateTime.utc(2026, 11, 2, 10);
    var up = const Duration(hours: 5);

    LockController start() {
      final l = LockController(
          authenticator: auth, store: store, clock: () => wall, steady: () => up);
      addTearDown(l.dispose);
      l.beforeAccepting = () async => events
          .add('release with ${(await rig.vault.list()).length} accounts');
      return l;
    }

    void restartPhone() {
      wall = wall.add(const Duration(minutes: 3));
      up = const Duration(minutes: 1);
    }

    setUp(() async {
      wall = DateTime.utc(2026, 11, 2, 10);
      up = const Duration(hours: 5);
      auth = FakeAuthenticator();
      store = MemoryLockStore();
      events = [];
      lock = start();
      rig = await CodesRig.create(lock: lock);
      await rig.addAccount(account(issuer: 'Old', seed: 1));
      auth
        ..statusResult = BiometricStatus.unclear
        ..outcome = BiometricOutcome.unclear;
    });

    test('offer no way on before a restart of the phone, whatever the wait', () async {
      await lock.unlock();
      expect(lock.lastOutcome, BiometricOutcome.unclear);
      expect(lock.canGoOnWithoutKeys, isFalse);
      wall = wall.add(const Duration(days: 2));
      up += const Duration(days: 2);
      await lock.unlock();
      expect(lock.canGoOnWithoutKeys, isFalse);
      lock.goOnWithoutKeys();
      expect(lock.state, AppLockState.locked);
    });

    test('after a restart the user may go on; until that is confirmed nothing is given up', () async {
      await lock.unlock();
      restartPhone();
      lock = start();
      await lock.unlock();
      expect(lock.canGoOnWithoutKeys, isTrue);
      lock.goOnWithoutKeys();
      expect(lock.state, AppLockState.biometricsChanged);
      expect(lock.withoutKeys, isTrue);
      await lock.tryKeysAgain();
      expect(lock.state, AppLockState.locked);
      lock.goOnWithoutKeys();
      expect(events, isEmpty);
      expect(await rig.vault.list(), hasLength(1));

      // The keys still do not answer: what they protect goes, the vault before the device keys.
      expect(
          await BackupService(
                  lock: lock, vault: rig.vault, files: FakeFiles())
              .continueWithoutBackup(),
          isTrue);
      expect(events, ['release with 0 accounts']);
      expect(lock.state, isNot(AppLockState.biometricsChanged));
      expect(await rig.vault.list(), isEmpty);
    });

    test('a restart is also seen when the phone has been on for longer than before', () async {
      up = const Duration(minutes: 2);
      await lock.unlock();
      wall = wall.add(const Duration(hours: 9));
      up = const Duration(hours: 1);
      await lock.unlock();
      expect(lock.canGoOnWithoutKeys, isTrue);
    });

    test('on an install without a key of its own the device keys are given up too', () async {
      // Such a phone says "available": only the prompt shows that the keys do not answer.
      auth.statusResult = BiometricStatus.available;
      await lock.unlock();
      restartPhone();
      await lock.unlock();
      lock.goOnWithoutKeys();
      expect(
          await BackupService(
                  lock: lock, vault: rig.vault, files: FakeFiles())
              .continueWithoutBackup(),
          isTrue);
      expect(events, ['release with 0 accounts']);
    });

    test('that answer after all give up nothing', () async {
      await lock.unlock();
      restartPhone();
      await lock.unlock();
      lock.goOnWithoutKeys();
      auth
        ..statusResult = BiometricStatus.available
        ..outcome = BiometricOutcome.success;
      final service = BackupService(
          lock: lock, vault: rig.vault, files: FakeFiles(), codec: cheapCodec());
      expect(await service.continueWithoutBackup(), isTrue);
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(lock.isUnlocked, isTrue);
      expect(await rig.vault.list(), hasLength(1));
      expect(store.unclear, isNull, reason: 'the unlock ends it');
    });

    test('and a refused biometric gives up nothing', () async {
      await lock.unlock();
      restartPhone();
      await lock.unlock();
      lock.goOnWithoutKeys();
      auth.outcome = BiometricOutcome.cancelled;
      final service =
          BackupService(lock: lock, vault: rig.vault, files: FakeFiles());
      expect(await service.continueWithoutBackup(), isFalse);
      expect(events, isEmpty);
      expect(await rig.vault.list(), hasLength(1));
    });

    test('a platform that only says so in the status (iOS) is treated the same', () async {
      auth.outcome = BiometricOutcome.success;
      await lock.unlock();
      expect(lock.lastOutcome, BiometricOutcome.unclear);
      restartPhone();
      await lock.unlock();
      lock.goOnWithoutKeys();
      expect(
          await BackupService(
                  lock: lock, vault: rig.vault, files: FakeFiles())
              .continueWithoutBackup(),
          isTrue);
      expect(events, ['release with 0 accounts']);
    });
  });

  test('a phone that does not say whether the set changed: going on gives up nothing', () async {
    final rig = await CodesRig.create();
    await rig.addAccount(account(seed: 1));
    rig.keys.invalidated = true;
    rig.lock.markBiometricsChanged();
    rig.auth.statusResult = BiometricStatus.unclear;
    await expectLater(serviceOf(rig, FakeFiles()).continueWithoutBackup(),
        throwsStateError);
    expect(rig.lock.state, AppLockState.biometricsChanged);
    expect(await rig.vault.list(), hasLength(1));
  });
}
