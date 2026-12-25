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
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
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

class _Failing extends FlutterAppAuth {
  _Failing(this.type, this.code);
  final String type;
  final String code;

  @override
  Future<AuthorizationTokenResponse> authorizeAndExchangeCode(
          AuthorizationTokenRequest request) async =>
      throw FlutterAppAuthPlatformException(
          code: 'discovery_failed',
          message: 'Error retrieving discovery document: Network error',
          platformErrorDetails:
              FlutterAppAuthPlatformErrorDetails(type: type, code: code));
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
    Future<LoginFailed> failure(String type, String code) async {
      try {
        await AppAuthClient(_Failing(type, code)).signIn(_request);
      } on LoginFailed catch (e) {
        return e;
      }
      fail('signed in');
    }

    EnrollmentProblem problem(LoginFailed e, [Locale? locale]) => classifyEnrollmentError(
        '${EnrollmentController.loginFailedPrefix} ${e.message}', locale: locale);

    test('no connection, as Android and as iOS report it', () async {
      for (final (type, code) in [('0', '3'), ('org.openid.appauth.general', '-5')]) {
        final e = await failure(type, code);
        expect(problem(e).kind, EnrollmentProblemKind.network, reason: type);
        expect(problem(e).title, 'Cannot reach Biatec OIDC');
        expect(problem(e, const Locale('sk')).message, isNot(contains('discovery')));
      }
    });

    test('every other failure keeps its reason', () async {
      for (final (type, code) in [('0', '5'), ('2', '3'), ('org.openid.appauth.oauth_token', '-5')]) {
        final e = await failure(type, code);
        expect(e.message, contains('discovery document'), reason: type);
        expect(problem(e).kind, EnrollmentProblemKind.signInFailed);
      }
    });

    test('a platform error without details is told as before', () {
      expect(isNetworkError(FlutterAppAuthPlatformErrorDetails()), isFalse);
      expect(PlatformException(code: 'x'), isNot(isA<FlutterAppAuthPlatformException>()));
    });
  });
}
