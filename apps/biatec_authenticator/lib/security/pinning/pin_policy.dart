import 'dart:typed_data';

import 'authorities.dart';
import 'spki_pin.dart';

/// What the policy says about the certificate a server presented.
enum PinDecision {
  accepted,

  /// The host has neither pins nor the bundled authorities: nothing else is ever trusted.
  noPinsForHost,

  /// The certificate's public key is not one of the host's pins.
  pinMismatch,

  /// The certificate does not lead to one of the bundled authorities.
  untrusted,

  /// The certificate is for another host name.
  wrongHost,
  notYetValid,
  expired,

  /// The certificate could not be read.
  unreadable,
}

/// How the certificate of a host is judged. The system's list of trusted authorities, and what a user or administrator added to it, is never used.
enum HostRule {
  /// The host is not one the app talks to: no connection is opened.
  none,

  /// The key of the leaf certificate must be one of the host's pins, inside its validity dates ([PinPolicy.check]).
  pins,

  /// The certificate must lead to one of the bundled authorities, name the host and be inside its validity dates (the TLS library checks all three).
  authorities,
}

/// Which servers the app accepts, per host, by one of two rules ([HostRule]).
///
/// Biatec OIDC's own hosts use the authorities: their certificates are renewed about monthly, often with a new key, and a renewal must not need a release.
/// A provider built in with explicit pins uses the pins. For those the trust is one static key per host: names in the certificate are not compared (the key
/// is pinned to the host in this table), and a key listed for two hosts is accepted for both. A host with pins never falls back to the authorities.
/// Neither rule checks revocation.
class PinPolicy {
  PinPolicy({
    Map<String, Iterable<String>> pins = const {},
    Iterable<String> authorityHosts = const [],
    String? authoritiesPem,
    DateTime Function()? clock,
  })  : _clock = clock ?? DateTime.now,
        _pins = {
          for (final e in pins.entries)
            e.key.toLowerCase(): {
              for (final p in e.value)
                SpkiPin.parse(p) ??
                    (throw ArgumentError('Not a pin for ${e.key}.')),
            },
        },
        _authorityHosts = {for (final h in authorityHosts) h.toLowerCase()},
        authoritiesPem = authoritiesPem ?? bundledAuthoritiesPem;

  /// A policy that trusts no host.
  PinPolicy.none()
      : _pins = const {},
        _authorityHosts = const {},
        authoritiesPem = '',
        _clock = DateTime.now;

  final Map<String, Set<String>> _pins;
  final Set<String> _authorityHosts;

  /// The authorities of [HostRule.authorities], as PEM.
  final String authoritiesPem;
  final DateTime Function() _clock;

  HostRule ruleFor(String host) {
    final h = host.toLowerCase();
    if (_pins.containsKey(h)) return HostRule.pins;
    return _authorityHosts.contains(h) ? HostRule.authorities : HostRule.none;
  }

  Set<String> pinsFor(String host) => _pins[host.toLowerCase()] ?? const {};

  bool get isEmpty => _pins.isEmpty && _authorityHosts.isEmpty;

  Iterable<String> get hosts => {..._pins.keys, ..._authorityHosts};

  /// The pin rule: decides on the certificate [der] (valid from [notBefore] to [notAfter]) presented by [host].
  PinDecision check(
      String host, Uint8List der, DateTime notBefore, DateTime notAfter) {
    final pins = pinsFor(host);
    if (pins.isEmpty) return PinDecision.noPinsForHost;
    final String pin;
    try {
      pin = SpkiPin.fromCertificate(der);
    } on CertificateFormatException {
      return PinDecision.unreadable;
    }
    // Without stopping at the first pin that is different.
    var match = false;
    for (final p in pins) {
      if (_sameText(p, pin)) match = true;
    }
    if (!match) return PinDecision.pinMismatch;
    return _dates(notBefore, notAfter);
  }

  PinDecision _dates(DateTime notBefore, DateTime notAfter) {
    final now = _clock();
    if (now.isBefore(notBefore)) return PinDecision.notYetValid;
    if (now.isAfter(notAfter)) return PinDecision.expired;
    return PinDecision.accepted;
  }

  /// Why the TLS library refused a certificate under [HostRule.authorities], for the words the user reads; the refusal itself is already final.
  ///
  /// [error] is the library's text, which names the first check that failed. iOS and macOS only say that the evaluation failed: there the dates of the leaf
  /// certificate decide, and a wrong name is reported as [PinDecision.untrusted].
  PinDecision refusal(String error, {DateTime? notBefore, DateTime? notAfter}) {
    final e = error.toLowerCase();
    if (e.contains('certificate has expired')) return PinDecision.expired;
    if (e.contains('certificate is not yet valid')) {
      return PinDecision.notYetValid;
    }
    if (e.contains('hostname mismatch') || e.contains('ip address mismatch')) {
      return PinDecision.wrongHost;
    }
    if (e.contains('issuer certificate') ||
        RegExp('self.signed').hasMatch(e) ||
        notBefore == null ||
        notAfter == null) {
      return PinDecision.untrusted;
    }
    final dates = _dates(notBefore, notAfter);
    return dates == PinDecision.accepted ? PinDecision.untrusted : dates;
  }

  static bool _sameText(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
