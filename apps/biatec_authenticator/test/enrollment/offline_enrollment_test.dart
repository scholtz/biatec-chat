// T-290 (issue #511): enrolling without a connection says that there is none, not that the server failed.
import 'dart:io';

import 'package:biatec_authenticator/enrollment/auth_client.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/enrollment/widgets/enrollment_problem.dart';
import 'package:biatec_authenticator/integrity/attestation.dart';
import 'package:biatec_authenticator/security/pinning/pinned_http.dart';
import 'package:biatec_authenticator/security/pinning/pin_policy.dart';
import 'package:biatec_authenticator/security/pinning/pinning_texts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart' show Locale;

import '../keys/fake_two_keys.dart';
import '../security/fake_proof.dart';

class _None implements AttestationProvider {
  @override
  Future<bool> supported() async => false;
  @override
  Future<AttestationToken?> token(String nonce) async => null;
}

const _request = AuthRequest(
    clientId: 'app',
    redirectUri: 'app:/cb',
    scope: 'openid',
    prompt: 'login',
    maxAge: 0,
    discoveryUrl: 'https://oidc.example/.well-known/openid-configuration');

void main() {
  OidcEnrollmentClient client(Object error) => OidcEnrollmentClient(
      baseUrl: 'http://oidc',
      proof: const FakeDeviceProof(),
      client: MockClient((_) async => throw error));

  Future<EnrollmentState> enroll(Object error) async {
    final c = EnrollmentController(
        keys: FakeTwoKeyStore(),
        store: ObservableEnrollmentStore(MemoryEnrollmentStore()),
        client: client(error),
        attestation: _None());
    await c.enroll(loginToken: 'login-alice');
    return c.state;
  }

  test('a phone without a connection: "Cannot reach", and no word of the server', () async {
    for (final error in [
      const SocketException('Failed host lookup'),
      http.ClientException('Connection closed'),
    ]) {
      final state = await enroll(error);
      expect(state.phase, EnrollmentPhase.failed);
      expect(classifyEnrollmentError(state.error!).kind, EnrollmentProblemKind.network,
          reason: state.error);
    }
  });

  test('a connection that is not trusted keeps its own reason', () async {
    const refused = PinningException(PinDecision.pinMismatch, 'oidc');
    final state = await enroll(refused);
    expect(state.error, contains(refused.message));
    expect(classifyEnrollmentError(state.error!).kind, isNot(EnrollmentProblemKind.network));
  });

  test('the refresh of an attestation stays quiet: there is no challenge then', () async {
    expect(await client(const SocketException('x')).requestChallenge(deviceToken: 't'), isNull);
    await expectLater(client(const SocketException('x')).requestChallenge(loginToken: 't'),
        throwsA(isA<EnrollmentException>().having((e) => e.notReached, 'notReached', isTrue)));
  });

  group('the sign-in', () {
    Future<LoginFailed> failure(Object error) async {
      try {
        await AppAuthClient(http: () => MockClient((_) async => throw error)).signIn(_request);
      } on LoginFailed catch (e) {
        return e;
      }
      fail('signed in');
    }

    EnrollmentProblem problem(LoginFailed e, [Locale? locale]) => classifyEnrollmentError(
        '${EnrollmentController.loginFailedPrefix} ${e.message}', locale: locale);

    test('no connection is told as such, in the language of the screen', () async {
      for (final error in [const SocketException('no route'), http.ClientException('closed')]) {
        final e = await failure(error);
        expect(problem(e).kind, EnrollmentProblemKind.network, reason: '$error');
        expect(problem(e).title, 'Cannot reach Biatec OIDC');
        expect(problem(e, const Locale('sk')).title, isNot(contains('Cannot')));
      }
    });

    test('a refused certificate is not "no connection": each case keeps its words, in English and Slovak', () async {
      for (final d in [PinDecision.untrusted, PinDecision.wrongHost, PinDecision.expired, PinDecision.notYetValid]) {
        final e = await failure(PinningException(d, 'oidc.example'));
        for (final locale in const [Locale('en'), Locale('sk')]) {
          expect(problem(e, locale).kind, EnrollmentProblemKind.signInFailed);
          expect(problem(e, locale).message, contains(PinningTexts.of(locale).refusal(d, 'oidc.example')));
        }
      }
    });
  });
}
