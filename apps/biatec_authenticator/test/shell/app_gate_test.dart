import 'dart:async';
import 'dart:convert';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_services.dart';
import 'package:biatec_authenticator/approvals/history_screen.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/approvals/pending_screen.dart';
import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/enrollment_screen.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/oidc_enrollment_client.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/security/windows_secure_storage.dart';
import 'package:biatec_authenticator/shell/app_gate.dart';
import 'package:biatec_authenticator/shell/shell_controller.dart';
import 'package:biatec_authenticator/ui/ui.dart';
import 'package:biatec_authenticator/update/update_guard.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../security/fake_proof.dart';
import '../approvals/approval_test.dart' show firstVector;
import '../codes/support.dart';
import '../lock/support.dart';
import '../settings/support.dart';
import 'app_shell_test.dart' show ShellRig;

/// A store whose reads do not answer until [release] is called.
class _HangingStore extends MemoryEnrollmentStore {
  final _gate = Completer<void>();
  void release() => _gate.complete();

  @override
  Future<EnrollmentRecord?> read() async {
    if (!_gate.isCompleted) await _gate.future;
    return super.read();
  }
}

/// A store that cannot be read, until [discard] deletes its file. [why] null: held by another program.
class _Unread extends MemoryEnrollmentStore implements SavedData {
  _Unread(this.why);

  final UnreadableStorage? why;
  bool unread = true, failDiscard = false;
  int discards = 0;

  @override
  Future<EnrollmentRecord?> read() async =>
      unread ? throw why ?? StateError('held open') : super.read();

  @override
  Future<UnreadableStorage?> problem() async =>
      unread ? why ?? (throw StateError('held open')) : null;

  @override
  Future<void> discard(UnreadableStorage confirmed) async {
    expect(confirmed, same(why));
    discards++;
    if (failDiscard) throw StateError('held open');
    unread = false;
  }
}

class _MinimumBuilds implements MinimumBuildStore {
  final written = <int>[];

  @override
  Future<int> read() async => 0;

  @override
  Future<void> write(int value) async => written.add(value);
}

/// A controller whose refresh (the part that may use the network) is slow.
/// Counts reads.
class _CountingReads extends MemoryEnrollmentStore {
  var reads = 0;

  @override
  Future<EnrollmentRecord?> read() {
    reads++;
    return super.read();
  }
}

class _SlowEnrollment extends EnrollmentController {
  _SlowEnrollment(ShellRig rig, {ObservableEnrollmentStore? store})
      : super(
          keys: rig.approvals.keys,
          store: store ?? rig.approvals.enrollment,
          client: OidcEnrollmentClient(proof: const FakeDeviceProof(), baseUrl: 'http://oidc.test'),
        );

  final _gate = Completer<void>();
  void release() => _gate.complete();

  /// The state is known from the store at once; what follows (the recovery code, from the network) is slow.
  @override
  Future<void> refresh() async {
    await super.refresh();
    if (!_gate.isCompleted) await _gate.future;
  }
}

void main() {
  // T-292: before, such a file was deleted without a word and the app asked for a new enrollment.
  group('saved data that is not read', () {
    late _Unread data;
    late _MinimumBuilds builds;

    Future<void> pump(WidgetTester tester, [UnreadableStorage? why = const DamagedStorage()]) async {
      data = _Unread(why);
      builds = _MinimumBuilds();
      final rig = ShellRig(enrolled: false);
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final monitor = MinimumBuildMonitor(store: builds)..observe('1');
      builds.written.clear();
      final lock = LockController(
          authenticator: FakeAuthenticator(),
          store: MemoryLockStore(),
          updates: UpdateGuard(monitor: monitor));
      addTearDown(lock.dispose);
      final parts = await appParts();
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: lock,
        codes: parts.codes,
        approvals: rig.approvalsWith(data),
        settings: rig.settings.services,
        shell: rig.shell,
        savedData: data,
      )));
      await tester.pumpAndSettle();
    }

    Future<void> confirm(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('discard-data')));
      await tester.pumpAndSettle();
      expect(find.textContaining('24 hours'), findsOneWidget);
      expect(find.textContaining('PIN of this app, if there are any, stay'), findsOneWidget);
      expect(find.textContaining('Erase everything on this phone'), findsOneWidget);
      expect(find.textContaining('may still be good'), data.why is ClosedStorage ? findsOneWidget : findsNothing);
      await tester.tap(find.byKey(const Key('confirm-discard-data')));
      await tester.pumpAndSettle();
    }

    testWidgets('because another program holds it: only trying again is offered', (tester) async {
      await pump(tester, null);
      expect(find.text('Could not read this device'), findsOneWidget);
      expect(find.byKey(const Key('discard-data')), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('because Windows does not open it now: not called damaged, with what to try, and a way on that says what is lost', (tester) async {
      await pump(tester, const ClosedStorage());
      expect(find.text('Windows cannot open the saved data now'), findsOneWidget);
      expect(find.textContaining('company network'), findsOneWidget);
      expect(find.textContaining('damaged'), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(data.discards, 0);
      await confirm(tester);
      expect(data.discards, 1);
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('because it is damaged: told, and kept while the user tries again or says "not now"', (tester) async {
      await pump(tester);
      expect(find.text('The saved data on this device is damaged'), findsOneWidget);
      expect(find.textContaining('Nothing was deleted'), findsOneWidget);
      expect(find.byType(EnrollmentScreen), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('discard-data')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(find.text('The saved data on this device is damaged'), findsOneWidget);
      expect(data.discards, 0);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('goes when the user says so: enrollment starts, and the lowest build is saved again', (tester) async {
      await pump(tester);
      await confirm(tester);
      expect(data.discards, 1);
      expect(builds.written, [1]);
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('that cannot be deleted is told, and the enrollment does not start', (tester) async {
      await pump(tester);
      data.failDiscard = true;
      await confirm(tester);
      expect(find.textContaining('could not be deleted'), findsOneWidget);
      expect(find.byType(EnrollmentScreen), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.textContaining('could not be deleted'), findsNothing);
      expect(find.textContaining('Restart the device and try again. If that does not help'), findsOneWidget);
      data.failDiscard = false;
      await confirm(tester);
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('AppGate', () {
    testWidgets(
        'a keystore that does not answer ends in a retry, not an endless spinner',
        (tester) async {
      final rig = ShellRig();
      final store = _HangingStore();
      await store.write(EnrollmentRecord(presenceKid: 'p-kid', presenceAttestation: 'p.p.s', 
          kid: 'dev-1',
          deviceToken: 'dev-token',
          activeAt: DateTime.utc(2020),
          attestation: 'att',
          recoveryCodeShown: true));
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final parts = await appParts();
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: parts.lock,
        codes: parts.codes,
        approvals: rig.approvalsWith(store),
        settings: rig.settings.services,
        shell: rig.shell,
        startupTimeout: const Duration(seconds: 3),
      )));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      expect(find.byType(ErrorState), findsOneWidget);
      expect(find.text('Still checking this device'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);

      // Trying again waits again, and an answer that arrives at last opens the app.
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      store.release();
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
        'slow work after the store was read (the network) is waited for, not blamed on storage',
        (tester) async {
      final rig = ShellRig();
      final enrollment = _SlowEnrollment(rig);
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final parts = await appParts();
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: parts.lock,
        codes: parts.codes,
        approvals: rig.approvals,
        settings: rig.settings.services,
        shell: rig.shell,
        enrollment: enrollment,
        startupTimeout: const Duration(seconds: 3),
      )));
      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(ErrorState), findsNothing);
      expect(find.byType(NavigationBar), findsOneWidget,
          reason: 'the app opens as soon as the state is known');
      enrollment.release();
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('start-up reads the stored enrollment once', (tester) async {
      final rig = ShellRig(enrolled: false);
      final store = _CountingReads();
      final parts = await appParts();
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: parts.lock,
        codes: parts.codes,
        approvals: rig.approvalsWith(store),
        settings: rig.settings.services,
        shell: rig.shell,
      )));
      await tester.pump();
      await tester.pump();
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      expect(store.reads, lessThanOrEqualTo(2),
          reason: 'the gate leaves reading to the controller; the enrollment '
              'screen refreshes once more');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the enrollment signs also while the lock is closed: it is not behind it', (tester) async {
      final rig = ShellRig(enrolled: false);
      final lock = LockController(
          authenticator: FakeAuthenticator(), store: MemoryLockStore());
      addTearDown(lock.dispose);
      final codes = await CodesRig.create(lock: lock);
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: lock,
        codes: codes.services,
        approvals: ApprovalServices(
            client: rig.approvals.client,
            keys: rig.settings.keys,
            enrollment: rig.settings.enrollment,
            gate: LockBiometricGate(lock),
            history: rig.approvals.history),
        settings: rig.settings.services,
        shell: rig.shell,
      )));
      await tester.pump();
      await tester.pump();
      final screen =
          tester.widget<EnrollmentScreen>(find.byType(EnrollmentScreen));
      expect(lock.isUnlocked, isFalse);
      await screen.controller!.keys.signApproval(utf8.encode('x'),
          promptTitle: 't', promptSubtitle: 's');
      expect(rig.settings.keys.prompts, hasLength(1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
        'a sign-out while the start-up refresh is still at the network is not a storage problem',
        (tester) async {
      final rig = ShellRig();
      final store = rig.settings.enrollment;
      final enrollment = _SlowEnrollment(rig, store: store);
      final parts = await appParts();
      await tester.pumpWidget(MaterialApp(
          home: AppGate(
        config: AppConfig.resolve(''),
        lock: parts.lock,
        codes: parts.codes,
        approvals: rig.approvalsWith(store),
        settings: rig.settings.services,
        shell: rig.shell,
        enrollment: enrollment,
      )));
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      await store.clear();
      enrollment.release();
      await tester.pump();
      await tester.pump();
      expect(find.byType(ErrorState), findsNothing);
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
        'a new shell shows the tab the controller is on, and polls for it',
        (tester) async {
      final rig = ShellRig();
      rig.shell.select(AppTab.history);
      await rig.pump(tester);
      expect(find.byType(HistoryScreen), findsOneWidget);
      expect(rig.shell.approvalsActive.value, isFalse);
      await rig.dispose(tester);
    });
  });

  group('the Approvals badge when the connection fails', () {
    testWidgets('keeps the last known count, dropping requests that expired',
        (tester) async {
      final request =
          Map<String, Object?>.from(firstVector()['request'] as Map);
      final expiresAt = request['expiry'] as int?;
      var online = true;
      var nowSeconds = 1792425620;
      final settings = SettingsRig();
      final approvals = ApprovalServices(
        client: ApprovalClient(proof: const FakeDeviceProof(), 
            baseUrl: 'http://oidc.test',
            client: MockClient((req) async {
              if (!online) throw http.ClientException('network is unreachable');
              if (req.url.path == '/devices/requests') {
                return http.Response(
                    jsonEncode({
                      'requests': [request]
                    }),
                    200);
              }
              return http.Response('{"error":"not_found"}', 404);
            })),
        keys: settings.keys,
        enrollment: settings.enrollment,
        gate: settings.gate,
        history: MemoryHistoryStore(),
        clock: () =>
            DateTime.fromMillisecondsSinceEpoch(nowSeconds * 1000, isUtc: true),
      );
      final counts = <int>[];
      await tester.pumpWidget(MaterialApp(
          home: PendingScreen(
              services: approvals,
              pollEvery: const Duration(seconds: 5),
              onCount: counts.add)));
      await tester.pump();
      await tester.pump();
      expect(counts, [1]);

      online = false;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(counts.last, 1, reason: 'offline: the last known state stands');
      expect(find.byKey(const Key('pending-stale')), findsOneWidget,
          reason: 'a banner over the list that is still shown');

      // The request expires while offline: it is no longer counted.
      expect(expiresAt, isNotNull);
      nowSeconds = expiresAt! + 1;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(counts.last, 0);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
