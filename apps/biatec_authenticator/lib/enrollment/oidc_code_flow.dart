import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../codes/server_clock.dart';
import '../security/pinning/pinned_http.dart' show PinningException;
import 'auth_client.dart';
import 'onboarding_texts.dart';

/// The messages of a failed sign-in are made in English: the enrollment screen shows them in its language (`OnboardingTexts.message`).
const _en = OnboardingTexts.en;

class ProviderEndpoints {
  const ProviderEndpoints(this.authorization, this.token, this.issuer);
  final Uri authorization;
  final Uri token;

  /// Null for the mock (no discovery): its answers are not checked against an issuer.
  final String? issuer;
}

/// What [e], thrown during a sign-in, is for the caller: [LoginCancelled] or a [LoginFailed] that says why.
Exception loginError(Object e) => switch (e) {
      LoginCancelled() => e,
      LoginFailed() => e,
      // The server's certificate was refused: the text says which of the cases it was.
      PinningException() => LoginFailed(e.message),
      SocketException() => LoginFailed(_en.text('loginUnreachable', {'detail': e.message})),
      http.ClientException() => LoginFailed(_en.text('loginUnreachable', {'detail': e.message})),
      TimeoutException() => LoginFailed(_en.text('loginTimeout')),
      TlsException() => LoginFailed(_en.text('loginTls')),
      // Nothing else leaves a sign-in: the caller knows these two outcomes only, and an error it does not know would end without a word on the screen. The
      // type is said, never the text (it could carry part of an answer).
      _ => LoginFailed(_en.text('loginIncomplete', {'detail': e.runtimeType})),
    };

/// The two calls of a sign-in (authorization code with PKCE) that the app makes itself, on every platform, through the client it is given (`PinnedHttp`): so the same
/// certificate rule, explicit pins included, and the same words for a refusal hold for them as for every other call. Only the login page is the browser's.
abstract final class OidcCodeFlow {
  /// How old the authentication behind an ID token may be when the token says (`auth_time`): the time a login in the browser can take.
  static const maxLoginAgeSeconds = 600;

  /// The longest discovery or token answer that is read.
  static const maxBodyBytes = 256 * 1024;

  /// This device's clock corrected by what the provider's answers said.
  static DateTime serverNow() => DateTime.now().add(ServerClock.instance.offset ?? Duration.zero);

  /// Where the provider of [r] signs in and redeems codes, from its discovery document. The document must name the issuer it was asked from and keep both endpoints on
  /// that origin.
  static Future<ProviderEndpoints> endpoints(http.Client client, AuthRequest r) async {
    final discovery = r.discoveryUrl;
    if (discovery == null) {
      // The mock is addressed by its endpoints (see AuthRequest.forConfig); plain http is for it only.
      final a = r.authorizationEndpoint, t = r.tokenEndpoint;
      if (a == null || t == null) throw LoginFailed(_en.text('loginNoEndpoints'));
      final authorization = Uri.parse(a), token = Uri.parse(t);
      if (!r.allowInsecure && (authorization.scheme != 'https' || token.scheme != 'https')) {
        throw LoginFailed(_en.text('loginEndpointsHttps'));
      }
      return ProviderEndpoints(authorization, token, null);
    }
    const suffix = '/.well-known/openid-configuration';
    final uri = Uri.parse(discovery);
    if (uri.scheme != 'https' || !discovery.endsWith(suffix)) {
      throw LoginFailed(_en.text('loginDiscoveryHttps'));
    }
    final issuer = discovery.substring(0, discovery.length - suffix.length);
    final json = await _json(client, http.Request('GET', uri), _en.text('loginWhatDiscovery'));
    // OpenID Connect Discovery 4.3: the issuer in the document is exactly the one it was asked from. A document that names another issuer is not this provider's.
    if (!_sameIssuer(json['issuer'], issuer)) {
      throw LoginFailed(_en.text('loginOtherIssuer'));
    }
    final authorization = _endpoint(json['authorization_endpoint'], uri, 'authorization_endpoint');
    final token = _endpoint(json['token_endpoint'], uri, 'token_endpoint');
    final methods = json['code_challenge_methods_supported'];
    if (methods is List && !methods.contains('S256')) {
      throw LoginFailed(_en.text('loginNoPkce'));
    }
    return ProviderEndpoints(authorization, token, issuer);
  }

  /// An endpoint of the discovery document: https, on the origin the document came from (the host the app is pinned to), no credentials and no fragment.
  static Uri _endpoint(Object? value, Uri discovery, String name) {
    final uri = value is String ? Uri.tryParse(value) : null;
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.toLowerCase() != discovery.host.toLowerCase() ||
        uri.port != discovery.port ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw LoginFailed(_en.text('loginBadEndpoint', {'name': name, 'host': discovery.host}));
    }
    return uri;
  }

  /// Whether [value] names the issuer [expected]: the same scheme, host (letter case does not matter in a host), port and path, a trailing slash aside.
  static bool _sameIssuer(Object? value, String expected) {
    if (value is! String) return false;
    final a = Uri.tryParse(value), b = Uri.tryParse(expected);
    String path(Uri u) => u.path.replaceAll(RegExp(r'/+$'), '');
    return a != null &&
        b != null &&
        a.scheme == b.scheme &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        a.port == b.port &&
        path(a) == path(b) &&
        !a.hasQuery &&
        !a.hasFragment &&
        a.userInfo.isEmpty;
  }

  /// Redeems [code] with the PKCE [verifier] and returns the access token, after checking that the ID token belongs to this sign-in ([nonce]).
  ///
  /// [requireTimes]: the ID token must name its issuer and its times (`exp`, `iat`), and they must fit [now]. That is what AppAuth asked for on phones; there the server
  /// judges `auth_time`, and a login it finds too old starts again. Without it (desktop) a missing issuer is let through and `auth_time` is checked here.
  static Future<String> redeem(http.Client client, ProviderEndpoints e, AuthRequest r,
      {required String code, required String verifier, required String nonce, required DateTime now, required bool requireTimes}) async {
    final request = http.Request('POST', e.token)
      ..bodyFields = {
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': r.redirectUri,
        'client_id': r.clientId,
        'code_verifier': verifier,
      };
    final json = await _json(client, request, _en.text('loginWhatToken'));
    final token = json['access_token'];
    if (token is! String || token.isEmpty) {
      throw LoginFailed(_en.text('loginNoAccessToken'));
    }
    final type = json['token_type'];
    if (type is String && type.toLowerCase() != 'bearer') {
      throw LoginFailed(_en.text('loginBadTokenType'));
    }
    final idToken = json['id_token'];
    if (idToken is String && idToken.isNotEmpty) {
      _checkIdToken(idToken, issuer: e.issuer, clientId: r.clientId, nonce: nonce, now: now, requireTimes: requireTimes);
    } else if (e.issuer != null) {
      // A real provider answers an `openid` login with an ID token; without one the answer cannot be tied to this sign-in's nonce.
      throw LoginFailed(_en.text('loginNoIdToken'));
    }
    return token;
  }

  /// The ID token came straight from the token endpoint over the pinned connection, so its signature adds nothing (OpenID Connect Core 3.1.3.7, rule 6); what ties it to
  /// THIS sign-in is checked: the nonce, the issuer and the audience.
  static void _checkIdToken(String jwt,
      {required String? issuer, required String clientId, required String nonce, required DateTime now, required bool requireTimes}) {
    final Map<String, Object?> claims;
    try {
      final parts = jwt.split('.');
      if (parts.length != 3) throw const FormatException();
      claims = (jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1])))) as Map).cast<String, Object?>();
    } on Object {
      throw LoginFailed(_en.text('loginIdUnreadable'));
    }
    final n = claims['nonce'];
    if (n is! String || !same(n, nonce)) {
      throw LoginFailed(_en.text('loginIdNotMine'));
    }
    // An issuer that is named must be the one asked. One that is not named is let through: today's Biatec OIDC issues ID tokens without `iss` when its issuer is
    // not set in its configuration (required changes, section 26; not with [requireTimes]), and the token came from the pinned token endpoint of that issuer, bound to this sign-in by the nonce.
    if (issuer != null && claims['iss'] != null && !_sameIssuer(claims['iss'], issuer)) {
      throw LoginFailed(_en.text('loginIdOtherIssuer'));
    }
    final seconds = now.millisecondsSinceEpoch / 1000;
    if (requireTimes) {
      final exp = claims['exp'], iat = claims['iat'];
      if (claims['iss'] == null || exp is! num || iat is! num) {
        throw LoginFailed(_en.text('loginIdUnreadable'));
      }
      if (exp <= seconds || (seconds - iat).abs() > maxLoginAgeSeconds) {
        throw LoginFailed(_en.text('loginIdTime'));
      }
    }
    // A server that says when the user authenticated must say "just now": the login asks for one (`max_age=0`). One that does not say cannot be checked here.
    final authTime = claims['auth_time'];
    if (!requireTimes && authTime is num && seconds - authTime > maxLoginAgeSeconds) {
      throw LoginFailed(_en.text('loginEarlierSignIn'));
    }
    final aud = claims['aud'];
    final forMe = aud is String ? aud == clientId : aud is List && aud.contains(clientId);
    if (!forMe) throw LoginFailed(_en.text('loginIdOtherApp'));
  }

  /// Sends [request] without following a redirect (the code and the verifier go to the token endpoint and nowhere else) and reads a JSON object of a bounded size.
  static Future<Map<String, Object?>> _json(http.Client client, http.Request request, String what) async {
    request
      ..followRedirects = false
      ..headers['Accept'] = 'application/json';
    final response = await client.send(request).timeout(const Duration(seconds: 20),
        onTimeout: () => throw LoginFailed(_en.text('loginNoAnswerWhat', {'what': what})));
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(const Duration(seconds: 20))) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) throw LoginFailed(_en.text('loginTooLarge', {'what': what}));
    }
    Object? body;
    try {
      body = jsonDecode(utf8.decode(bytes));
    } on Object {
      body = null;
    }
    // A fault of the server says nothing about this sign-in, so it is not called a refusal.
    if (response.statusCode >= 500) throw LoginFailed(_en.text('loginServerFault', {'code': response.statusCode}));
    if (response.statusCode != 200) {
      final error = body is Map ? body['error'] : null;
      throw LoginFailed(_en.text('loginRefusedWhat',
          {'what': what, 'status': response.statusCode, 'code': errorCode(error is String ? error : null)}));
    }
    if (body is! Map) throw LoginFailed(_en.text('loginNotJson', {'what': what}));
    return body.cast<String, Object?>();
  }

  /// The provider ended the login in the browser with this OAuth [error] (RFC 6749, 4.1.2.1). Its free text is not shown.
  static LoginFailed browserError(String? error) => switch (error) {
        'server_error' || 'temporarily_unavailable' => LoginFailed(_en.text('loginServerFault', {'code': error})),
        _ => LoginFailed(_en.text('loginProviderRefused', {'code': errorCode(error)})),
      };

  /// An OAuth error code as it may be shown, or "no code".
  static String errorCode(String? error) =>
      error != null && RegExp(r'^[a-z_]{1,40}$').hasMatch(error) ? error : 'no code';

  /// Compares in constant time.
  static bool same(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
