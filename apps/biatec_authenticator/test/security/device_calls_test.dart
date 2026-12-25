// BCHAT-076: every call made with the device token carries a proof of the device key, and a new one cannot be added without it.
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_texts.dart';
import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/keys/key_texts.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/integrity/attestation.dart';
import 'package:biatec_authenticator/security/device_proof.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../keys/fake_two_keys.dart';
import '../l10n/source_scan.dart';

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

  OidcEnrollmentClient client({required DeviceProofSigner proof}) => OidcEnrollmentClient(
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

  test('a device key that cannot sign is not "offline" in the approval client either, and a receipt is not said to have perhaps arrived', () async {
    final c = ApprovalClient(
        baseUrl: 'https://oidc.example',
        proof: signer..fails = true,
        client: MockClient((r) async {
          sent.add(r);
          return http.Response('{}', 200);
        }));
    // Without the technical text of the exception ("Bad state: no key").
    final why = ApprovalTexts.of().text('proofFailed', {'why': KeyTexts.of().text('couldNotSign')});
    for (final call in <Future<Object?> Function()>[
      () => c.pending('tok'),
      () => c.fetch('tok', 'a'),
      () => c.postReceipt('tok', 'a', const {}),
      () => c.hubTicket('tok'),
      () => c.fetchLink('tok', 'l', 's'),
      () => c.postLinkReceipt('tok', 'l', 's', const {}),
    ]) {
      await expectLater(
          call,
          throwsA(isA<ApprovalException>()
              .having((e) => e.offline, 'offline', isFalse)
              .having((e) => e.message, 'message', why)));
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

  // The clients cannot be built without a signer (a required parameter). What is left to check is that no other code writes the scheme itself.
  group('the Device scheme', () {
    /// The strings of [source] that start an `Authorization: Device` value, however they are quoted or put together.
    int schemes(String source) => scan(source)
        .literals
        .where((l) => RegExp(r'^\s*(?:Authorization:\s*)?(?:Device\s*|device\s+)$')
            .hasMatch(l.value))
        .length;

    test('is written in one place', () {
      final found = {
        for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
          if (f.path.endsWith('.dart') && schemes(f.readAsStringSync()) > 0)
            f.path.replaceAll('\\', '/'): schemes(f.readAsStringSync())
      };
      expect(found, {'lib/security/device_proof.dart': 1});
    });

    test('is found in any quotes, and a text that starts with the word is not one', () {
      for (final code in [
        r"h['Authorization'] = 'Device $token';",
        r'h["Authorization"] = "Device $token";',
        r'h["a"] = """Device ${r.deviceToken}""";',
        r"h['a'] = '''Device $token''';",
        r"h['a'] = 'Device ' + token;",
        r'h["a"] = "Device " "$token";',
        r"h['a'] = ['Device', token].join(' ');",
        r"h['a'] = 'device $token';",
      ]) {
        expect(schemes(code), greaterThan(0), reason: code);
      }
      for (final code in [
        "const {'deviceTitle': 'Device added'};",
        r"t('Device key id: $kid');",
        "json['device'];",
        r"// 'Device $token'",
      ]) {
        expect(schemes(code), 0, reason: code);
      }
    });
  });
}
