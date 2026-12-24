// BCHAT-076: every call made with the device token carries a proof of the device key, and a new one cannot be added without it.
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/integrity/attestation.dart';
import 'package:biatec_authenticator/security/device_proof.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../keys/fake_two_keys.dart';

/// Names what it signed, and counts, so a proof that is used twice shows.
class _Signer implements DeviceProofSigner {
  int made = 0;
  bool fails = false;
  @override
  Future<Map<String, String>> headers(
      String method, Uri url, String deviceToken) async {
    if (fails) throw StateError('no key');
    return {deviceProofHeader: '$method $url $deviceToken ${++made}'};
  }
}

void main() {
  late List<http.Request> sent;
  late _Signer signer;
  http.Response Function(http.Request) answer = (_) => http.Response('{}', 200);

  OidcEnrollmentClient client({DeviceProofSigner? proof}) => OidcEnrollmentClient(
      baseUrl: 'https://oidc.example',
      proof: proof,
      client: MockClient((r) async {
        sent.add(r);
        return answer(r);
      }));

  setUp(() {
    sent = [];
    signer = _Signer();
    answer = (_) => http.Response(
        jsonEncode({
          'nonce': 'n1',
          'recovery_code': 'AAAA-BBBB-CCCC',
          'attestation_refresh_after': 1
        }),
        200);
  });

  Future<void> callAll(OidcEnrollmentClient c) async {
    expect(await c.requestChallenge(deviceToken: 'tok'), 'n1');
    expect(
        await c.refreshAttestation(
            deviceToken: 'tok',
            challenge: 'n1',
            platformAttestation:
                const AttestationToken(kind: 'play_integrity', token: 't')),
        isNotNull);
    expect(await c.requestRecoveryCode('tok'), 'AAAA-BBBB-CCCC');
    await c.acknowledgeRecoveryCode('tok');
  }

  test('each device call of the enrollment client has its own proof for its method and URL', () async {
    final c = client(proof: signer);
    await callAll(c);
    // The same call again: a proof is good for one request.
    await c.requestRecoveryCode('tok');
    expect([for (final r in sent) r.headers[deviceProofHeader]], [
      'POST https://oidc.example/devices/challenge tok 1',
      'PUT https://oidc.example/devices/attestation tok 2',
      'POST https://oidc.example/devices/recovery-code tok 3',
      'POST https://oidc.example/devices/recovery-code/ack tok 4',
      'POST https://oidc.example/devices/recovery-code tok 5',
    ]);
    for (final r in sent) {
      expect(r.headers['Authorization'], 'Device tok');
    }
    expect(sent[1].headers['Content-Type'], startsWith('application/json'));
    expect(jsonDecode(sent[1].body), containsPair('attestation_challenge', 'n1'));
  });

  test('the calls made with the login token carry no device proof', () async {
    await client(proof: signer).requestChallenge(loginToken: 'login');
    expect(sent.single.headers['Authorization'], 'Bearer login');
    expect(sent.single.headers.containsKey(deviceProofHeader), isFalse);
  });

  test('without a usable device key nothing is sent', () async {
    signer.fails = true;
    final c = client(proof: signer);
    expect(await c.requestChallenge(deviceToken: 'tok'), isNull);
    for (final call in [
      () => c.requestRecoveryCode('tok'),
      () => c.acknowledgeRecoveryCode('tok')
    ]) {
      await expectLater(
          call(),
          throwsA(isA<EnrollmentException>()
              .having((e) => e.keyUnavailable, 'keyUnavailable', isTrue)));
    }
    expect(sent, isEmpty);
  });

  test('a refused proof is told as a wrong clock, and the call works again with the next proof', () async {
    final good = answer;
    answer = (_) => http.Response('{"error":"invalid_proof"}', 401,
        headers: {'www-authenticate': 'Device error="invalid_proof"'});
    final c = client(proof: signer);
    await expectLater(
        c.requestRecoveryCode('tok'),
        throwsA(isA<EnrollmentException>()
            .having((e) => e.refusal, 'refusal', DeviceRefusal.invalidProof)
            .having((e) => e.message, 'message', contains('clock'))));
    answer = good;
    expect(await c.requestRecoveryCode('tok'), 'AAAA-BBBB-CCCC');
  });

  test('DeviceRefusal reads the Device challenge of a 401 and nothing else', () {
    DeviceRefusal? of(int status, [String? header, String body = '']) =>
        DeviceRefusal.of(http.Response(body, status,
            headers: {if (header != null) 'www-authenticate': header}));
    expect(of(401, 'Device error="device_cancelled"'), DeviceRefusal.cancelled);
    expect(of(401, 'Bearer, device error="device_cancelled"'), DeviceRefusal.cancelled);
    expect(of(401, 'Device error="invalid_token"'), DeviceRefusal.unknownToken);
    expect(of(401, 'Device error="invalid_proof"'), DeviceRefusal.invalidProof);
    expect(of(401, 'Device error="something_new"'), isNull);
    expect(of(401, 'Bearer error="device_cancelled"'), isNull);
    expect(of(401, null, '{"error":"device_cancelled"}'), isNull);
    for (final status in [200, 403, 404, 407, 410, 503]) {
      expect(of(status, 'Device error="device_cancelled"'), isNull);
    }
  });

  test('the controller the app builds gives its signer to both of its clients', () {
    final c = EnrollmentController.forConfig(AppConfig.resolve(''),
        keys: FakeTwoKeyStore(),
        store: ObservableEnrollmentStore(MemoryEnrollmentStore()));
    expect(c.client.proof, isA<KeystoreDeviceProofSigner>());
    expect(c.devices!.proof, same(c.client.proof));
  });

  group('in the source', () {
    final sources = <String, String>{
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart'))
          f.path.replaceAll('\\', '/'): f.readAsStringSync()
    };

    test('only the known places write the Device scheme', () {
      final scheme = RegExp(r"'Device (\$|')");
      final found = {
        for (final e in sources.entries)
          if (scheme.hasMatch(e.value)) e.key: scheme.allMatches(e.value).length
      };
      // The approval client adds the proof in the same map (`_auth`); every other call goes through deviceCallHeaders.
      expect(found, {
        'lib/security/device_proof.dart': 1,
        'lib/approvals/approval_client.dart': 1,
      });
      expect(sources['lib/approvals/approval_client.dart'],
          matches(RegExp(r"'Authorization': 'Device \$deviceToken',\s*\.\.\.extra,\s*\.\.\.\?await _proof\(")));
    });

    test('the app builds no client of the device API without a signer', () {
      var built = 0;
      for (final e in sources.entries) {
        for (final m in RegExp(r'\b(?:ApprovalClient|SettingsClient|OidcEnrollmentClient)\(\s*baseUrl:[^;]*?\)[,;]').allMatches(e.value)) {
          built++;
          expect(m.group(0), contains('proof:'), reason: '${e.key}: ${m.group(0)}');
        }
      }
      expect(built, greaterThanOrEqualTo(5), reason: 'the clients were found');
    });
  });
}
