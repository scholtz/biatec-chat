// The rules of the sign-in's own server calls (OidcCodeFlow), one by one: each case breaks one rule and keeps all others, so it fails when only that rule is gone.
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/enrollment/auth_client.dart';
import 'package:biatec_authenticator/enrollment/oidc_code_flow.dart';
import 'package:biatec_authenticator/security/pinning/pin_policy.dart';
import 'package:biatec_authenticator/security/pinning/pinned_http.dart';
import 'package:biatec_authenticator/security/pinning/pinning_texts.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _origin = 'https://oidc.example';

/// A client that knows whether it was closed.
class _Client extends http.BaseClient {
  _Client(Future<http.Response> Function(http.Request) answer) : _inner = MockClient(answer);
  final MockClient _inner;
  int closed = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _inner.send(request);
  @override
  void close() => closed++;
}

class _Browser extends FlutterAppAuth {
  const _Browser(this.answer);
  final AuthorizationResponse Function() answer;

  @override
  Future<AuthorizationResponse> authorize(AuthorizationRequest request) async => answer();
}

AuthRequest _request([String issuer = _origin]) =>
    AuthRequest(clientId: 'app', redirectUri: 'app:/cb', discoveryUrl: '$issuer/.well-known/openid-configuration');

Map<String, Object?> _document([Map<String, Object?> change = const {}]) => {
      'issuer': _origin,
      'authorization_endpoint': '$_origin/authorize',
      'token_endpoint': '$_origin/token',
      ...change,
    };

http.Response _json(Object? body, [int status = 200]) => http.Response(jsonEncode(body), status);

Future<ProviderEndpoints> _endpoints(Map<String, Object?> document, {String issuer = _origin}) =>
    OidcCodeFlow.endpoints(_Client((_) async => _json(document)), _request(issuer));

Matcher _fails(String text) => throwsA(isA<LoginFailed>().having((e) => e.message, 'message', contains(text)));

void main() {
  group('an endpoint of the discovery document', () {
    for (final (rule, value) in [
      ('is a text', 7),
      ('is https', 'http://oidc.example:443/x'),
      ('is on the host of the document', 'https://evil.example/x'),
      ('is on the port of the document', 'https://oidc.example:444/x'),
      ('has no user info', 'https://user@oidc.example/x'),
      ('has no fragment', 'https://oidc.example/x#f'),
    ]) {
      test(rule, () async {
        for (final name in ['authorization_endpoint', 'token_endpoint']) {
          await expectLater(_endpoints(_document({name: value})), _fails(name), reason: name);
        }
      });
    }

    test('may write the host in capitals and the default port, and have a query', () async {
      final e = await _endpoints(_document({'token_endpoint': 'https://OIDC.example:443/token?a=1'}));
      expect('${e.token}', '$_origin/token?a=1');
    });
  });

  group('the issuer of the discovery document', () {
    for (final (rule, value) in [
      ('is a text', null),
      ('has the same scheme', 'http://oidc.example:443/realm'),
      ('has the same host', 'https://evil.example/realm'),
      ('has the same port', 'https://oidc.example:444/realm'),
      ('has the same path', 'https://oidc.example/other'),
      ('has a path when the address has one', 'https://oidc.example'),
      ('has no query', 'https://oidc.example/realm?a=1'),
      ('has no fragment', 'https://oidc.example/realm#f'),
      ('has no user info', 'https://user@oidc.example/realm'),
    ]) {
      test(rule, () => expectLater(_endpoints(_document({'issuer': value}), issuer: '$_origin/realm'), _fails('another issuer')));
    }

    test('may differ in a trailing slash, the case of the host and the default port', () async {
      for (final value in ['$_origin/realm', '$_origin/realm/', 'https://OIDC.example:443/realm']) {
        expect((await _endpoints(_document({'issuer': value}), issuer: '$_origin/realm')).issuer, '$_origin/realm', reason: value);
      }
    });
  });

  test('an answer is read up to its size limit and no further', () async {
    Future<ProviderEndpoints> sized(int bytes) {
      final empty = jsonEncode(_document({'pad': ''})).length;
      return _endpoints(_document({'pad': 'x' * (bytes - empty)}));
    }

    expect((await sized(OidcCodeFlow.maxBodyBytes)).issuer, _origin);
    await expectLater(sized(OidcCodeFlow.maxBodyBytes + 1), _fails('too large'));
  });

  group('what went wrong has its own words', () {
    AppAuthClient client(Future<http.Response> Function(http.Request) answer, {AuthorizationResponse Function()? browser}) => AppAuthClient(
        http: () => _Client(answer),
        appAuth: _Browser(browser ?? () => const AuthorizationResponse(authorizationCode: 'c', codeVerifier: 'v', nonce: 'n')));

    test('a server fault says so, at both calls, whatever the body', () async {
      for (final status in [500, 502, 503]) {
        for (final body in [_json({'error': 'server_error'}, status), http.Response('<html>', status)]) {
          final text = _fails('The sign-in server has a problem ($status). Try again later.');
          await expectLater(client((_) async => body).signIn(_request()), text);
          await expectLater(client((q) async => q.method == 'GET' ? _json(_document()) : body).signIn(_request()), text);
        }
      }
    });

    test('a refusal, a refused certificate and being offline are not server faults', () async {
      await expectLater(client((q) async => q.method == 'GET' ? _json(_document()) : _json({'error': 'invalid_grant'}, 400)).signIn(_request()),
          _fails('The provider refused the token answer (400, invalid_grant).'));
      await expectLater(client((_) async => throw const PinningException(PinDecision.untrusted, 'oidc.example')).signIn(_request()),
          _fails(PinningTexts.en.refusal(PinDecision.untrusted, 'oidc.example')));
      await expectLater(client((_) async => throw const SocketException('no route')).signIn(_request()), _fails('could not be reached'));
    });

    test('a login that ends in the browser with an error: the code decides, and the platform\'s text is not shown', () async {
      Never fail(String code, String? error) => throw FlutterAppAuthPlatformException(
          code: code, message: 'platform text', platformErrorDetails: FlutterAppAuthPlatformErrorDetails(error: error));
      for (final (code, error, text) in [
        ('authorize_failed', 'server_error', 'The sign-in server has a problem (server_error). Try again later.'),
        ('authorize_failed', 'temporarily_unavailable', 'The sign-in server has a problem (temporarily_unavailable). Try again later.'),
        ('authorize_failed', 'access_denied', 'The provider refused the sign-in (access_denied).'),
        ('authorize_failed', 'Some text of the platform', 'The sign-in could not be completed (authorize_failed).'),
        ('authorize_failed', null, 'The sign-in could not be completed (authorize_failed).'),
        ('no_browser_available', null, 'The browser could not be opened.'),
      ]) {
        await expectLater(client((_) async => _json(_document()), browser: () => fail(code, error)).signIn(_request()),
            throwsA(isA<LoginFailed>().having((e) => e.message, 'message', text)));
      }
    });
  });

  group('the HTTP client is closed after a sign-in', () {
    // On a phone. The desktop's client is checked after every test of loopback_auth_client_test.dart.
    final seconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o)));
    final idToken = '${part({})}.${part({'iss': _origin, 'aud': 'app', 'nonce': 'n', 'iat': seconds, 'exp': seconds + 600})}.c2ln';
    Future<http.Response> honest(http.Request q) async =>
        _json(q.method == 'GET' ? _document() : {'access_token': 't', 'id_token': idToken});
    AuthorizationResponse code() => const AuthorizationResponse(authorizationCode: 'c', codeVerifier: 'v', nonce: 'n');

    test('that worked', () async {
      final phone = _Client(honest);
      expect(await AppAuthClient(http: () => phone, appAuth: _Browser(code)).signIn(_request()), 't');
      expect(phone.closed, 1);
    });

    test('that failed', () async {
      final phone = _Client((_) async => _json({}, 500));
      await expectLater(AppAuthClient(http: () => phone, appAuth: _Browser(code)).signIn(_request()), throwsA(isA<LoginFailed>()));
      expect(phone.closed, 1);
    });

    test('that was cancelled in the browser', () async {
      final phone = _Client(honest);
      await expectLater(
          AppAuthClient(
              http: () => phone,
              appAuth: _Browser(() => throw FlutterAppAuthUserCancelledException(
                  code: 'authorize_failed', platformErrorDetails: FlutterAppAuthPlatformErrorDetails()))).signIn(_request()),
          throwsA(isA<LoginCancelled>()));
      expect(phone.closed, 1);
    });
  });
}
