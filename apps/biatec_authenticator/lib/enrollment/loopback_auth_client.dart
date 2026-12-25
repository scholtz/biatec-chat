import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../config.dart';
import 'auth_client.dart';
import 'oidc_code_flow.dart';
import 'onboarding_texts.dart';

/// The messages of a failed sign-in are made in English: the enrollment screen shows them in its language (`OnboardingTexts.message`).
const _en = OnboardingTexts.en;

/// Opens [url] in the user's default browser. False: it could not be started.
typedef BrowserOpener = Future<bool> Function(Uri url);

/// The sign-in of a desktop build (T-248): OAuth 2.0 for native apps (RFC 8252) with a loopback redirect.
///
/// 1. The endpoints come from the provider's discovery document, which must name the issuer the app was built for and keep both endpoints on that origin.
/// 2. A listener is opened on the loopback interface only, on the port of the registered redirect; nothing outside this machine can reach it.
/// 3. The system browser is opened on the authorization endpoint with a PKCE challenge (S256), a `state` and a `nonce`, all fresh random values.
/// 4. The listener takes the one answer that carries this `state` on the redirect's path. Anything else is answered with an error and ignored, however often
///    it comes, so another page or program on this machine can neither inject a code nor end the sign-in.
/// 5. The code is redeemed at the token endpoint with the PKCE verifier (a code read by anything else is useless without it), redirects are not followed, and the
///    ID token must carry this `nonce`, the issuer and this client.
///
/// No client secret exists (a public client), no refresh token is asked for, and the access token is returned to the caller and kept nowhere.
class LoopbackAuthClient extends AuthClient {
  LoopbackAuthClient({
    required http.Client Function() http,
    BrowserOpener? openBrowser,
    this.timeout = const Duration(minutes: 5),
    Random? random,
    DateTime Function()? now,
  })  : _http = http,
        _openBrowser = openBrowser ?? openSystemBrowser,
        _random = random ?? Random.secure(),
        _now = now ?? OidcCodeFlow.serverNow;

  final http.Client Function() _http;
  final BrowserOpener _openBrowser;
  final Random _random;

  /// The time `auth_time` is compared with: this computer's clock corrected by what the provider's answers said (the pinned client reports their `Date`), so a
  /// clock that is wrong does not turn a login of just now into an old one.
  final DateTime Function() _now;

  /// How long the browser has to come back. Past it the listener is closed and the sign-in fails.
  final Duration timeout;

  Completer<void>? _cancel;

  @override
  bool get canCancel => true;

  @override
  void cancel() {
    final c = _cancel;
    if (c != null && !c.isCompleted) c.complete();
  }

  @override
  Future<String> signIn(AuthRequest r) async {
    if (_cancel != null) throw LoginFailed(_en.text('loginAlreadyOpen'));
    final cancel = _cancel = Completer<void>();
    http.Client? client;
    try {
      client = _http();
      final redirect = Uri.parse(r.redirectUri);
      if (!AppConfig.isLoopbackRedirect(r.redirectUri)) {
        throw LoginFailed(_en.text('loginNoLoopback'));
      }
      final endpoints = await _orCancelled(OidcCodeFlow.endpoints(client, r), cancel.future);
      final verifier = _token(32);
      final state = _token(32);
      final nonce = _token(32);
      final servers = await _listen(redirect);
      final String code;
      try {
        final url = endpoints.authorization.replace(queryParameters: {
          ...endpoints.authorization.queryParameters,
          'response_type': 'code',
          'client_id': r.clientId,
          'redirect_uri': r.redirectUri,
          'scope': r.scope,
          'state': state,
          'nonce': nonce,
          'code_challenge': _challenge(verifier),
          'code_challenge_method': 'S256',
          'prompt': r.prompt,
          'max_age': '${r.maxAge}',
        });
        if (cancel.isCompleted) throw const LoginCancelled();
        if (!await _openBrowser(url)) {
          throw LoginFailed(_en.text('loginNoBrowser'));
        }
        code = await _answer(servers, redirect, state, cancel.future);
      } finally {
        for (final s in servers) {
          await s.close(force: true);
        }
      }
      // A sign-in that was stopped gives no token, also when the answer had already arrived: closing the client (below) ends the call that is still open.
      return await _orCancelled(OidcCodeFlow.redeem(client, endpoints, r, code: code, verifier: verifier, nonce: nonce, now: _now(), requireTimes: false), cancel.future);
    } on Object catch (e) {
      throw loginError(e);
    } finally {
      client?.close();
      _cancel = null;
    }
  }

  /// [work], unless the sign-in is stopped first: then [LoginCancelled], and what [work] ends with is ignored.
  static Future<T> _orCancelled<T>(Future<T> work, Future<void> cancelled) {
    final done = Completer<T>();
    work.then((v) {
      if (!done.isCompleted) done.complete(v);
    }, onError: (Object e, StackTrace s) {
      if (!done.isCompleted) done.completeError(e, s);
    });
    cancelled.then((_) {
      if (!done.isCompleted) done.completeError(const LoginCancelled());
    });
    return done.future;
  }

  // ---- the listener ----

  /// Loopback addresses only. `localhost` is both `127.0.0.1` and `::1` to a browser, so both are bound when the machine has them; one of them is enough.
  static Future<List<HttpServer>> _listen(Uri redirect) async {
    final host = redirect.host.toLowerCase();
    final addresses = [
      if (host != '::1') InternetAddress.loopbackIPv4,
      if (host != '127.0.0.1') InternetAddress.loopbackIPv6,
    ];
    final servers = <HttpServer>[];
    SocketException? missing;
    for (final a in addresses) {
      try {
        servers.add(await HttpServer.bind(a, redirect.port, shared: false));
      } on SocketException catch (e) {
        // A browser may use either address for `localhost`, so a port that something else holds on one of them could take the answer: the sign-in does not start.
        // The one failure that is let through is an address family this machine does not have; one listener is then enough (checked below).
        if (_noSuchAddress(e)) {
          missing = e;
          continue;
        }
        for (final s in servers) {
          await s.close(force: true);
        }
        // "In use" is said only when that is what the system said (Windows 10048, Linux 98, macOS 48); a reserved port or a missing address is named as it is.
        throw LoginFailed(const {10048, 98, 48}.contains(e.osError?.errorCode)
            ? _en.text('loginPortInUse', {'port': redirect.port})
            : _en.text('loginPortFailed', {'port': redirect.port, 'detail': e.osError?.message ?? e.message}));
      }
    }
    if (servers.isEmpty) {
      throw LoginFailed(_en.text('loginPortFailed',
          {'port': redirect.port, 'detail': missing?.osError?.message ?? 'no loopback address'}));
    }
    return servers;
  }

  /// The address family or the address does not exist on this machine (Windows: WSAEAFNOSUPPORT 10047, WSAEADDRNOTAVAIL 10049; Linux: 97, 99; macOS: 47, 49).
  static bool _noSuchAddress(SocketException e) =>
      const {10047, 10049, 97, 99, 47, 49}.contains(e.osError?.errorCode);

  Future<String> _answer(List<HttpServer> servers, Uri redirect, String state, Future<void> cancelled) {
    final done = Completer<String>();
    var taken = false;
    void fail(Object e) {
      if (!done.isCompleted) done.completeError(e);
    }

    Future<void> handle(HttpRequest q) async {
      try {
        final Map<String, String> p;
        try {
          p = q.uri.queryParameters;
        } on Object {
          // A query that cannot be decoded is not the answer; it is refused like any other stray request.
          await _page(q, HttpStatus.badRequest, _strayPage);
          return;
        }
        final path = q.uri.path.isEmpty ? '/' : q.uri.path;
        final expected = redirect.path.isEmpty ? '/' : redirect.path;
        final mine = q.method == 'GET' &&
            q.connectionInfo?.remoteAddress.isLoopback == true &&
            path == expected &&
            OidcCodeFlow.same(p['state'] ?? '', state);
        if (!mine || taken || done.isCompleted) {
          // Not the answer to this sign-in (a favicon, another page or program probing the port): said so, and the wait goes on however many there are. The wait
          // ends with the answer, the time limit or the user.
          await _page(q, HttpStatus.badRequest, _strayPage);
          return;
        }
        final code = p['code'];
        final error = p['error'];
        // The answer is taken here, once. The page is written before the wait ends (ending it closes the listener, which would cut the page off), and a page
        // that cannot be written (the tab was closed) does not lose the answer.
        taken = true;
        final failed = error != null || code == null || code.isEmpty;
        try {
          await _page(q, HttpStatus.ok, failed ? _failedPage : _donePage).timeout(const Duration(seconds: 5));
        } on Object {
          // The browser went away; the answer stands.
        }
        if (failed) {
          fail(error == 'access_denied'
              ? const LoginCancelled()
              // The error code is the provider's (RFC 6749, 4.1.2.1), shown as a plain code; its free text is not shown.
              : LoginFailed(_en.text('loginProviderRefused', {'code': OidcCodeFlow.errorCode(error)})));
        } else if (!done.isCompleted) {
          done.complete(code);
        }
      } on Object {
        // A broken connection is not the answer.
      }
    }

    final subscriptions = [for (final s in servers) s.listen(handle, onError: (Object _) {})];
    // Once the answer is taken (its page is being written, for 5 seconds at most) neither the time limit nor a stop throws it away; a stop still ends the
    // sign-in at the next step (see [signIn]).
    final timer = Timer(timeout, () {
      if (!taken) fail(LoginFailed(_en.text('loginNotInTime')));
    });
    cancelled.then((_) {
      if (!taken) fail(const LoginCancelled());
    });
    return done.future.whenComplete(() {
      timer.cancel();
      for (final s in subscriptions) {
        s.cancel();
      }
    });
  }

  /// A fixed page: nothing of the request is put into it, and it may load and run nothing.
  static Future<void> _page(HttpRequest q, int status, String text) async {
    final res = q.response
      ..statusCode = status
      ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
      ..headers.set('Cache-Control', 'no-store')
      ..headers.set('Content-Security-Policy', "default-src 'none'; frame-ancestors 'none'")
      ..headers.set('X-Content-Type-Options', 'nosniff')
      ..headers.set('Referrer-Policy', 'no-referrer')
      ..headers.set('Connection', 'close');
    res.write('<!doctype html><html><head><meta charset="utf-8"><title>Biatec Authenticator</title></head>'
        '<body><p>$text</p></body></html>');
    await res.close();
  }

  // Not "you are signed in": the app still has to redeem the code and check the answer, and says the outcome itself.
  // In the language of this computer (fixed texts: nothing in them comes from a request).
  static String get _donePage => OnboardingTexts.of().text('pageDone');
  static String get _failedPage => OnboardingTexts.of().text('pageFailed');
  static String get _strayPage => OnboardingTexts.of().text('pageStray');

  // ---- random values ----

  /// [bytes] random bytes, base64url without padding: 32 bytes give the 43 characters RFC 7636 asks of a verifier.
  String _token(int bytes) =>
      base64Url.encode(List<int>.generate(bytes, (_) => _random.nextInt(256))).replaceAll('=', '');

  static String _challenge(String verifier) =>
      base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
}

/// Opens [url] in the default browser of a desktop system. The program is named by its full path and the address is one argument, never a shell command line.
Future<bool> openSystemBrowser(Uri url) async {
  if (url.scheme != 'https' && url.scheme != 'http') return false;
  final String program;
  final List<String> arguments;
  if (Platform.isWindows) {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    program = '$root\\System32\\rundll32.exe';
    arguments = ['url.dll,FileProtocolHandler', '$url'];
  } else if (Platform.isMacOS) {
    program = '/usr/bin/open';
    arguments = ['$url'];
  } else if (Platform.isLinux) {
    program = '/usr/bin/xdg-open';
    arguments = ['$url'];
  } else {
    return false;
  }
  try {
    // Started and left alone: some launchers return only when the browser closes, and the sign-in must be listening by then.
    await Process.start(program, arguments, runInShell: false, mode: ProcessStartMode.detached);
    return true;
  } on ProcessException {
    return false;
  }
}
