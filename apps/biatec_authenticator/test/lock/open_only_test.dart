// T-281: a prompt is opened only while the app is open, whatever the caller waited for, and the first start after an update gives up what belonged to the old biometrics.
import 'dart:async';
import 'dart:convert';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_controller.dart';
import 'package:biatec_authenticator/approvals/approval_services.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/keys/device_key_store.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../approvals/approval_test.dart' show vectorRequest;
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
