import 'dart:convert';

import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_screen.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/keys/key_security_level.dart';
import '../security/fake_proof.dart';
import '../keys/fake_two_keys.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A store whose reads and writes can be made to fail.
class FlakyStore extends MemoryEnrollmentStore {
  bool failWrite = false;
  bool failRead = false;

  @override
  Future<void> write(EnrollmentRecord record) async {
    if (failWrite) throw Exception('secure storage unavailable');
    return super.write(record);
  }

  @override
  Future<EnrollmentRecord?> read() async {
    if (failRead) throw const FormatException('corrupt');
    return super.read();
  }
}

void main() {
  final t0 = DateTime.utc(2026, 10, 19, 9);
  late DateTime clock;
  late FakeTwoKeyStore keys;
  late FlakyStore store;
  late List<http.Request> requests;
  late String lastKid;
  late String lastPresenceKid;
  late int activeAtSeconds;
  var acknowledged = false;

  EnrollmentController build(http.Response Function(http.Request) respond) {
    final client = MockClient((r) async {
      requests.add(r);
      // Recovery code endpoints behave like the mock: refused while inactive
      // (rule 7), served after activation, 409 once acknowledged.
      if (r.url.path == '/devices/recovery-code') {
        if (clock.millisecondsSinceEpoch ~/ 1000 < activeAtSeconds) {
          return http.Response('{"error":"access_denied"}', 403);
        }
        if (acknowledged) return http.Response('{"error":"conflict"}', 409);
        return http.Response('{"recovery_code":"AAAA-BBBB-CCCC"}', 200);
      }
      if (r.url.path == '/devices/recovery-code/ack') {
        acknowledged = true;
        return http.Response('{"acknowledged":true}', 200);
      }
      if (r.url.path == '/devices/challenge') {
        return http.Response(jsonEncode({'nonce': 'n' * 32}), 200);
      }
      if (r.url.path == '/devices') {
        lastKid = (jsonDecode(r.body) as Map)['kid'] as String;
        lastPresenceKid = (jsonDecode(r.body) as Map)['presence_kid'] as String;
      }
      return respond(r);
    });
    return EnrollmentController(
      keys: keys,
      // As in the app: the store keeps an enrollment whose write failed.
      store: ObservableEnrollmentStore(store, clock: () => clock),
      client: OidcEnrollmentClient(proof: const FakeDeviceProof(), baseUrl: 'http://mock', client: client),
      clock: () => clock,
    );
  }

  http.Response created({int? activeAt, String? recovery}) {
    activeAtSeconds = activeAt ??
        t0.add(const Duration(hours: 24)).millisecondsSinceEpoch ~/ 1000;
    return http.Response(
      jsonEncode({
        'kid': lastKid,
        'active': false,
        'active_at': activeAtSeconds,
        'device_token': 'tok',
        'attestation': 'a.b.c',
        'presence_kid': lastPresenceKid,
        'presence_attestation': 'p.b.c',
        if (recovery != null) 'recovery_code': recovery,
      }),
      201,
    );
  }

  setUp(() {
    clock = t0;
    keys = FakeTwoKeyStore();
    store = FlakyStore();
    requests = [];
    acknowledged = false;
    activeAtSeconds = 1 << 40;
  });

  group('state machine', () {
    test('starts not enrolled', () {
      expect(build((_) => created()).state.phase, EnrollmentPhase.notEnrolled);
    });

    test('enrollment sends the public key only and becomes inactive', () async {
      final c = build((_) => created());
      final phases = <EnrollmentPhase>[];
      c.addListener(() => phases.add(c.state.phase));
      await c.enroll(loginToken: 'login-alice');

      expect(phases, [
        EnrollmentPhase.generatingKey,
        EnrollmentPhase.enrolling,
        EnrollmentPhase.inactive,
      ]);
      expect(requests.first.url.toString(), 'http://mock/devices/challenge');
      final req = requests.last;
      expect(req.url.toString(), 'http://mock/devices');
      expect(req.headers['Authorization'], 'Bearer login-alice');
      final body = jsonDecode(req.body) as Map<String, Object?>;
      expect(body['public_key'], keys.keys!.approval.toJwk());
      expect(body['presence_public_key'], keys.keys!.presence.toJwk());
      expect(body['presence_kid'], keys.keys!.presence.kid);
      final jws = RegExp(r'^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$');
      expect(body['approval_proof'], matches(jws));
      expect(body['presence_proof'], matches(jws));
      expect(body.containsKey('d'), isFalse);
      // One biometric prompt (the approval proof); the presence proof needs none.
      expect(keys.prompts, 1);
      expect(keys.presenceSigns, 1);
      expect(c.state.record!.presenceKid, keys.keys!.presence.kid);
      expect(c.state.record!.presenceAttestation, 'p.b.c');
      expect(c.state.remaining(clock), const Duration(hours: 24));
    });

    test('inactive turns active once the delay has passed', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      clock = t0.add(const Duration(hours: 23, minutes: 59));
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.inactive);
      expect(c.recoveryCodeToShow, isNull);

      clock = t0.add(const Duration(hours: 24));
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.activeRecoveryPending);
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
    });

    test(
        'forgetting the recovery code drops it from memory, and it can be fetched again',
        () async {
      final c =
          build((_) => created(activeAt: t0.millisecondsSinceEpoch ~/ 1000));
      await c.enroll(
          loginToken: 'login-alice', recoveryCode: 'CCCC-DDDD-EEEE');
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
      c.forgetRecoveryCode();
      expect(c.recoveryCodeToShow, isNull);
      await c.loadRecoveryCode();
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
    });

    test('a recovery code makes the device active at once, and naming an active device does not',
        () async {
      final c =
          build((_) => created(activeAt: t0.millisecondsSinceEpoch ~/ 1000));
      await c.enroll(
          loginToken: 'login-alice', recoveryCode: 'CCCC-DDDD-EEEE');
      // The code is fetched after activation, also for an approved device.
      expect(c.state.phase, EnrollmentPhase.activeRecoveryPending);
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
      final body = jsonDecode(
              requests.firstWhere((r) => r.url.path == '/devices').body)
          as Map;
      expect(body['activation'],
          {'kind': 'recovery_code', 'code': 'CCCC-DDDD-EEEE'});
      expect(body.containsKey('approved_by_kid'), isFalse);
    });

    test('recovery code is shown once, then erased', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      clock = t0.add(const Duration(hours: 25));
      await c.refresh();
      await c.acknowledgeRecoveryCode();
      expect(c.state.phase, EnrollmentPhase.active);
      expect(c.recoveryCodeToShow, isNull);

      // A restart reads the persisted record and does not show it again.
      final fresh = build((_) => created());
      await fresh.refresh();
      expect(fresh.state.phase, EnrollmentPhase.active);
      expect(fresh.recoveryCodeToShow, isNull);
      expect(
          jsonEncode((await store.read())!.toJson()), isNot(contains('AAAA')));
      expect(acknowledged, isTrue);
    });

    test('the recovery code is not requested while inactive', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      await c.refresh();
      expect(requests.map((r) => r.url.path),
          ['/devices/challenge', '/devices']);
    });

    test('a recovery code in the enrollment response is ignored, not stored',
        () async {
      final c = build((_) => created(recovery: 'EVIL-EVIL-EVIL'));
      await c.enroll(loginToken: 'login-alice');
      expect(c.recoveryCodeToShow, isNull);
      expect(
          jsonEncode((await store.read())!.toJson()), isNot(contains('EVIL')));
      clock = t0.add(const Duration(hours: 24));
      await c.refresh();
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
    });

    test('a failed code fetch can be retried', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      acknowledged = true; // the server answers 409 now
      clock = t0.add(const Duration(hours: 24));
      await c.refresh();
      expect(c.recoveryCodeToShow, isNull);
      expect(c.recoveryCodeError, contains('409'));
      acknowledged = false;
      await c.loadRecoveryCode();
      expect(c.recoveryCodeToShow, 'AAAA-BBBB-CCCC');
      expect(c.recoveryCodeError, isNull);
    });

    test('an enrollment state survives a restart', () async {
      await build((_) => created()).enroll(loginToken: 'login-alice');
      final fresh = build((_) => created());
      await fresh.refresh();
      expect(fresh.state.phase, EnrollmentPhase.inactive);
    });

    test('server refusal fails, removes the key and allows retry', () async {
      var attempt = 0;
      final c = build((_) => ++attempt == 1
          ? http.Response('{"error":"access_denied"}', 403)
          : created());
      await c.enroll(loginToken: 'bad');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(c.state.error, contains('403'));
      expect(keys.deleteCalls, 1);
      expect(keys.generated, hasLength(1));

      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.inactive);
    });

    test('key generation failure fails without calling the server', () async {
      keys.failGenerate = true;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(requests, isEmpty);
    });

    for (final level in [KeySecurityLevel.software, KeySecurityLevel.unknown]) {
      test('a key the keystore holds as ${level.wire} is refused and removed',
          () async {
        keys.level = level;
        final c = build((_) => created());
        await c.enroll(loginToken: 'login-alice');
        expect(c.state.phase, EnrollmentPhase.failed);
        expect(c.state.error, contains('cannot protect approvals'));
        expect(requests, isEmpty,
            reason: 'the server never sees a software key');
        expect(keys.deleteCalls, greaterThan(0));
        expect(keys.keys, isNull);
        expect(c.keyLevel, isNull);
      });
    }

    for (final level in [
      KeySecurityLevel.secureEnclave,
      KeySecurityLevel.strongBox,
      KeySecurityLevel.trustedEnvironment,
      KeySecurityLevel.hardware,
      KeySecurityLevel.tpm,
      // A Windows computer without a usable TPM: enrolled, and the level is kept so that the screens can warn.
      KeySecurityLevel.windowsAccount,
    ]) {
      test('a ${level.wire} key is enrolled and its level is kept for display',
          () async {
        keys.level = level;
        final c = build((_) => created());
        await c.enroll(loginToken: 'login-alice');
        expect(c.state.phase, EnrollmentPhase.inactive);
        expect(c.keyLevel, level);
      });
    }

    test('the plugin refusing a software key reads as not in secure hardware',
        () async {
      keys.pluginRefuses = true;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(c.state.error, contains('cannot protect approvals'));
      expect(c.state.error, isNot(contains('Bad state')));
      expect(requests, isEmpty);
    });

    test(
        'an unknown level is explained, not shown as a keystore called unknown',
        () async {
      keys.level = KeySecurityLevel.unknown;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      // The approval key is refused whatever the reason.
      expect(c.state.error, contains('cannot protect approvals'));
    });

    test('a refused enrollment leaves no level behind for the next key',
        () async {
      keys.level = KeySecurityLevel.software;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      keys.level = KeySecurityLevel.strongBox;
      await c.enroll(loginToken: 'login-alice');
      expect(c.keyLevel, KeySecurityLevel.strongBox);
    });

    test('after a restart the level is read back from the keystore', () async {
      keys.level = KeySecurityLevel.strongBox;
      final first = build((_) => created());
      await first.enroll(loginToken: 'login-alice');
      final restarted = build((_) => created());
      expect(restarted.keyLevel, isNull);
      await restarted.refresh();
      expect(restarted.keyLevel, KeySecurityLevel.strongBox);
    });

    test('empty login token is refused locally', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: '  ');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(requests, isEmpty);
    });

    test('each install enrolls with its own kid', () async {
      final a = build((_) => created());
      await a.enroll(loginToken: 'login-alice');
      final kidA = lastKid;

      final otherStore = FlakyStore();
      final b = EnrollmentController(
        keys: FakeTwoKeyStore(KeySecurityLevel.trustedEnvironment, 10),
        store: ObservableEnrollmentStore(otherStore),
        client: OidcEnrollmentClient(proof: const FakeDeviceProof(), 
            baseUrl: 'http://mock',
            client: MockClient((r) async {
              if (r.url.path == '/devices/challenge') {
                return http.Response(jsonEncode({'nonce': 'n' * 32}), 200);
              }
              lastKid = (jsonDecode(r.body) as Map)['kid'] as String;
              lastPresenceKid =
                  (jsonDecode(r.body) as Map)['presence_kid'] as String;
              return created();
            })),
        clock: () => clock,
      );
      await b.enroll(loginToken: 'login-bob');
      expect(lastKid, isNot(kidA));
      expect(kidA, startsWith('biatec-approve-'));
    });

    test('a refusal discards the alias and a retry mints a new one', () async {
      var attempt = 0;
      final c = build((_) =>
          ++attempt == 1 ? http.Response('{"error":"x"}', 403) : created());
      await c.enroll(loginToken: 'bad');
      expect(await store.readAlias(), isNull);
      await c.enroll(loginToken: 'login-alice');
      expect(keys.generated, hasLength(2));
      expect(keys.generated[0], isNot(keys.generated[1]));
    });

    test('a non-object 201 body fails instead of hanging in enrolling',
        () async {
      final c = build((_) => http.Response('[1,2]', 201));
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(c.state.error, isNotNull);
    });

    test('a malformed key from the keystore fails instead of hanging',
        () async {
      keys.throwTypeError = true;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.failed);
      expect(requests, isEmpty);
    });

    test('a failed storage write keeps the enrollment and retries later',
        () async {
      store.failWrite = true;
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.inactive);
      expect(c.state.error, contains('could not save'));
      expect(keys.deleteCalls, 0);

      store.failWrite = false;
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.inactive,
          reason: 'served from memory');
      expect(await store.read(), isNull, reason: 'not tried again so soon');
      clock = clock.add(ObservableEnrollmentStore.saveRetryEvery);
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.inactive);
      expect(c.state.error, isNull);
      expect((await store.read())!.kid, lastKid);
    });

    test('after a sign-out a new enrollment whose write fails is still kept',
        () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      await store.clear();
      c.signOut();
      expect(c.state.phase, EnrollmentPhase.notEnrolled);

      store.failWrite = true;
      await c.enroll(loginToken: 'login-alice');
      expect(c.state.phase, EnrollmentPhase.inactive);
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.inactive,
          reason: 'held in memory, as for any failed write');
    });

    test('a corrupt stored record counts as not enrolled', () async {
      store.failRead = true;
      final c = build((_) => created());
      await c.refresh();
      expect(c.state.phase, EnrollmentPhase.notEnrolled);
    });

    test('enrolling twice is ignored', () async {
      final c = build((_) => created());
      await c.enroll(loginToken: 'login-alice');
      await c.enroll(loginToken: 'login-alice');
      expect(requests.where((r) => r.url.path == '/devices'), hasLength(1));
    });
  });

  group('screen', () {
    Future<EnrollmentController> pump(WidgetTester tester) async {
      final c = build((_) => created());
      await tester.pumpWidget(MaterialApp(
        home: EnrollmentScreen(config: AppConfig.resolve(''), controller: c),
      ));
      return c;
    }

    testWidgets('shows the inactive state during the delay', (tester) async {
      final c = await pump(tester);
      await tester.runAsync(() => c.enroll(loginToken: 'login-alice'));
      await tester.pump();
      expect(find.text('Device inactive'), findsOneWidget);
      expect(find.textContaining('24:00:00'), findsOneWidget);
      expect(find.text('Recovery code'), findsNothing);
      // Dispose the screen so its ticker is cancelled.
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('shows the recovery code after activation', (tester) async {
      final c = await pump(tester);
      await tester.runAsync(() async {
        await c.enroll(loginToken: 'login-alice');
        clock = t0.add(const Duration(hours: 24));
        await c.refresh();
      });
      await tester.pump();
      expect(find.text('Recovery code'), findsOneWidget);
      expect(find.text('AAAA-BBBB-CCCC'), findsOneWidget);

      await tester.tap(find.byKey(const Key('recovery-confirm')));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.text('I have saved it'));
        // The acknowledgement is asynchronous (HTTP call, then storage write).
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text('AAAA-BBBB-CCCC'), findsNothing);
      expect(find.text('This device is enrolled and active.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
