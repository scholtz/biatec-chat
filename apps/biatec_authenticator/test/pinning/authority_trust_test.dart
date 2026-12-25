// T-284: a host judged by the bundled authorities. Real TLS servers on this machine, with a certificate authority made for the test in place of Let's Encrypt.
import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/channel/device_channel.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/enrollment/widgets/enrollment_problem.dart';
import 'package:biatec_authenticator/security/pinning/pin_policy.dart';
import 'package:biatec_authenticator/security/pinning/pinned_http.dart';
import 'package:biatec_authenticator/security/pinning/pinning_texts.dart';
import 'package:biatec_authenticator/security/settings_client.dart';
import 'package:flutter_test/flutter_test.dart';

import '../security/fake_proof.dart';
import 'test_authority.dart';

void main() {
  final skip = opensslAvailable() ? null : 'openssl is not on the PATH';
  late Directory dir;
  late TestPki pki;
  late TestCertificate root, intermediate, foreignRoot, foreignIntermediate;
  late TestCertificate first, renewed;

  setUpAll(() async {
    if (skip != null) return;
    dir = Directory.systemTemp.createTempSync('authority_test_');
    pki = TestPki(dir);
    root = await pki.authority('root');
    intermediate = await pki.authority('intermediate', issuer: root);
    foreignRoot = await pki.authority('foreign-root');
    foreignIntermediate = await pki.authority('foreign-intermediate', issuer: foreignRoot);
    first = await pki.server('first', issuer: intermediate);
    renewed = await pki.server('renewed', issuer: intermediate);
  });

  tearDownAll(() {
    if (skip == null) dir.deleteSync(recursive: true);
  });

  PinPolicy trusting(TestCertificate authority, {List<String> hosts = const ['localhost']}) =>
      PinPolicy(authorityHosts: hosts, authoritiesPem: authority.pem);

  /// What a client with [policy] gets from a server that sends [chain]: "200", or the exception. [seen] collects what reached the server.
  Future<Object?> ask(PinPolicy policy, List<TestCertificate> chain, List<String> seen, {String host = 'localhost'}) async {
    final server = await serveChain(chain, (r) {
      seen.add(r.uri.path);
      r.response.close();
    });
    final client = PinnedHttp.create(policy);
    try {
      return (await client.get(Uri.parse('https://$host:${server.port}/secret'))).statusCode;
    } on Object catch (e) {
      return e;
    } finally {
      client.close();
      await server.close(force: true);
    }
  }

  // On a Mac dart:io asks Apple's trust evaluation, which does not say that the name was the reason.
  final wrongHost = Platform.isMacOS ? PinDecision.untrusted : PinDecision.wrongHost;

  Matcher refused(PinDecision decision) => isA<PinningException>().having((e) => e.decision, 'decision', decision);

  group('a certificate from a trusted authority', () {
    test('connects, and so does its renewal with a new key, without any change of the app', () async {
      final policy = trusting(root);
      final seen = <String>[];
      expect(await ask(policy, [first, intermediate], seen), 200);
      expect(File(first.keyPath).readAsStringSync(), isNot(File(renewed.keyPath).readAsStringSync()));
      expect(await ask(policy, [renewed, intermediate], seen), 200);
      expect(seen, ['/secret', '/secret']);
    });

    test('connects by a new root as well as by the old root that signed it, the way the servers send their chain today', () async {
      final newRoot = await pki.authority('new-root');
      final cross = await pki.authority('new-root-by-old', issuer: root, commonName: 'new-root', keyOf: newRoot);
      final issuer = await pki.authority('new-intermediate', issuer: newRoot);
      final leaf = await pki.server('new-leaf', issuer: issuer);
      final chain = [leaf, issuer, cross];
      expect(await ask(trusting(root), chain, []), 200, reason: 'only the old root is known');
      expect(await ask(trusting(newRoot), chain, []), 200, reason: 'only the new root is known');
      expect(await ask(trusting(newRoot), [leaf, issuer], []), 200, reason: 'the server stopped sending the cross-signed copy');
      expect(await ask(trusting(foreignRoot), chain, []), refused(PinDecision.untrusted));
    });

    test('for a host that is not in the policy is refused, and the server is not even connected to', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      var connections = 0;
      server.listen((s) {
        connections++;
        s.destroy();
      });
      final client = PinnedHttp.create(trusting(root));
      await expectLater(client.get(Uri.parse('https://127.0.0.1:${server.port}/')), throwsA(refused(PinDecision.noPinsForHost)));
      client.close();
      await server.close();
      expect(connections, 0);
    });

    test('is refused by a host with explicit pins when its key is not pinned', () async {
      final pin = 'sha256/${'A' * 43}=';
      final seen = <String>[];
      final policy = PinPolicy(
        pins: {'localhost': [pin]},
        authorityHosts: ['localhost', 'other.example'],
        authoritiesPem: root.pem,
      );
      expect(await ask(policy, [first, intermediate], seen), refused(PinDecision.pinMismatch));
      expect(seen, isEmpty);
    });
  }, skip: skip);

  group('is refused before a request is sent:', () {
    final now = DateTime.now();
    final cases = <String, (PinDecision, Future<List<TestCertificate>> Function())>{
      'a foreign authority': (
        PinDecision.untrusted,
        () async => [await pki.server('foreign', issuer: foreignIntermediate), foreignIntermediate, foreignRoot]
      ),
      'a foreign authority with the name of the trusted one': (
        PinDecision.untrusted,
        () async {
          final twin = await pki.authority('twin', commonName: 'root');
          return [await pki.server('by-twin', issuer: twin), twin];
        }
      ),
      'a self-signed certificate': (PinDecision.untrusted, () async => [await pki.server('self')]),
      'a missing intermediate': (PinDecision.untrusted, () async => [first]),
      'a certificate for another host name': (
        wrongHost,
        () async => [await pki.server('other', issuer: intermediate, names: 'DNS:other.example'), intermediate]
      ),
      'an expired certificate': (
        PinDecision.expired,
        () async => [
              await pki.server('expired',
                  issuer: intermediate, from: now.subtract(const Duration(days: 20)), to: now.subtract(const Duration(days: 2))),
              intermediate
            ]
      ),
      'a certificate that is not valid yet': (
        PinDecision.notYetValid,
        () async => [
              await pki.server('future', issuer: intermediate, from: now.add(const Duration(days: 2)), to: now.add(const Duration(days: 20))),
              intermediate
            ]
      ),
    };
    cases.forEach((name, c) {
      test(name, () async {
        final seen = <String>[];
        expect(await ask(trusting(root), await c.$2(), seen), refused(c.$1));
        expect(seen, isEmpty);
      });
    });

    test('a certificate that is not for servers, and one issued by a server certificate', () async {
      final seen = <String>[];
      final wrongUse = await pki.server('client-use', issuer: intermediate, usage: 'clientAuth');
      expect(await ask(trusting(root), [wrongUse, intermediate], seen), isA<PinningException>());
      final byLeaf = await pki.server('by-leaf', issuer: first);
      expect(await ask(trusting(root), [byLeaf, first, intermediate], seen), isA<PinningException>());
      expect(seen, isEmpty);
    });
  }, skip: skip);

  group('the WebSocket of the device channel', () {
    tearDown(() => PinnedHttp.configure(PinPolicy.none()));

    Future<Object?> open(Uri uri) async {
      try {
        final socket = connectHubSocket(uri);
        await socket.ready.timeout(const Duration(seconds: 10));
        await socket.close();
        return 'open';
      } on Object catch (e) {
        return e;
      }
    }

    test('follows the same rule: a renewed certificate opens, a foreign one gets no request', () async {
      PinnedHttp.configure(trusting(root));
      final seen = <String>[];
      Future<void> accept(HttpRequest r) async {
        seen.add(r.uri.path);
        (await WebSocketTransformer.upgrade(r)).listen((_) {});
      }

      for (final leaf in [first, renewed]) {
        final server = await serveChain([leaf, intermediate], accept);
        expect(await open(Uri.parse('wss://localhost:${server.port}/hub')), 'open');
        await server.close(force: true);
      }
      expect(seen, ['/hub', '/hub']);
      final foreign = await pki.server('foreign-ws', issuer: foreignIntermediate);
      final server = await serveChain([foreign, foreignIntermediate], accept);
      expect(await open(Uri.parse('wss://localhost:${server.port}/hub?access_token=t')), isNot('open'));
      await server.close(force: true);
      expect(seen, hasLength(2));
    });

    test('a redirect to another host is not followed, whatever certificate that host has', () async {
      PinnedHttp.configure(trusting(root));
      var reached = 0;
      final elsewhere = await pki.server('elsewhere', issuer: intermediate, names: 'IP:127.0.0.1');
      final target = await serveChain([elsewhere, intermediate], (r) {
        reached++;
        r.response.close();
      });
      final server = await serveChain([first, intermediate], (r) {
        r.response
          ..statusCode = 302
          ..headers.set('location', 'https://127.0.0.1:${target.port}/')
          ..close();
      });
      expect(await open(Uri.parse('wss://localhost:${server.port}/hub')), isNot('open'));
      expect(reached, 0);
      await server.close(force: true);
      await target.close(force: true);
    });

    test('the client of a host opens no other scheme: not plain http to it, and not http elsewhere', () async {
      PinnedHttp.configure(trusting(root, hosts: ['biatec.example']));
      final client = PinnedHttp.webSocketClient('biatec.example');
      // The host has the rule of this client, so only the scheme can refuse it; a connection would be a SocketException (no such name).
      for (final url in ['http://biatec.example/', 'http://192.0.2.1/']) {
        await expectLater(client.getUrl(Uri.parse(url)), throwsA(refused(PinDecision.noPinsForHost)), reason: url);
      }
    });

    test('through a proxy the certificate of the host is checked in the same way', () async {
      final seen = <String>[];
      final foreign = await pki.server('foreign-proxy', issuer: foreignIntermediate);
      final good = await serveChain([renewed, intermediate], (r) {
        seen.add('good');
        r.response.close();
      });
      final bad = await serveChain([foreign, foreignIntermediate], (r) {
        seen.add('bad');
        r.response.close();
      });
      // The proxy leads every tunnel to [target], as one that intercepts does.
      var target = good.port;
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      proxy.listen((r) async {
        expect(r.method, 'CONNECT');
        r.response.contentLength = 0;
        final near = await r.response.detachSocket();
        final far = await Socket.connect(InternetAddress.loopbackIPv4, target);
        unawaited(near.cast<List<int>>().pipe(far).catchError((_) {}));
        unawaited(far.cast<List<int>>().pipe(near).catchError((_) {}));
      });
      Future<Object?> get() async {
        PinnedHttp.configure(trusting(root));
        final client = PinnedHttp.webSocketClient('localhost')..findProxy = (_) => 'PROXY 127.0.0.1:${proxy.port}';
        try {
          return (await (await client.getUrl(Uri.parse('https://localhost:${good.port}/'))).close()).statusCode;
        } on Object catch (e) {
          return e;
        }
      }

      expect(await get(), 200);
      target = bad.port;
      expect(await get(), isA<HandshakeException>());
      expect(seen, ['good']);
      await proxy.close(force: true);
      await good.close(force: true);
      await bad.close(force: true);
    });
  }, skip: skip);

  group('what the user reads', () {
    test('each case has its own words, in English and Slovak, from every client, and none offers to go on', () async {
      final now = DateTime.now();
      final chains = {
        PinDecision.untrusted: [await pki.server('t1', issuer: foreignRoot)],
        if (!Platform.isMacOS) PinDecision.wrongHost: [await pki.server('t2', issuer: intermediate, names: 'DNS:other.example'), intermediate],
        PinDecision.expired: [
          await pki.server('t3', issuer: intermediate, from: now.subtract(const Duration(days: 9)), to: now.subtract(const Duration(days: 2))),
          intermediate
        ],
        PinDecision.notYetValid: [await pki.server('t4', issuer: intermediate, from: now.add(const Duration(days: 2))), intermediate],
      };
      final messages = <String>{};
      for (final MapEntry(key: decision, value: chain) in chains.entries) {
        final server = await serveChain(chain, (r) => r.response.close());
        final url = 'https://localhost:${server.port}';
        final client = PinnedHttp.create(trusting(root));
        final expected = PinningTexts.en.refusal(decision, 'localhost');
        messages.add(expected);
        await expectLater(
            ApprovalClient(proof: const FakeDeviceProof(), baseUrl: url, client: client).pending('t'),
            throwsA(isA<ApprovalException>().having((e) => e.message, 'message', expected).having((e) => e.offline, 'offline', isFalse)));
        await expectLater(SettingsClient(proof: const FakeDeviceProof(), baseUrl: url, client: client).devices('t'),
            throwsA(isA<ApprovalException>().having((e) => e.message, 'message', expected).having((e) => e.offline, 'offline', isFalse)));
        await expectLater(OidcEnrollmentClient(proof: const FakeDeviceProof(), baseUrl: url, client: client).requestRecoveryCode('t'),
            throwsA(isA<EnrollmentException>().having((e) => e.message, 'message', expected)));
        // The enrollment screen gets the English text and shows it in its language.
        for (final locale in const [Locale('en'), Locale('sk')]) {
          final problem = classifyEnrollmentError(expected, locale: locale);
          expect(problem.kind, EnrollmentProblemKind.unverified);
          expect(problem.message, PinningTexts.of(locale).refusal(decision, 'localhost'));
        }
        client.close();
        await server.close(force: true);
      }
      expect(messages, hasLength(chains.length));
    }, skip: skip);

    test('only the cases about the time speak of the clock, and only the untrusted one of an update', () {
      for (final d in PinDecision.values) {
        final text = PinningTexts.en.refusal(d, 'h.example');
        expect(text.contains('clock'), d == PinDecision.expired || d == PinDecision.notYetValid, reason: d.name);
        expect(text, contains('nothing was sent'));
        expect(text.contains('update the app'), !text.contains('clock') && d != PinDecision.wrongHost, reason: d.name);
      }
    });

    test('where the platform only says that the check failed (iOS, macOS), the dates of the certificate decide', () {
      final policy = PinPolicy(authorityHosts: ['h'], authoritiesPem: '', clock: () => DateTime.utc(2027));
      PinDecision of(DateTime a, DateTime b) =>
          policy.refusal('CERTIFICATE_VERIFY_FAILED: ok(handshake.cc:393)', notBefore: a, notAfter: b);
      expect(of(DateTime.utc(2025), DateTime.utc(2026)), PinDecision.expired);
      expect(of(DateTime.utc(2028), DateTime.utc(2029)), PinDecision.notYetValid);
      expect(of(DateTime.utc(2026), DateTime.utc(2028)), PinDecision.untrusted);
      expect(policy.refusal('CERTIFICATE_VERIFY_FAILED'), PinDecision.untrusted);
    });
  });
}
