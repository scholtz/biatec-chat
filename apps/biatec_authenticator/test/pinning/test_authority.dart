import 'dart:convert';
import 'dart:io';

/// A certificate and key made with openssl for these tests only. No key is kept in the repository, and the folder is deleted afterwards.
class TestCertificate {
  TestCertificate(this.dir, this.name);
  final Directory dir;
  final String name;

  String get certPath => '${dir.path}/$name.crt';
  String get keyPath => '${dir.path}/$name.key';
  String get pem => File(certPath).readAsStringSync();
}

/// Makes certificate authorities and the certificates they issue (`openssl ca`, which can set any validity dates in every openssl 3).
class TestPki {
  TestPki(this.dir) {
    File('${dir.path}/ca.cnf').writeAsStringSync('''
[ca]
default_ca = d
[d]
new_certs_dir = .
database = index.txt
serial = serial
rand_serial = yes
unique_subject = no
default_md = sha256
policy = p
[p]
commonName = supplied
[req]
distinguished_name = dn
[dn]
''');
    File('${dir.path}/index.txt').writeAsStringSync('');
  }

  final Directory dir;

  Future<void> _run(List<String> args) async {
    final r = await Process.run('openssl', args, workingDirectory: dir.path);
    if (r.exitCode != 0) throw StateError('openssl $args: ${r.stderr}');
  }

  static String _date(DateTime d) =>
      '${d.toUtc().toIso8601String().replaceAll(RegExp(r'[-:T]'), '').substring(0, 14)}Z';

  static const caExtensions =
      'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n';

  /// A certificate named [name], signed by [issuer] (by itself when null). [keyOf] reuses that certificate's key: a cross-signed copy.
  Future<TestCertificate> issue(String name,
      {TestCertificate? issuer,
      String? commonName,
      TestCertificate? keyOf,
      required String extensions,
      DateTime? from,
      DateTime? to}) async {
    final c = TestCertificate(dir, name);
    if (keyOf == null) {
      await _run(['ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', '$name.key']);
    } else {
      File(keyOf.keyPath).copySync(c.keyPath);
    }
    await _run(['req', '-new', '-key', '$name.key', '-out', '$name.csr', '-config', 'ca.cnf', '-subj', '/CN=${commonName ?? name}']);
    File('${dir.path}/$name.ext').writeAsStringSync(extensions);
    final now = DateTime.now();
    await _run([
      'ca', '-batch', '-notext', '-config', 'ca.cnf',
      '-in', '$name.csr', '-out', '$name.crt', '-extfile', '$name.ext',
      '-startdate', _date(from ?? now.subtract(const Duration(days: 1))),
      '-enddate', _date(to ?? now.add(const Duration(days: 30))),
      '-keyfile', '${issuer?.name ?? name}.key',
      if (issuer == null) '-selfsign' else ...['-cert', '${issuer.name}.crt'],
    ]);
    return c;
  }

  Future<TestCertificate> authority(String name, {TestCertificate? issuer, String? commonName, TestCertificate? keyOf}) =>
      issue(name, issuer: issuer, commonName: commonName, keyOf: keyOf, extensions: caExtensions);

  /// A server certificate for [names] (`DNS:localhost`).
  Future<TestCertificate> server(String name,
          {TestCertificate? issuer, String names = 'DNS:localhost', String usage = 'serverAuth', DateTime? from, DateTime? to}) =>
      issue(name,
          issuer: issuer,
          from: from,
          to: to,
          extensions: 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=$usage\nsubjectAltName=$names\n');
}

/// An https server on this machine that sends [chain], leaf first, and hands each request to [onRequest].
Future<HttpServer> serveChain(List<TestCertificate> chain, void Function(HttpRequest) onRequest, {Object? address}) async {
  final context = SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(chain.map((c) => c.pem).join('\n')))
    ..usePrivateKey(chain.first.keyPath);
  final server = await HttpServer.bindSecure(address ?? InternetAddress.loopbackIPv4, 0, context);
  server.listen(onRequest);
  return server;
}

bool opensslAvailable() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}
