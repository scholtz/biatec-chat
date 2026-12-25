import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../codes/server_clock.dart';
import '../../update/update_guard.dart';
import '../../config.dart';
import 'pin_policy.dart';
import 'pinning_texts.dart';

/// The server's certificate did not pass the pin policy. This is not "offline": retrying will not help, and there is nothing the user can tap to continue.
class PinningException implements Exception {
  const PinningException(this.decision, this.host);
  final PinDecision decision;
  final String host;

  /// For the user, in English. Names no pin.
  String get message => PinningTexts.en.refusal(decision, host);

  /// The same in the language of the app.
  String get localMessage => PinningTexts.of().refusal(decision, host);

  @override
  String toString() => 'PinningException(${decision.name}, $host)';
}

/// The one place the app makes HTTPS connections to Biatec OIDC. Every connection is checked against the [PinPolicy], and the system's trusted
/// certificate authorities are not consulted: a certificate from an authority that a user or a device administrator installed is refused. A host of
/// Biatec OIDC needs a full chain to one of the bundled authorities; a host with pins needs a pinned key ([HostRule]).
abstract final class PinnedHttp {
  static PinPolicy _policy = PinPolicy.none();

  /// Set once at startup, before the first request.
  static void configure(PinPolicy policy) {
    _policy = policy;
    // A client made under the old policy is not kept.
    _webSocketClient?.close();
    _webSocketClient = null;
  }

  static _PinnedClient? _webSocketClient;

  static PinPolicy get policy => _policy;

  /// A client for [baseUrl] that reads the configured policy when it first sends, so building one costs nothing (and tests that never send never touch the network).
  ///
  /// [baseUrl] is only the address the caller will use; the policy decides per host at send time, so a client built for one host cannot be pointed at another.
  static http.Client clientFor(String baseUrl) =>
      // Every answer's Date header tells the Codes tab whether the phone's clock is right.
      MinimumBuildMonitor.instance
          .wrap(ServerClock.instance.wrap(_LazyClient(() => create(_policy))));

  /// A client that enforces [policy]. Plain `http` is only for a local developer machine in a debug build ([allowLocalHttp]).
  static http.Client create(PinPolicy policy, {bool? allowLocalHttp}) =>
      _PinnedClient(policy, allowLocalHttp ?? kDebugMode);

  /// The `HttpClient` for the WebSocket of the device channel at [host], with the same rules as [create]: a socket is never opened on trust the HTTPS calls
  /// would refuse. It serves only hosts that have the rule of [host], also when an answer redirects (dart:io follows one for a WebSocket).
  ///
  /// The clients are made once and reused by every connection (a client per attempt would leave a security context and sockets behind), until [configure] runs again.
  static HttpClient webSocketClient(String host) =>
      (_webSocketClient ??= _PinnedClient(_policy, kDebugMode))
          .httpClientFor(host);
}

class _LazyClient extends http.BaseClient {
  _LazyClient(this._make);

  final http.Client Function() _make;
  http.Client? _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      (_inner ??= _make()).send(request);

  @override
  void close() {
    _inner?.close();
    _inner = null;
  }
}

class _PinnedClient extends http.BaseClient {
  _PinnedClient(this._policy, this._allowLocalHttp);

  final PinPolicy _policy;
  final bool _allowLocalHttp;

  // One client per rule, because the security context belongs to the client: with the authorities in the context of a pinned host, any certificate of theirs
  // would pass without the pin being looked at.
  final Map<HostRule, HttpClient> _clients = {};
  http.Client? _plain;

  /// The client that enforces the rule of [host]. For a host without a rule it is one that opens no connection to it.
  HttpClient httpClientFor(String host) {
    final rule = _policy.ruleFor(host) == HostRule.authorities
        ? HostRule.authorities
        : HostRule.pins;
    return _clients[rule] ??= _client(rule);
  }

  HttpClient _client(HostRule rule) {
    final context = SecurityContext(withTrustedRoots: false)
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_2;
    if (rule == HostRule.authorities) {
      context.setTrustedCertificatesBytes(utf8.encode(_policy.authoritiesPem));
    }
    bool onBad(X509Certificate cert, String host, int port) =>
        rule == HostRule.pins ? _check(cert, host) : _note(cert, host);
    return HttpClient(context: context)
      ..badCertificateCallback = onBad
      ..connectionTimeout = const Duration(seconds: 15)
      // Every connection starts here, so a host without this client's rule is not even connected to: a chain to a trusted authority is accepted without
      // asking the callback, and that says nothing about which host it is.
      ..connectionFactory = (uri, proxyHost, proxyPort) async {
        final local = uri.scheme == 'http' &&
            _allowLocalHttp &&
            AppConfig.localHosts.contains(uri.host);
        if (!local &&
            (uri.scheme != 'https' || _policy.ruleFor(uri.host) != rule)) {
          throw PinningException(PinDecision.noPinsForHost, uri.host);
        }
        // Through a proxy the client itself makes the tunnel and then the TLS handshake with the host, by the same context and callback.
        if (proxyHost != null) {
          return Socket.startConnect(proxyHost, proxyPort!);
        }
        if (local) return Socket.startConnect(uri.host, uri.port);
        return SecureSocket.startConnect(uri.host, uri.port,
            context: context,
            onBadCertificate: (cert) => onBad(cert, uri.host, uri.port));
      };
  }

  /// Why the latest handshake with a host was refused, and when (a counter). A request only believes a refusal that happened after it started,
  /// so an old refusal is never blamed for a new failure. dart:io gives the callback no way to tell which request a handshake was for, so a
  /// failure of one request can still be taken for a refusal that a concurrent request to the same host just got; the cost is a "could not be
  /// verified" message instead of "offline" for that one request, and the host being refused at that moment is the thing worth reporting.
  final Map<String, (int, PinDecision)> _refused = {};
  int _clock = 0;

  /// The leaf certificate's dates of the latest refusal by the authorities, per host.
  final Map<String, (DateTime, DateTime)> _refusedDates = {};

  /// The TLS library has refused the certificate. This only remembers why, and never accepts.
  bool _note(X509Certificate cert, String host) {
    _refusedDates[host.toLowerCase()] = (cert.startValidity, cert.endValidity);
    return false;
  }

  bool _check(X509Certificate cert, String host) {
    final decision =
        _policy.check(host, cert.der, cert.startValidity, cert.endValidity);
    if (decision == PinDecision.accepted) return true;
    _refused[host.toLowerCase()] = (++_clock, decision);
    return false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final host = request.url.host.toLowerCase();
    if (request.url.scheme == 'http') {
      if (_allowLocalHttp && AppConfig.localHosts.contains(host)) {
        // Same rules as the pinned path where they apply: no redirect (a local mock must not lead to another host), and a timeout.
        request.followRedirects = false;
        return (_plain ??= http.Client())
            .send(request)
            .timeout(const Duration(seconds: 15));
      }
      throw PinningException(PinDecision.noPinsForHost, host);
    }
    if (request.url.scheme != 'https') {
      throw PinningException(PinDecision.noPinsForHost, host);
    }
    final rule = _policy.ruleFor(host);
    if (rule == HostRule.none) {
      throw PinningException(PinDecision.noPinsForHost, host);
    }
    final started = _clock;
    // A redirect is never followed: it could lead to plain http or to another host, and Biatec OIDC's API does not redirect.
    request.followRedirects = false;
    try {
      return await IOClient(httpClientFor(host)).send(request);
    } on Object catch (e) {
      if (rule == HostRule.authorities) {
        if (e is HandshakeException &&
            '$e'.contains('CERTIFICATE_VERIFY_FAILED')) {
          final dates = _refusedDates[host];
          throw PinningException(
              _policy.refusal('$e', notBefore: dates?.$1, notAfter: dates?.$2),
              host);
        }
        rethrow;
      }
      final refusal = _refused[host];
      if (refusal != null && refusal.$1 > started) {
        throw PinningException(refusal.$2, host);
      }
      rethrow;
    }
  }

  @override
  void close() {
    for (final c in _clients.values) {
      c.close();
    }
    _clients.clear();
    _plain?.close();
  }
}
