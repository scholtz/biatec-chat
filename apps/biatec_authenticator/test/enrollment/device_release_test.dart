// T-281 (BCHAT-080): what happens to the device keys and the history when the phone's biometrics changed and the user goes on.
import 'dart:convert';

import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/enrollment/device_release.dart';
import 'package:biatec_authenticator/enrollment/enrollment_screen.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/security/secure_storage.dart';
import 'package:biatec_authenticator/shell/shell_controller.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../approvals/support.dart';
import '../lock/support.dart';
import '../shell/app_shell_test.dart' show ShellRig;
import '../totp/vault/support.dart' show account;

String attestation(String sub, {String iss = 'https://oidc.test'}) {
  String part(Object o) => base64Url.encode(utf8.encode(jsonEncode(o)));
  return '${part({'alg': 'ES256'})}.${part({'iss': iss, 'sub': sub})}.sig';
}

EnrollmentRecord enrolled(String kid, String? sub) => EnrollmentRecord(
    kid: kid,
    presenceKid: '$kid-p',
    presenceAttestation: 'p.p.s',
    deviceToken: 'token',
    activeAt: DateTime.utc(2020),
    attestation: sub == null ? 'not a token' : attestation(sub),
    recoveryCodeShown: true);

class _Keys extends SoftwareKeyStore {
  _Keys() : super(deviceTestKey());
  int deletes = 0;
  bool fail = false;

  @override
  Future<void> deleteKeys({bool keepLock = false}) async {
    if (fail) throw StateError('busy');
    deletes++;
  }
}

/// A phone with one decision in its history.
Future<void> decided() async {
  FlutterSecureStorage.setMockInitialValues({});
  await SecureHistoryStore().add(HistoryEntry(
      authReqId: 'r1',
      decision: 'approve',
      summary: 'Send 1 EUR',
      clientLabel: 'Shop',
      decidedAt: DateTime.utc(2026),
      receipt: const {}));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = deviceBoundStorage;
  late _Keys keys;
  late MemoryEnrollmentStore store;
  late DeviceRelease release;

  setUp(() async {
    await decided();
    keys = _Keys();
    store = MemoryEnrollmentStore();
    await store.write(enrolled('old', 'alice'));
    release = DeviceRelease(keys: keys, enrollment: store);
  });

  Future<String?> history() => storage.read(key: historyStorageKey);

  test('the device keys go, and the history is kept but not shown', () async {
    await release.release();
    expect(keys.deletes, 1);
    expect(await history(), isNotNull);
    expect(await SecureHistoryStore().read(), isEmpty);
    expect(await release.pending(enrolled('old', 'alice')), isTrue);
    expect(await storage.read(key: releasedStorageKey), isNot(contains('alice')),
        reason: 'a digest');
  });

  test('the same person who enrolls again has the history back', () async {
    await release.release();
    expect(await release.pending(enrolled('new', 'alice')), isFalse);
    expect((await SecureHistoryStore().read()).single.summary, 'Send 1 EUR');
    expect(await storage.read(key: releasedStorageKey), isNull);
  });

  test('anybody else, or somebody unknown, erases it', () async {
    for (final sub in ['mallory', null]) {
      await decided();
      await release.release();
      expect(await release.pending(enrolled('new', sub)), isFalse);
      expect(await history(), isNull, reason: '$sub');
    }
    // The same name at another service is somebody else.
    expect(
        DeviceRelease.ownerOf(enrolled('a', 'alice')) ==
            DeviceRelease.ownerOf(EnrollmentRecord(
                kid: 'a',
                activeAt: DateTime.utc(2020),
                deviceToken: 't',
                attestation: attestation('alice', iss: 'https://other.test'))),
        isFalse);
  });

  test('the note says when the user went on without keys', () async {
    final record = enrolled('old', 'alice');
    await release.release();
    await release.pending(record);
    expect(release.withoutKeys, isFalse);
    await release.release(withoutKeys: true);
    final next = DeviceRelease(keys: keys, enrollment: store);
    expect(await next.pending(record), isTrue);
    expect(next.withoutKeys, isTrue);
  });

  test('a failure is told, and leaves the history hidden', () async {
    keys.fail = true;
    await expectLater(release.release(), throwsStateError);
    expect(await SecureHistoryStore().read(), isEmpty);
    keys.fail = false;
    await release.release();
    expect(keys.deletes, 1);
  });

  test('a new enrollment on a phone nobody was enrolled on erases what is left',
      () async {
    await release.forgetHistory();
    expect(await history(), isNull);
  });

  group('in the app', () {
    /// An enrolled phone whose fingerprints changed while the app was closed.
    Future<(ShellRig, FakeAuthenticator, LockController)> changed(
        WidgetTester tester) async {
      final auth = FakeAuthenticator();
      final lock = LockController(authenticator: auth, store: MemoryLockStore());
      addTearDown(lock.dispose);
      final rig = ShellRig();
      auth.changed = true;
      await rig.pump(tester, lock: lock);
      await tester.pumpAndSettle();
      return (rig, auth, lock);
    }

    testWidgets('changed fingerprints are said before a prompt and before the history',
        (tester) async {
      final (rig, auth, _) = await changed(tester);
      expect(find.byKey(const Key('biometrics-changed')), findsOneWidget);
      expect(auth.prompts, 0);
      expect(find.byType(NavigationBar, skipOffstage: false), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('going on without a backup: the accounts that still open stay, and the phone is enrolled again when the user wants',
        (tester) async {
      final semantics = tester.ensureSemantics();
      final (rig, auth, lock) = await changed(tester);
      await rig.codes.addAccount(account(seed: 1));
      await tester.ensureVisible(find.byKey(const Key('continue-without-backup')));
      await tester.tap(find.byKey(const Key('continue-without-backup')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-continue')));
      await tester.pumpAndSettle();
      expect(lock.isUnlocked, isTrue);
      expect(auth.changed, isFalse);
      expect(await rig.codes.vault.list(), hasLength(1),
          reason: 'its key still works, so it is not given up');
      expect(find.byKey(const Key('enroll-again')), findsOneWidget);
      expect(spoken(tester), contains('Enroll this phone again'),
          reason: 'a screen reader finds it too');

      // On every tab, also after another lock.
      rig.shell.select(AppTab.codes);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('enroll-again')), findsOneWidget);

      await tester.tap(find.descendant(
          of: find.byKey(const Key('enroll-again')),
          matching: find.text('Enroll again')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-enroll-again')));
      await tester.pumpAndSettle();
      expect(find.byType(EnrollmentScreen), findsOneWidget);

      // Enrolled anew while the app is still open: settled at once.
      await rig.settings.enrollment.write(enrolled('new', 'alice'));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byKey(const Key('enroll-again')), findsNothing);
      expect(await storage.read(key: releasedStorageKey), isNull);
      semantics.dispose();
      await rig.dispose(tester);
    });

    testWidgets('after going on without keys the notice does not say that fingerprints changed',
        (tester) async {
      final auth = FakeAuthenticator()
        ..statusResult = BiometricStatus.unclear
        ..outcome = BiometricOutcome.unclear;
      var up = const Duration(hours: 5);
      final lock = LockController(
          authenticator: auth, store: MemoryLockStore(), steady: () => up);
      addTearDown(lock.dispose);
      final rig = ShellRig();
      await rig.pump(tester, lock: lock);
      await tester.pumpAndSettle();
      up = const Duration(minutes: 1);
      await lock.unlock();
      lock.goOnWithoutKeys();
      expect(await rig.codes.services.backup.continueWithoutBackup(), isTrue);
      auth
        ..statusResult = BiometricStatus.available
        ..outcome = BiometricOutcome.success;
      await lock.unlock();
      await tester.pumpAndSettle();
      await lock.unlock();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('enroll-again')), findsOneWidget);
      expect(find.textContaining('went on without the keys'), findsOneWidget);
      expect(find.textContaining('faces on this phone changed'), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('accounts whose key died are given up, and only then',
        (tester) async {
      final (rig, _, lock) = await changed(tester);
      await rig.codes.addAccount(account(seed: 1));
      rig.codes.keys.invalidated = true;
      await tester.ensureVisible(find.byKey(const Key('continue-without-backup')));
      await tester.tap(find.byKey(const Key('continue-without-backup')));
      await tester.pumpAndSettle();
      expect(await rig.codes.vault.list(), hasLength(1),
          reason: 'not before the confirmation');
      await tester.tap(find.byKey(const Key('confirm-continue')));
      await tester.pumpAndSettle();
      expect(lock.isUnlocked, isTrue);
      expect(await rig.codes.vault.list(), isEmpty);
      await rig.dispose(tester);
    });

    testWidgets('a refused fingerprint changes nothing and says so',
        (tester) async {
      final (rig, auth, lock) = await changed(tester);
      await rig.codes.addAccount(account(seed: 1));
      rig.codes.keys.invalidated = true;
      auth.outcome = BiometricOutcome.cancelled;
      await tester.ensureVisible(find.byKey(const Key('continue-without-backup')));
      await tester.tap(find.byKey(const Key('continue-without-backup')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-continue')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('continue-problem')), findsOneWidget);
      expect(lock.state, AppLockState.biometricsChanged);
      expect(await rig.codes.vault.list(), hasLength(1));
      expect(await storage.read(key: releasedStorageKey), isNull);
      await rig.dispose(tester);
    });
  });
}
