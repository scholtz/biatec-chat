// Adds two reproductions to the exported copy of existing test files, because the rigs they need are private to those files. Usage: node patch.cjs <app dir>
const fs = require("node:fs"), path = require("node:path");
const edit = (file, pairs) => {
  const p = path.join(process.argv[2], file);
  let s = fs.readFileSync(p, "utf8").replace(/\r\n/g, "\n");
  for (const [from, to] of pairs) { if (s.split(from).length !== 2) { console.error(`${file}: anchor not found once: ${from}`); process.exit(3); } s = s.replace(from, () => to); }
  fs.writeFileSync(p, s);
};
edit("test/enrollment/in_app_login_test.dart", [
  ["        if (devicesStatus != 200) {\n", `        if (devicesStatus == 4010) {
          return http.Response(jsonEncode({'error': 'invalid_proof'}), 401, headers: {'www-authenticate': 'Device error="invalid_proof"'});
        }
        if (devicesStatus != 200) {
`],
  ["  group('a device cancelled elsewhere', () {\n", `  test('AuditC2 invalid_proof: a refused device proof (a wrong clock) does not delete the enrollment', () async {
    final c = build(devicesStatus: 4010);
    await c.signInAndEnroll();
    await c.pollActivation();
    expect(c.state.phase, EnrollmentPhase.inactive);
    expect(keys.keys, isNotNull);
  });

  group('a device cancelled elsewhere', () {
`],
]);
edit("test/links/deep_link_test.dart", [["void main() {\n", `void main() {
  testWidgets('AuditC2 link_lock: the lock covers a link screen opened by a deep link', (tester) async {
    final rig = _Rig();
    await rig.pump(tester);
    await rig.deepLink(tester, _uri);
    expect(find.text('bank.example'), findsOneWidget);
    tester.widget<AuthenticatorApp>(find.byType(AuthenticatorApp)).lock!.lock();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final leaked = find.text('bank.example').evaluate().isNotEmpty;
    await tester.pumpWidget(const SizedBox());
    expect(leaked, isFalse, reason: 'the service name is readable while the app is locked');
  });

`]]);
