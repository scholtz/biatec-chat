// Contract test: the real enrollment client and controller against a running
// packages/consent-protocol/mock-oidc server (no hand-written responses).
//
//   MOCK_JSON_GROUPS=1 MOCK_TWO_KEYS=1 MOCK_TEST_HELPERS=1 MOCK_MAX_PENDING=1000 PORT=8089 pnpm --filter mock-oidc start   # from the repo root; 127.0.0.1:8089
//   flutter test --dart-define=MOCK_OIDC_URL=http://127.0.0.1:8089 test/enrollment/mock_oidc_contract_test.dart
//
// Skipped when MOCK_OIDC_URL is not set.

import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/enrollment_strings.dart';
import 'package:biatec_authenticator/security/device_proof.dart';
import 'package:biatec_authenticator/security/settings_client.dart';
import 'package:flutter_test/flutter_test.dart';

import '../approvals/support.dart';
import 'package:http/http.dart' as http;

void main() {
  const url = String.fromEnvironment('MOCK_OIDC_URL');
  final baseUrl = url.isNotEmpty ? url : null;

  /// An install, and the signer of its device proofs: its clients use it as in the app, and so does the test's own call.
  (EnrollmentController, DeviceProofSigner) install(DateTime Function() clock) {
    final keys = randomSoftwareKeyStore();
    final store = ObservableEnrollmentStore(MemoryEnrollmentStore());
    final proof = KeystoreDeviceProofSigner(keys: keys, enrollment: store);
    final controller = EnrollmentController(
      keys: keys,
      store: store,
      client: OidcEnrollmentClient(baseUrl: baseUrl!, proof: proof),
      devices: SettingsClient(baseUrl: baseUrl, proof: proof),
      clock: clock,
    );
    return (controller, proof);
  }

  test('two installs enroll, activate and receive a recovery code once',
      () async {
    // Needs a freshly started mock: Bob must have no device yet. The clock is a little ahead, because the app compares `active_at` (whole seconds of the
    // server's clock) with its own, and a first device enrolled in the same second must not read as waiting.
    var now = DateTime.now().toUtc().add(const Duration(seconds: 5));
    final (a, proofOfA) = install(() => now);
    final (b, _) = install(() => now);

    await a.enroll(loginToken: 'login-alice');
    await b.enroll(loginToken: 'login-bob');
    // Alice has a device already (the mock's seed), so this one is a later device and waits.
    expect(a.state.phase, EnrollmentPhase.inactive, reason: a.state.error);
    // Bob has none: his first device is active at once (rule 7, T-252), and the app goes on to the recovery code.
    expect(b.state.phase, EnrollmentPhase.activeRecoveryPending, reason: b.state.error);
    expect(b.recoveryCodeToShow, matches(RegExp(r'^[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}$')),
        reason: b.recoveryCodeError);
    expect(a.state.record!.kid, isNot(b.state.record!.kid));

    // Inactive: the server refuses a recovery code.
    final url = Uri.parse('$baseUrl/devices/recovery-code');
    final token = a.state.record!.deviceToken;
    final early = await http.post(url, headers: {
      'Authorization': 'Device $token',
      ...await proofOfA.headers('POST', url, token),
    });
    expect(early.statusCode, 403, reason: early.body);

    // Skip the 24 h delay on the server and in the controller's clock.
    await http.post(
        Uri.parse('$baseUrl/mock/devices/${a.state.record!.kid}/activate'));
    now = now.add(const Duration(hours: 25));
    await a.refresh();
    expect(a.state.phase, EnrollmentPhase.activeRecoveryPending);
    expect(a.recoveryCodeToShow,
        matches(RegExp(r'^[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}$')));

    await a.acknowledgeRecoveryCode();
    expect(a.state.phase, EnrollmentPhase.active);
    expect(a.recoveryCodeToShow, isNull);

    // A waiting device asks whether it is active, and is told when it was cancelled from another one.
    now = DateTime.now().toUtc();
    final (c, _) = install(() => now);
    await c.enroll(loginToken: 'login-alice');
    await c.pollActivation();
    expect(c.state.phase, EnrollmentPhase.inactive, reason: c.state.error);
    expect(c.waitingProblem, isNull);
    await SettingsClient(baseUrl: baseUrl!, proof: proofOfA)
        .cancelDevice(token, c.state.record!.kid);
    await c.pollActivation();
    expect(c.state.phase, EnrollmentPhase.notEnrolled);
    expect(c.state.notice, EnrollStrings.of().deviceCancelled);
    expect(await c.store.read(), isNull);
  }, skip: baseUrl == null ? 'set MOCK_OIDC_URL to run' : false);
}
