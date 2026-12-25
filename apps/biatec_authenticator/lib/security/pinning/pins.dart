import 'package:flutter/foundation.dart';

import '../../config.dart';
import 'pin_policy.dart';
import 'spki_pin.dart';

/// Biatec OIDC's own hosts. Their certificates must lead to one of the bundled authorities (`authorities.dart`), so a renewal, with or without a new key, needs
/// no release. A host is added here together with the native files: see `docs/AUTHENTICATOR-PINNING.md`.
const Set<String> authorityHosts = {'oidc.biatec.io', 'stage.oidc.biatec.io'};

const String _definedPins = String.fromEnvironment('OIDC_PINS');

/// The policy for a build that talks to [config]'s Biatec OIDC.
///
/// - The mock and a plain-http developer URL need none.
/// - With `--dart-define=OIDC_PINS=...` the host is accepted only with one of those keys, also when it is one of [authorityHosts].
/// - Without it, one of [authorityHosts] is judged by the bundled authorities, and any other host is refused: there is no HTTPS on the system's trust.
/// - Pins of a release build on iOS or Android are at least two (the current key and a backup), so one lost or rotated key cannot lock every user out.
///
/// Throws [ConfigException], and the app then says why it cannot start.
PinPolicy pinPolicyFor(
  AppConfig config, {
  String? definedPins,
  bool? release,
  bool? mobile,
  DateTime Function()? clock,
}) {
  final uri = Uri.parse(config.oidcBaseUrl);
  if (uri.scheme != 'https') return PinPolicy.none();
  final host = uri.host.toLowerCase();
  final isRelease = release ?? !kDebugMode;
  final isMobile = mobile ??
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  final defined = (definedPins ?? _definedPins).trim();
  if (defined.isEmpty && authorityHosts.contains(host)) {
    return PinPolicy(authorityHosts: [host], clock: clock);
  }
  final raw = defined.split(RegExp(r'[,\s]+')).where((p) => p.isNotEmpty);
  final pins = <String>{};
  for (final p in raw) {
    final parsed = SpkiPin.parse(p);
    if (parsed == null) {
      throw const ConfigException(
          'OIDC_PINS has a value that is not a pin (sha256/ and 32 bytes in Base64).');
    }
    pins.add(parsed);
  }
  if (pins.isEmpty) {
    throw ConfigException('There are no certificate pins for $host. Pass them '
        'with --dart-define=OIDC_PINS=sha256/...,sha256/... (see docs/AUTHENTICATOR-PINNING.md).');
  }
  if (isRelease && isMobile && pins.length < 2) {
    throw ConfigException('A release build needs at least two certificate '
        'pins for $host: the current key and a backup.');
  }
  return PinPolicy(pins: {host: pins}, clock: clock);
}
