import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/security/pinning/authorities.dart';
import 'package:biatec_authenticator/security/pinning/pins.dart';
import 'package:biatec_authenticator/security/pinning/spki_pin.dart';
import 'package:flutter_test/flutter_test.dart';

String read(String path) => File(path).readAsStringSync();

/// The public keys of the bundled authorities: iOS pins these (it has no way to carry the certificates).
final rootPins = [
  for (final a in bundledAuthorities)
    SpkiPin.fromCertificate(base64.decode(a.pem.split('\n').where((l) => l.isNotEmpty && !l.startsWith('-----')).join())),
];

void main() {
  group('Android network security config', () {
    final main =
        read('android/app/src/main/res/xml/network_security_config.xml');
    final debug =
        read('android/app/src/debug/res/xml/network_security_config.xml');
    final manifest = read('android/app/src/main/AndroidManifest.xml');

    test('is used by the app', () {
      expect(
          manifest,
          contains(
              'android:networkSecurityConfig="@xml/network_security_config"'));
    });

    test('release: no cleartext, system authorities only, no user certificates',
        () {
      expect(main, contains('<base-config cleartextTrafficPermitted="false">'));
      expect(main, contains('<certificates src="system" />'));
      expect(main, isNot(contains('src="user"')));
      expect(main, isNot(contains('cleartextTrafficPermitted="true"')));
      expect(main, isNot(contains('debug-overrides')));
    });

    test('Biatec OIDC\'s hosts trust the bundled authorities and nothing else, in every build, and no pin can run out', () {
      for (final config in [main, debug]) {
        final block = RegExp(r'<domain-config cleartextTrafficPermitted="false">(.*?)</domain-config>', dotAll: true)
            .firstMatch(config)!
            .group(1)!;
        expect(RegExp(r'<domain includeSubdomains="false">([^<]+)</domain>').allMatches(block).map((m) => m.group(1)).toSet(),
            authorityHosts);
        expect(RegExp('src="([^"]*)"').allMatches(block).map((m) => m.group(1)), ['@raw/biatec_oidc_authorities']);
        // Android stops enforcing a pin-set after its expiration, silently.
        expect(config, isNot(contains('<pin-set')));
      }
    });

    test('debug: plain http for this machine and nowhere else', () {
      final allowed = RegExp(
              r'<domain-config cleartextTrafficPermitted="true">(.*?)</domain-config>',
              dotAll: true)
          .firstMatch(debug);
      expect(allowed, isNotNull);
      final domains = RegExp(r'>([^<]+)</domain>')
          .allMatches(allowed!.group(1)!)
          .map((x) => x.group(1))
          .toSet();
      expect(domains, {'10.0.2.2', 'localhost', '127.0.0.1'});
      expect(
          debug, contains('<base-config cleartextTrafficPermitted="false">'));
      // Android adds what debug-overrides trusts to every host, also to the ones with their own anchors.
      expect(debug, isNot(contains('debug-overrides')));
    });
  });

  group('iOS', () {
    final plist = read('ios/Runner/Info.plist');

    test('pins the domains and has no exceptions', () {
      expect(plist, contains('NSPinnedDomains'));
      expect(plist, contains('NSPinnedCAIdentities'));
      expect(plist, isNot(contains('NSAllowsArbitraryLoads')));
      expect(plist, isNot(contains('NSExceptionDomains')));
      expect(plist, isNot(contains('NSAllowsLocalNetworking')));
      for (final host in authorityHosts) {
        final block = RegExp('<key>${RegExp.escape(host)}</key>\\s*<dict>(.*?)</array>', dotAll: true).firstMatch(plist)!.group(1)!;
        expect(RegExp('<string>([^<]+)</string>').allMatches(block).map((m) => m.group(1)), unorderedEquals(rootPins), reason: host);
      }
    });
  });

  test('the guide lists the keys, says how to compute a pin and how to change the list, and no longer asks to reuse a key', () {
    final doc = read('../../docs/AUTHENTICATOR-PINNING.md');
    expect(doc, contains('openssl pkey -pubin -outform DER'));
    expect(doc, contains('Changing the list'));
    expect(doc, contains('Rotating a pinned key'));
    expect(doc, isNot(contains('rotationPolicy: Never')));
    for (final pin in rootPins) {
      expect(doc, contains(pin));
    }
  });
}
