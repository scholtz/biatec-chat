// The phone's sign-in (T-284): AppAuth does the browser part only; the discovery document and the exchange of the code go through the app's own client.
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/enrollment/auth_client.dart';
import 'package:biatec_authenticator/security/pinning/pin_policy.dart';
import 'package:biatec_authenticator/security/pinning/pinned_http.dart';
import 'package:biatec_authenticator/security/pinning/pinning_texts.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../pinning/test_authority.dart';

const _issuer = 'https://oidc.example';

/// AppAuth as far as the app uses it. The call that would make AppAuth talk to the provider itself is an error.
class _Browser extends FlutterAppAuth {
  _Browser({this.answer = const AuthorizationResponse(authorizationCode: 'code-1', codeVerifier: 'verifier-1', nonce: 'nonce-1'), this.during});
  final AuthorizationResponse answer;
  final Future<void> Function()? during;
  final requests = <AuthorizationRequest>[];

  @override
  Future<AuthorizationResponse> authorize(AuthorizationRequest request) async {
    requests.add(request);
    await during?.call();
    return answer;
  }

  @override
  Future<AuthorizationTokenResponse> authorizeAndExchangeCode(AuthorizationTokenRequest request) =>
      fail('AppAuth must not call the provider');
}

String _idToken(Map<String, Object?> claims) {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'RS256'})}.${part(claims)}.c2ln';
}

int _seconds(Duration fromNow) => DateTime.now().add(fromNow).millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _claims([Map<String, Object?> change = const {}]) => {
      'iss': _issuer,
      'aud': 'app',
      'nonce': 'nonce-1',
      'iat': _seconds(Duration.zero),
      'exp': _seconds(const Duration(minutes: 5)),
      ...change,
    }..removeWhere((_, v) => v == null);

AuthRequest _request([String issuer = _issuer]) => AuthRequest(
    clientId: 'app', redirectUri: 'app:/cb', discoveryUrl: '$issuer/.well-known/openid-configuration');

Map<String, Object?> _document(String issuer) => {
      'issuer': issuer,
      'authorization_endpoint': '$issuer/authorize',
      'token_endpoint': '$issuer/token',
      'code_challenge_methods_supported': ['S256'],
    };

void main() {
  Matcher failsWith(String text) =>
      throwsA(isA<LoginFailed>().having((e) => e.message, 'message', contains(text)));

  group('the calls of the app', () {
    late List<http.Request> sent;
    setUp(() => sent = []);

    AppAuthClient client(_Browser browser, {Map<String, Object?>? document, Map<String, Object?>? claims}) =>
        AppAuthClient(
            appAuth: browser,
            http: () => MockClient((q) async {
                  sent.add(q);
                  return http.Response(
                      jsonEncode(q.method == 'GET'
                          ? document ?? _document(_issuer)
                          : {'access_token': 'access-1', 'token_type': 'Bearer', 'id_token': _idToken(claims ?? _claims())}),
                      200);
                }));

    test('AppAuth gets the checked endpoints and the login rules; the app redeems the code with AppAuth\'s verifier', () async {
      final browser = _Browser();
      expect(await client(browser).signIn(_request()), 'access-1');
      final r = browser.requests.single;
      expect(r.discoveryUrl, isNull);
      expect(r.issuer, isNull);
      expect(r.serviceConfiguration!.authorizationEndpoint, '$_issuer/authorize');
      expect(r.serviceConfiguration!.tokenEndpoint, '$_issuer/token');
      expect(r.scopes, ['openid', 'enroll-device']);
      expect(r.promptValues, ['login']);
      expect(r.additionalParameters, {'max_age': '0'});
      expect(r.allowInsecureConnections, isFalse);
      expect(r.externalUserAgent, ExternalUserAgent.ephemeralAsWebAuthenticationSession);
      // AppAuth makes the state and the nonce itself, new for every sign-in.
      expect(r.nonce, isNull);
      expect(sent.map((q) => '${q.method} ${q.url}'),
          ['GET $_issuer/.well-known/openid-configuration', 'POST $_issuer/token']);
      expect(sent.last.bodyFields, {
        'grant_type': 'authorization_code',
        'code': 'code-1',
        'redirect_uri': 'app:/cb',
        'client_id': 'app',
        'code_verifier': 'verifier-1',
      });
      expect(sent.every((q) => !q.followRedirects), isTrue);
    });

    test('a discovery document of another issuer, or with an endpoint elsewhere, opens no browser', () async {
      for (final (document, text) in [
        ({..._document(_issuer), 'issuer': 'https://evil.example'}, 'another issuer'),
        ({..._document(_issuer), 'authorization_endpoint': 'https://evil.example/authorize'}, 'authorization_endpoint'),
        ({..._document(_issuer), 'token_endpoint': 'https://evil.example/token'}, 'token_endpoint'),
        ({..._document(_issuer), 'token_endpoint': 'http://oidc.example/token'}, 'token_endpoint'),
        ({..._document(_issuer), 'code_challenge_methods_supported': ['plain']}, 'PKCE'),
      ]) {
        final browser = _Browser();
        await expectLater(client(browser, document: document).signIn(_request()), failsWith(text));
        expect(browser.requests, isEmpty, reason: text);
      }
    });

    test('the ID token must be of this sign-in, issuer, app and time, as AppAuth asked', () async {
      for (final (change, text) in <(Map<String, Object?>, String)>[
        ({'nonce': 'other'}, 'not for this sign-in'),
        ({'nonce': null}, 'not for this sign-in'),
        ({'iss': 'https://evil.example'}, 'another issuer'),
        ({'iss': null}, 'cannot be read'),
        ({'exp': null}, 'cannot be read'),
        ({'iat': null}, 'cannot be read'),
        ({'exp': _seconds(const Duration(seconds: -5))}, 'not valid at this time'),
        ({'iat': _seconds(const Duration(minutes: -11))}, 'not valid at this time'),
        ({'iat': _seconds(const Duration(minutes: 11))}, 'not valid at this time'),
        ({'aud': 'other'}, 'another application'),
      ]) {
        await expectLater(client(_Browser(), claims: _claims(change)).signIn(_request()), failsWith(text), reason: '$change');
      }
    });

    test('a login that is too old is left to the server, which starts it again', () async {
      final old = _claims({'auth_time': _seconds(const Duration(hours: -1))});
      expect(await client(_Browser(), claims: old).signIn(_request()), 'access-1');
    });

    test('an answer without a code, verifier or nonce is a failed sign-in, and nothing is redeemed', () async {
      for (final answer in const [
        AuthorizationResponse(codeVerifier: 'v', nonce: 'n'),
        AuthorizationResponse(authorizationCode: 'c', nonce: 'n'),
        AuthorizationResponse(authorizationCode: 'c', codeVerifier: 'v'),
      ]) {
        await expectLater(client(_Browser(answer: answer)).signIn(_request()), failsWith('could not be completed'));
      }
      expect(sent.where((q) => q.method == 'POST'), isEmpty);
    });

    test('closing the browser is a cancelled sign-in', () async {
      final browser = _Browser(
          during: () async => throw FlutterAppAuthUserCancelledException(
              code: 'authorize_failed', platformErrorDetails: FlutterAppAuthPlatformErrorDetails()));
      await expectLater(client(browser).signIn(_request()), throwsA(isA<LoginCancelled>()));
    });

    test('a phone build signs in through the pinned client', () {
      final auth = authClientFor(const AppConfig(
          oidcBaseUrl: 'https://oidc.biatec.io', isMock: false, redirectUri: 'https://oidc.biatec.io/app/authenticator/callback'));
      expect(auth, isA<AppAuthClient>());
      expect(File('lib/enrollment/auth_client.dart').readAsStringSync(),
          contains('AppAuthClient(http: () => PinnedHttp.clientFor(config.oidcBaseUrl))'));
    });
  });

  group('over TLS', () {
    late Directory dir;
    late TestCertificate root, foreign;
    late TestPki pki;
    setUpAll(() async {
      dir = Directory.systemTemp.createTempSync('phone_login_test_');
      pki = TestPki(dir);
      root = await pki.authority('root');
      foreign = await pki.authority('foreign');
    });
    tearDownAll(() => dir.deleteSync(recursive: true));

    /// A provider that sends [certificate], on [port] (0: any).
    Future<HttpServer> provider(TestCertificate certificate, List<String> seen, {int port = 0}) async {
      final context = SecurityContext(withTrustedRoots: false)
        ..useCertificateChain(certificate.certPath)
        ..usePrivateKey(certificate.keyPath);
      final server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, port, context);
      server.listen((q) {
        seen.add('${q.method} ${q.uri.path}');
        final issuer = 'https://localhost:${server.port}';
        q.response
          ..write(jsonEncode(q.method == 'GET'
              ? _document(issuer)
              : {'access_token': 'access-1', 'id_token': _idToken(_claims({'iss': issuer}))}))
          ..close();
      });
      return server;
    }

    PinPolicy trusting() => PinPolicy(authorityHosts: ['localhost'], authoritiesPem: root.pem);

    test('a refused certificate ends the sign-in with its own words, before the browser opens and before a request is sent', () async {
      final now = DateTime.now();
      for (final (decision, certificate) in [
        (PinDecision.untrusted, await pki.server('a', issuer: foreign)),
        (Platform.isMacOS ? PinDecision.untrusted : PinDecision.wrongHost, await pki.server('b', issuer: root, names: 'DNS:other.example')),
        (PinDecision.expired, await pki.server('c', issuer: root, from: now.subtract(const Duration(days: 9)), to: now.subtract(const Duration(days: 2)))),
        (PinDecision.notYetValid, await pki.server('d', issuer: root, from: now.add(const Duration(days: 2)))),
      ]) {
        final seen = <String>[];
        final server = await provider(certificate, seen);
        final browser = _Browser();
        final client = AppAuthClient(appAuth: browser, http: () => PinnedHttp.create(trusting()));
        await expectLater(client.signIn(_request('https://localhost:${server.port}')),
            failsWith(PinningTexts.en.refusal(decision, 'localhost')), reason: decision.name);
        expect(browser.requests, isEmpty);
        expect(seen, isEmpty);
        await server.close(force: true);
      }
    });

    test('a certificate that is refused only when the code is redeemed: the same words, and the code is not sent', () async {
      final seen = <String>[], stolen = <String>[];
      final good = await provider(await pki.server('good', issuer: root), seen);
      final port = good.port;
      late HttpServer bad;
      final browser = _Browser(during: () async {
        await good.close(force: true);
        bad = await provider(await pki.server('bad', issuer: foreign), stolen, port: port);
      });
      final client = AppAuthClient(appAuth: browser, http: () => PinnedHttp.create(trusting()));
      await expectLater(client.signIn(_request('https://localhost:$port')),
          failsWith(PinningTexts.en.refusal(PinDecision.untrusted, 'localhost')));
      expect(seen, ['GET /.well-known/openid-configuration']);
      expect(stolen, isEmpty);
      await bad.close(force: true);
    });

    test('a trusted certificate signs in, and explicit pins hold for the sign-in too', () async {
      final seen = <String>[];
      final server = await provider(await pki.server('ok', issuer: root), seen);
      final request = _request('https://localhost:${server.port}');
      expect(await AppAuthClient(appAuth: _Browser(), http: () => PinnedHttp.create(trusting())).signIn(request), 'access-1');
      seen.clear();
      final pinned = PinPolicy(pins: {'localhost': ['sha256/${'A' * 43}=']}, authoritiesPem: root.pem);
      final browser = _Browser();
      await expectLater(AppAuthClient(appAuth: browser, http: () => PinnedHttp.create(pinned)).signIn(request),
          failsWith(PinningTexts.en.refusal(PinDecision.pinMismatch, 'localhost')));
      expect(browser.requests, isEmpty);
      expect(seen, isEmpty);
      await server.close(force: true);
    });
  }, skip: opensslAvailable() ? null : 'openssl is not on the PATH');
}
