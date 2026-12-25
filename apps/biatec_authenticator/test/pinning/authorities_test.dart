// The bundled authorities (lib/security/pinning/authorities.dart) and the chains Biatec OIDC's servers sent on 2026-12-25. The chains are checked with openssl at a
// fixed time, so the tests keep passing after the certificates expire.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:biatec_authenticator/security/pinning/authorities.dart';
import 'package:biatec_authenticator/security/pinning/pins.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_authority.dart';

const _raw = 'android/app/src/main/res/raw/biatec_oidc_authorities.pem';

Uint8List _der(String pem) => base64.decode(
    pem.split('\n').where((l) => l.isNotEmpty && !l.startsWith('-----')).join());

BundledAuthority _root(String name) =>
    bundledAuthorities.singleWhere((a) => a.name == name);

void main() {
  final skip = opensslAvailable() ? null : 'openssl is not on the PATH';
  late Directory dir;
  setUpAll(() => dir = Directory.systemTemp.createTempSync('authorities_test_'));
  tearDownAll(() => dir.deleteSync(recursive: true));

  test('are the four roots of Let\'s Encrypt with the published fingerprints, each in the guide', () {
    // As listed at letsencrypt.org/certificates and in the CCADB (AllCertificateRecords) on 2026-12-25.
    const published = {
      'ISRG Root X1': '96BCEC06264976F37460779ACF28C5A7CFE8A3C0AAE11A8FFCEE05C0BDDF08C6',
      'ISRG Root X2': '69729B8E15A86EFC177A57AFB7171DFC64ADD28C2FCA8CF1507E34453CCB1470',
      'ISRG Root YR': 'E57B7E6F150C419102E8D5C055729FF967B9D1A829BF00CEC89CA604EBF4A86F',
      'ISRG Root YE': 'E14FFCAD5B0025731006CAA43A121A22D8E9700F4FB9CF852F02A708AA5D5666',
    };
    final guide = File('../../docs/AUTHENTICATOR-PINNING.md').readAsStringSync();
    expect(bundledAuthorities.map((a) => a.name).toSet(), published.keys.toSet());
    for (final a in bundledAuthorities) {
      final digest = '${sha256.convert(_der(a.pem))}'.toUpperCase();
      expect(digest, published[a.name], reason: a.name);
      expect(a.sha256, digest, reason: a.name);
      expect(guide, contains(digest), reason: a.name);
      expect(guide, contains(a.notAfter), reason: a.name);
    }
  });

  test('Android\'s own stack gets the same list', () {
    expect(File(_raw).readAsStringSync().replaceAll('\r\n', '\n'), bundledAuthoritiesPem);
  });

  test('a certificate of the list ends no earlier than two years from now: time to release another list', () {
    for (final a in bundledAuthorities) {
      expect(DateTime.parse(a.notAfter).isAfter(DateTime.now().add(const Duration(days: 730))), isTrue,
          reason: '${a.name}: see "Changing the list" in docs/AUTHENTICATOR-PINNING.md');
    }
  });

  group('with openssl', () {
    Future<ProcessResult> openssl(List<String> args) => Process.run('openssl', args, workingDirectory: dir.path);

    test('each is a self-signed certificate authority with the end date of the list', () async {
      for (final a in bundledAuthorities) {
        File('${dir.path}/r.pem').writeAsStringSync(a.pem);
        final r = await openssl(['x509', '-in', 'r.pem', '-noout', '-subject', '-issuer', '-enddate', '-text']);
        final out = '${r.stdout}';
        final subject = RegExp(r'^subject=(.*)$', multiLine: true).firstMatch(out)!.group(1);
        expect(RegExp(r'^issuer=(.*)$', multiLine: true).firstMatch(out)!.group(1), subject, reason: a.name);
        expect(out, contains('CA:TRUE'));
        final end = RegExp(r'^notAfter=(\w+) +(\d+) \S+ (\d+) GMT', multiLine: true).firstMatch(out)!;
        const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
        expect(
            '${end.group(3)}-${'${months.indexOf(end.group(1)!) + 1}'.padLeft(2, '0')}-${end.group(2)!.padLeft(2, '0')}',
            a.notAfter);
      }
    });

    /// Whether the stored chain of [host] is accepted for [name] at [when] with only [roots] trusted.
    Future<bool> accepted(String host, String roots, {String? name, DateTime? when}) async {
      final file = host == 'oidc.biatec.io' ? 'production' : 'stage';
      final certs = RegExp(r'-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----')
          .allMatches(File('test/pinning/fixtures/${file}_chain_2026_12_25.pem').readAsStringSync())
          .map((m) => m.group(0)!)
          .toList();
      expect(certs, hasLength(3));
      File('${dir.path}/roots.pem').writeAsStringSync(roots);
      File('${dir.path}/leaf.pem').writeAsStringSync('${certs.first}\n');
      File('${dir.path}/sent.pem').writeAsStringSync('${certs.skip(1).join('\n')}\n');
      final at = (when ?? DateTime.utc(2026, 12, 25, 12)).millisecondsSinceEpoch ~/ 1000;
      final r = await openssl([
        'verify', '-no-CAfile', '-no-CApath', '-no-CAstore', '-CAfile', 'roots.pem', '-untrusted', 'sent.pem',
        '-purpose', 'sslserver', '-attime', '$at', '-verify_hostname', name ?? host, 'leaf.pem',
      ]);
      return r.exitCode == 0;
    }

    test('lead to the certificates of the stage and the production host', () async {
      for (final host in authorityHosts) {
        expect(await accepted(host, bundledAuthoritiesPem), isTrue, reason: host);
        // Each generation of the RSA roots is enough alone, so losing one of them does not lock the app out.
        expect(await accepted(host, _root('ISRG Root X1').pem), isTrue, reason: '$host by X1');
        expect(await accepted(host, _root('ISRG Root YR').pem), isTrue, reason: '$host by YR');
      }
    });

    test('and the check of those chains can fail: another root, another name, another time', () async {
      const host = 'stage.oidc.biatec.io';
      expect(await accepted(host, _root('ISRG Root YE').pem), isFalse);
      expect(await accepted(host, bundledAuthoritiesPem, name: 'oidc.biatec.io'), isFalse);
      expect(await accepted(host, bundledAuthoritiesPem, when: DateTime.utc(2027, 3)), isFalse);
    });
  }, skip: skip);
}
