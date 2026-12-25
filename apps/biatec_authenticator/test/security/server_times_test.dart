// T-290 (issue #511): a time from Biatec OIDC that no clock can hold does not take a screen away.
import 'dart:convert';

import 'package:biatec_authenticator/approvals/unix_time.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/security/settings_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'fake_proof.dart';

/// As JSON has them: `1e999` reads as infinity.
const _tooFar = ['8640000000001', '9007199254740991', '1e30', '1e999'];
const _tooEarly = ['-1', '-8640000000001', '-1e30', '-1e999'];

final _last = DateTime.fromMillisecondsSinceEpoch(maxUnixSeconds * 1000, isUtc: true);

void main() {
  test('unixTimeOf holds every number', () {
    for (final n in _tooFar) {
      expect(unixTimeOf(jsonDecode(n) as num), _last, reason: n);
      expect(isUnixTime(jsonDecode(n)), isFalse, reason: n);
    }
    for (final n in _tooEarly) {
      expect(unixTimeOf(jsonDecode(n) as num).isBefore(DateTime.utc(1970)), isTrue, reason: n);
      expect(isUnixTime(jsonDecode(n)), isFalse, reason: n);
    }
    expect(unixTimeOf(1792425600.9), unixTime(1792425600));
    expect(isUnixTime(0), isTrue);
    expect(isUnixTime(maxUnixSeconds), isTrue);
    expect(isUnixTime('0'), isFalse);
  });

  group('the settings client', () {
    SettingsClient client(String body) => SettingsClient(
        baseUrl: 'http://oidc.test',
        proof: const FakeDeviceProof(),
        client: MockClient((_) async =>
            http.Response(body, 200, headers: {'content-type': 'application/json'})));

    test('the list of devices loads, and a device far in the future stays one that waits', () async {
      for (final n in [..._tooFar, ..._tooEarly]) {
        final devices = await client(
                '{"devices":[{"kid":"dev-1","current":true,"active":false,"active_at":$n}]}')
            .devices('dev-token');
        expect(devices.single.active, isFalse, reason: n);
        expect(devices.single.activeAt.isAfter(DateTime.utc(2100)), _tooFar.contains(n), reason: n);
      }
    });

    test('the services load: a pause never ends early, and a link time that is none is not shown', () async {
      for (final n in _tooFar) {
        final s = await client('{"sub":"a","biometric_required":true,"threshold_eur":"10.00",'
                '"clients":[{"client_id":"c","linked_at":$n,"paused_until":$n,'
                '"pauses":[{"origin":"https://a.example","paused_until":$n}]}]}')
            .settings('dev-token');
        final c = s.clients.single;
        expect(c.linkedAt, isNull, reason: n);
        expect(c.pausedUntil, _last, reason: n);
        expect(c.pauses.single.pausedUntil, _last, reason: n);
      }
    });
  });

  group('the enrollment client', () {
    String created(String activeAt, {String refresh = '1792425600'}) =>
        '{"kid":"k","device_token":"t","attestation":"a","presence_kid":"p","presence_attestation":"pa","active_at":$activeAt,'
        '"attestation_refresh_after":$refresh}';

    test('an activation time out of range is an answer that cannot be read, not a crash and not an active device', () {
      for (final n in [..._tooFar, ..._tooEarly]) {
        expect(() => OidcEnrollmentClient.parseResponse(201, created(n)),
            throwsA(isA<EnrollmentException>().having((e) => e.message, 'message', startsWith('Malformed'))), reason: n);
      }
      expect(OidcEnrollmentClient.parseResponse(201, created('1792425600')).activeAt,
          unixTime(1792425600));
    });

    test('a refresh time out of range does not stop the enrollment', () {
      for (final n in [..._tooFar, ..._tooEarly]) {
        expect(
            OidcEnrollmentClient.parseResponse(201, created('1792425600', refresh: n))
                .attestationRefreshAfter,
            isNotNull,
            reason: n);
      }
    });
  });
}
