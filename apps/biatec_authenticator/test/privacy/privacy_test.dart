import 'dart:async';
import 'dart:io';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_services.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/enrollment_screen.dart';
import 'package:biatec_authenticator/keys/device_key_store.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/privacy/phone_eraser.dart';
import 'package:biatec_authenticator/privacy/privacy_screen.dart';
import 'package:biatec_authenticator/privacy/privacy_texts.dart';
import 'package:biatec_authenticator/privacy/storage_inventory.dart';
import 'package:biatec_authenticator/security/biometric_policy.dart';
import 'package:biatec_authenticator/security/pin_prompt.dart';
import 'package:biatec_authenticator/security/windows_secure_storage.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:biatec_authenticator/totp/vault/vault_storage.dart';
import 'package:biatec_authenticator/channel/stay_connected.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../channel/stay_connected_test.dart' show FakeStayConnected;
import '../codes/support.dart';
import '../lock/support.dart' show MemoryLockStore;
import '../push/support.dart' show FakeNotifier;
import '../security/fake_proof.dart';
import '../settings/support.dart' show FakeGate;
import '../shell/app_shell_test.dart' show ShellRig;
import '../totp/vault/support.dart' show account;

class Order {
  final calls = <String>[];
}

class RecordingWipe implements SecureWipe {
  RecordingWipe(this.order, {this.fail = false});
  final Order order;
  bool fail;
  void Function()? onWiped;

  @override
  Future<void> deleteAll() async {
    order.calls.add('secure');
    if (fail) throw StateError('keychain locked');
    onWiped?.call();
  }
}

class RecordingEnrollment extends MemoryEnrollmentStore {
  RecordingEnrollment(this.order);
  final Order order;
  Object? unreadable;

  @override
  Future<String?> readAlias() async {
    if (unreadable case final e?) throw e;
    return super.readAlias();
  }

  @override
  Future<void> clear() async {
    order.calls.add('enrollment');
    await super.clear();
  }
}

class RecordingDeviceKeys implements DeviceKeyStore {
  @override
  Future<KeyStoreStatus> status() async => KeyStoreStatus.ready;

  RecordingDeviceKeys(this.order, {this.fail = false});
  final Order order;
  bool fail;
  final deleted = <String>[];
  int keysDeleted = 0;

  /// A Windows computer that uses the app's PIN: called when the PIN goes with the keys.
  void Function()? losesLock;

  @override
  Future<void> deleteKeys({bool keepLock = false}) async {
    order.calls.add('device-key');
    if (!keepLock) losesLock?.call();
    if (fail) throw StateError('keystore unavailable');
    keysDeleted++;
  }

  /// The single key of an install from before the two keys.
  @override
  Future<void> deleteLegacyKey(String alias) async => deleted.add(alias);

  @override
  Future<DeviceKeys> generateKeys() => throw UnimplementedError();

  @override
  Future<DeviceKey> generatePresenceKey() => throw UnimplementedError();

  @override
  Future<DeviceKey?> loadLegacy(String alias) async => null;

  @override
  Future<Uint8List> signLegacy(String alias, Uint8List data) =>
      throw UnimplementedError();

  @override
  Future<DeviceKey?> loadApproval() async => null;

  @override
  Future<DeviceKey?> loadPresence() async => null;

  @override
  Future<KeysState> keysState() async => KeysState.missing;

  @override
  Future<Uint8List> signPresence(Uint8List data) =>
      throw UnimplementedError();

  @override
  Future<Uint8List> signApproval(Uint8List data,
          {required String promptTitle, required String promptSubtitle}) =>
      throw UnimplementedError();
}

class Rig {
  Rig._(this.codes, this.order, this.enrollment, this.deviceKeys, this.wipe);

  static Future<Rig> create(
      {bool failKeys = false, bool failSecure = false, LockController? lock}) async {
    final codes = await CodesRig.create(lock: lock);
    final order = Order();
    final enrollment = RecordingEnrollment(order);
    await enrollment.writeAlias('device-alias');
    await enrollment.write(EnrollmentRecord(presenceKid: 'p-kid', presenceAttestation: 'p.p.s', 
        kid: 'device-alias',
        deviceToken: 't',
        activeAt: DateTime.utc(2020),
        attestation: 'a'));
    return Rig._(
        codes,
        order,
        enrollment,
        RecordingDeviceKeys(order, fail: failKeys),
        RecordingWipe(order, fail: failSecure));
  }

  final CodesRig codes;
  final Order order;
  final RecordingEnrollment enrollment;
  final RecordingDeviceKeys deviceKeys;
  final RecordingWipe wipe;
  final stay = FakeStayConnected();
  late final stayConnected = StayConnectedController(
      platform: stay, enrollment: ObservableEnrollmentStore(enrollment));
  final notifier = FakeNotifier();

  /// What must outlive an erase; fails while [failRestore].
  bool failRestore = false;
  int restored = 0;

  PhoneEraser get eraser => eraserWith(const Duration(seconds: 15));

  PhoneEraser eraserWith(Duration stepTimeout) => PhoneEraser(
        stepTimeout: stepTimeout,
        afterWipe: () async {
          if (failRestore) throw StateError('the storage is busy');
          restored++;
        },
        lock: codes.lock,
        vaultKeys: codes.keys,
        vaultStorage: codes.storage,
        vaultVersions: codes.versions,
        deviceKeys: deviceKeys,
        enrollment: enrollment,
        secure: wipe,
        backupFiles: codes.files,
        forgetStayConnected: stayConnected.forget,
        clearNotifications: notifier.cancelAll,
      );
}

Future<void> pumpScreen(WidgetTester tester, Widget screen,
    {bool dark = false,
    double text = 1,
    Size size = const Size(360, 4800)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(MaterialApp(
      theme: buildTheme(dark ? Brightness.dark : Brightness.light),
      home: screen));
  await tester.pumpAndSettle();
}

/// The Erase button is at the end of a long list, which builds its rows as they scroll into view.
Future<void> tapErase(WidgetTester tester) async {
  await tester.dragUntilVisible(find.byKey(const Key('erase-everything')),
      find.byKey(const Key('privacy-list')), const Offset(0, -300));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('erase-everything')));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('what the app stores is all listed', () {
    test('every storage key in the source is named in the inventory', () {
      final listed = {
        for (final i in storedOnPhone) ...i.keys,
      };
      final found = <String, String>{};
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))) {
        final path = f.path.replaceAll('\\', '/');
        if (path.contains('lib/privacy/')) continue;
        for (final m in RegExp(r"'(biatec\.[A-Za-z0-9.]+)'")
            .allMatches(f.readAsStringSync())) {
          found[m.group(1)!] = path;
        }
      }
      expect(found, isNotEmpty);
      for (final e in found.entries) {
        expect(listed, contains(e.key),
            reason:
                '${e.key} (in ${e.value}) is stored but the Privacy screen does not say so: add it to lib/privacy/storage_inventory.dart');
      }
    });

    test('and every listed key is really used', () {
      final source = [
        for (final f in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) =>
                f.path.endsWith('.dart') &&
                !f.path.replaceAll('\\', '/').contains('lib/privacy/')))
          f.readAsStringSync()
      ].join('\n');
      for (final i in storedOnPhone) {
        for (final k in i.keys) {
          expect(source, contains("'$k'"), reason: '$k is listed but not used');
        }
      }
    });

    test('nothing stored is in a file other than the vault file', () {
      final source = File('lib/codes/codes_services.dart').readAsStringSync();
      expect(source, contains('biatec_vault.bin'));
    });
  });

  // T-290 (issue #511): one text for Android, iOS and Windows, in both languages.
  test('the texts say nothing that is untrue on one of the platforms', () {
    for (final (locale, hardware, computer) in [
      (const Locale('en'), 'never leaves', 'Windows'),
      (const Locale('sk'), 'nikdy neopustí', 'Windows'),
    ]) {
      final t = PrivacyTexts.of(locale);
      // Android 9 and 10 encrypt with a key in memory that a hardware key protects.
      expect(t.text('accounts.text'), isNot(contains(hardware)));
      expect(t.text('deviceKey.text'), allOf(contains(computer), contains('TPM')));
      expect(t.text('incompleteBody', {'failed': 'x'}), contains(computer));
      expect(t.text('refusedBody'), contains('PIN'));
    }
  });

  group('the Privacy screen', () {
    testWidgets('says what is stored, sent and never collected',
        (tester) async {
      await pumpScreen(tester, const PrivacyScreen());
      for (final i in [
        ...storedOnPhone,
        ...sentToBiatec,
        ...sentToPushService
      ]) {
        expect(find.text(i.title), findsOneWidget, reason: i.title);
      }
      for (final key in neverCollected) {
        final t = PrivacyTexts.en.text(key);
        expect(find.text(t), findsOneWidget, reason: t);
      }
      expect(find.text('Stored on this phone'), findsOneWidget);
      // Kept natively (StayConnectedPrefs), so no storage key names it.
      expect(find.textContaining('“Stay connected for approvals” choice'), findsOneWidget);
      expect(find.textContaining('the app cannot find or delete it'), findsOneWidget, reason: 'a backup file that was saved elsewhere');
      expect(find.text('Sent to Biatec OIDC'), findsOneWidget);
      expect(find.byKey(const Key('erase-everything')), findsNothing,
          reason: 'no eraser, no button');
    });

    for (final dark in [false, true]) {
      testWidgets('holds at 3x text, ${dark ? 'dark' : 'light'}',
          (tester) async {
        final semantics = tester.ensureSemantics();
        final rig = await Rig.create();
        await pumpScreen(tester, PrivacyScreen(eraser: rig.eraser),
            dark: dark, text: 3, size: const Size(320, 9000));
        expect(tester.takeException(), isNull);
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        semantics.dispose();
      });
    }
  });

  group('erase everything', () {
    test('needs a fresh biometric, and a refusal removes nothing', () async {
      final rig = await Rig.create();
      await rig.codes.addAccount(account(seed: 1));
      rig.codes.auth.outcome = BiometricOutcome.failed;
      expect(await rig.eraser.erase(), isNull);
      expect(rig.order.calls, isEmpty);
      expect(rig.codes.storage.bytes, isNotNull);
      expect(await rig.enrollment.read(), isNotNull);
      expect(rig.codes.auth.reasons.last, 'Erase everything on this phone');
    });

    test('is refused while the app is locked', () async {
      final rig = await Rig.create();
      rig.codes.lock.lock();
      expect(await rig.eraser.erase(), isNull);
      expect(rig.order.calls, isEmpty);
    });

    test(
        'removes the accounts, the keys, the device key, the saved data and the enrollment',
        () async {
      final rig = await Rig.create();
      await rig.codes.addAccount(account(seed: 1));
      var cleared = 0;
      rig.codes.lock.addLockListener(() => cleared++);
      final result = await rig.eraser.erase();
      expect(result, isNotNull);
      expect(result!.complete, isTrue);
      expect(rig.codes.storage.bytes, isNull, reason: 'the vault file');
      expect(rig.codes.keys.sessionsEnded, greaterThan(0));
      expect(rig.deviceKeys.deleted, ['device-alias']);
      expect(rig.order.calls, contains('secure'));
      expect(await rig.enrollment.read(), isNull);
      expect(await rig.enrollment.readAlias(), isNull);
      expect(cleared, greaterThan(0), reason: 'the codes leave memory');
    });

    test(
        'the enrollment goes last, so the app moves on only when the rest is gone',
        () async {
      final rig = await Rig.create();
      await rig.eraser.erase();
      expect(rig.order.calls, ['device-key', 'secure', 'enrollment']);
    });

    test(
        'a failure in the first steps leaves the alias and the enrollment, so it can be tried again',
        () async {
      final rig = await Rig.create(failKeys: true);
      final result = await rig.eraser.erase();
      expect(result!.complete, isFalse);
      expect(result.failed, ['The device key']);
      expect(rig.codes.storage.bytes, isNull,
          reason: 'the steps that could run did');
      expect(rig.order.calls, ['device-key'],
          reason: 'nothing after the failure ran');
      expect(await rig.enrollment.readAlias(), 'device-alias');
      expect(await rig.enrollment.read(), isNotNull,
          reason: 'not signed out with a key on the phone');
      for (final f in result.failed) {
        expect(f, isNot(contains('keystore')), reason: 'no platform text');
      }
    });

    test('a failure of the storage wipe is told, and can be tried again', () async {
      final rig = await Rig.create(failSecure: true);
      final result = await rig.eraser.erase();
      expect(result!.failed, ['Settings, history and saved data']);
      expect(rig.order.calls, isNot(contains('enrollment')),
          reason: 'the enrollment screen would not say it');
      rig.wipe.fail = false;
      expect((await rig.eraser.erase())!.complete, isTrue);
      expect(await rig.enrollment.read(), isNull);
    });

    test('also removes the backup copies, the "Stay connected" choice, the notifications and what the lock keeps', () async {
      final rig = await Rig.create();
      await rig.stayConnected.load();
      await rig.stayConnected.setEnabled(true);
      rig.stay.batteryOffered = true;
      expect(rig.stay.running, isTrue);
      expect((await rig.eraser.erase())!.complete, isTrue);
      expect(rig.stay.running, isFalse);
      expect(rig.stay.enabled, isFalse);
      expect(rig.stay.batteryOffered, isFalse);
      expect(rig.stayConnected.enabled, isFalse);
      expect(rig.codes.files.deleted, contains(null));
      expect(rig.notifier.cancelled, ['all']);
      expect(rig.codes.auth.forgotten, 1);
    });

    const lockStep = 'What the app lock keeps: the sign that tells when fingerprints or faces change, or the PIN of this app';
    final failures = <String, (void Function(Rig), void Function(Rig))>{
      'Copies of backup files': (
        (r) => r.codes.files.failDelete = true,
        (r) => r.codes.files.failDelete = false
      ),
      'The “Stay connected for approvals” choice': (
        (r) => r.stay.failForget = true,
        (r) => r.stay.failForget = false
      ),
      'The two-factor accounts': (
        (r) => r.codes.storage.failDeletes = true,
        (r) => r.codes.storage.failDeletes = false
      ),
      'The device key': (
        (r) => r.deviceKeys.fail = true,
        (r) => r.deviceKeys.fail = false
      ),
      'Settings, history and saved data': (
        (r) => r.wipe.fail = true,
        (r) => r.wipe.fail = false
      ),
      lockStep: (
        (r) => r.codes.auth.failForget = true,
        (r) => r.codes.auth.failForget = false
      ),
    };
    for (final MapEntry(key: name, value: (on, off)) in failures.entries) {
      test('told when it fails, and done by the next try: $name', () async {
        final rig = await Rig.create();
        // As on a Windows computer that opens with the app's PIN: without it there is nothing to unlock with.
        void loseLock() =>
            rig.codes.auth.statusResult = BiometricStatus.noneEnrolled;
        rig.deviceKeys.losesLock = loseLock;
        rig.codes.auth.onForget = loseLock;
        await rig.codes.addAccount(account(seed: 1));
        await rig.stayConnected.load();
        on(rig);
        final eraser = rig.eraser;
        expect((await eraser.erase())!.failed, [name]);
        expect(await rig.enrollment.read(), isNotNull);
        expect(rig.codes.auth.forgotten, 0,
            reason: 'what opens the app stays until the rest is gone');
        expect(rig.order.calls.contains('secure'),
            name == lockStep || name == 'Settings, history and saved data');
        // Closed and opened again: the user gets back to the erase.
        rig.codes.lock.lock();
        await rig.codes.lock.unlock();
        expect(rig.codes.lock.isUnlocked, isTrue);
        if (name != 'The two-factor accounts') {
          expect(await rig.codes.vault.list(), isEmpty,
              reason: 'accounts that were erased are not "damaged"');
        }
        off(rig);
        expect((await eraser.erase())!.complete, isTrue);
        expect(rig.codes.auth.forgotten, 1);
        expect(await rig.enrollment.read(), isNull);
        expect(rig.codes.storage.bytes, isNull);
      });
    }

    // T-292: on Windows, where the storage is one file.
    for (final why in <UnreadableStorage>[const DamagedStorage(), const ClosedStorage()]) {
      test('a storage that became unreadable while the app runs ($why) is wiped too, and the rest keeps its order', () async {
        final rig = await Rig.create();
        rig.codes.auth.onForget = () => rig.order.calls.add('lock');
        await rig.codes.addAccount(account(seed: 1));
        rig.enrollment.unreadable = why;
        rig.codes.versions.afterWrite = () => throw why;
        rig.wipe.onWiped = () {
          rig.enrollment.unreadable = null;
          rig.codes.versions.afterWrite = null;
        };
        // A wipe that fails is still told, and what opens the app stays.
        rig.wipe.fail = true;
        final eraser = rig.eraser;
        expect((await eraser.erase())!.failed, ['Settings, history and saved data']);
        expect(rig.codes.auth.forgotten, 0);
        expect(rig.codes.storage.bytes, isNull);
        rig.wipe.fail = false;
        rig.order.calls.clear();
        expect((await eraser.erase())!.complete, isTrue);
        expect(rig.order.calls, ['device-key', 'secure', 'lock', 'enrollment']);
      });
    }

    test('a storage that only fails (held by another program) is not passed over: the steps are told, nothing is wiped', () async {
      final rig = await Rig.create();
      rig.enrollment.unreadable = StateError('busy');
      rig.codes.versions.afterWrite = () => throw StateError('busy');
      expect((await rig.eraser.erase())!.failed, ['The two-factor accounts', 'The device key']);
      expect(rig.order.calls, ['device-key']);
      expect(rig.codes.auth.forgotten, 0);
    });

    test('the lock goes after the storage that holds the enrollment, and before the app moves on', () async {
      final rig = await Rig.create();
      rig.codes.auth.onForget = () => rig.order.calls.add('lock');
      await rig.eraser.erase();
      expect(rig.order.calls, ['device-key', 'secure', 'lock', 'enrollment']);
    });

    test('a lock that went although its step failed does not stop the next try', () async {
      final rig = await Rig.create();
      rig.codes.auth.onForget = () {
        rig.codes.auth.statusResult = BiometricStatus.noneEnrolled;
        rig.codes.auth.outcome = BiometricOutcome.noneEnrolled;
        throw StateError('the answer came too late');
      };
      final eraser = rig.eraser;
      expect((await eraser.erase())!.failed, [lockStep]);
      rig.codes.auth.onForget = null;
      expect((await eraser.erase())!.complete, isTrue);
      expect(await rig.enrollment.read(), isNull);
      expect(await eraser.erase(), isNull,
          reason: 'what is enrolled next is protected by the biometric again');
    });

    test('a repeated erase asks for the biometric again while the phone can ask', () async {
      final rig = await Rig.create();
      rig.codes.auth.failForget = true;
      final eraser = rig.eraser;
      expect((await eraser.erase())!.failed, [lockStep]);
      final asked = rig.codes.auth.prompts;
      expect(asked, isPositive);
      rig.codes.auth.failForget = false;
      rig.codes.auth.outcome = BiometricOutcome.cancelled;
      expect(await eraser.erase(), isNull);
      expect(rig.codes.auth.prompts, asked + 1);
      expect(rig.codes.auth.forgotten, 0);
      expect(await rig.enrollment.read(), isNotNull);
      rig.codes.auth.outcome = BiometricOutcome.success;
      expect((await eraser.erase())!.complete, isTrue);
      expect(rig.codes.auth.prompts, asked + 2);
    });

    for (final gone in [BiometricStatus.noneEnrolled, BiometricStatus.noHardware]) {
      test('without anything to ask with ($gone), the biometric is skipped only after the storage was wiped', () async {
        final rig = await Rig.create();
        void lose() {
          rig.codes.auth.statusResult = gone;
          rig.codes.auth.outcome = BiometricOutcome.noneEnrolled;
        }

        // Before that, everything it protects may still be there.
        rig.wipe.fail = true;
        final eraser = rig.eraser;
        expect((await eraser.erase())!.failed, ['Settings, history and saved data']);
        lose();
        expect(await eraser.erase(), isNull);
        expect(await rig.enrollment.read(), isNotNull);

        rig.codes.auth
          ..statusResult = BiometricStatus.available
          ..outcome = BiometricOutcome.success
          ..failForget = true;
        rig.wipe.fail = false;
        expect((await eraser.erase())!.failed, [lockStep]);
        lose();
        rig.codes.auth.failForget = false;
        expect((await eraser.erase())!.complete, isTrue);
        expect(await rig.enrollment.read(), isNull);
      });
    }

    group('the PIN of the app is gone and Windows Hello answers only "unavailable" (switched off by a policy)', () {
      const channel = MethodChannel('io.biatec.authenticator/biometric');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      tearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        pinPromptHandler = null;
      });

      /// The native side: [pin] says whether what opens the app is a PIN; [forgetting] holds the answer of `forget` back.
      Future<(Rig, List<String>)> start({required bool pin, Completer<void>? forgetting, bool fails = false}) async {
        var there = true;
        final calls = <String>[];
        pinPromptHandler = ({required create, required reason}) async => '246810';
        messenger.setMockMethodCallHandler(channel, (c) async {
          calls.add(c.method);
          final asked = there || !pin;
          switch (c.method) {
            case 'status':
              return there ? 'available' : 'unavailable';
            case 'authenticate' when !asked || !there:
              return 'unavailable';
            case 'authenticate' when pin && (c.arguments as Map)['pin'] == null:
              return 'pin_required';
            case 'authenticate':
              return 'success';
            case 'forget':
              there = false;
              await forgetting?.future;
              if (fails) throw PlatformException(code: 'key_failed');
          }
          return null;
        });
        final auth = PlatformBiometricAuthenticator();
        final lock = LockController(authenticator: auth, store: MemoryLockStore());
        addTearDown(lock.dispose);
        await lock.unlock();
        final rig = await Rig.create(lock: lock);
        return (rig, calls);
      }

      test('the next try goes on, also when the PIN went after the step was given up', () async {
        final late = Completer<void>();
        final (rig, _) = await start(pin: true, forgetting: late);
        final eraser = rig.eraserWith(const Duration(milliseconds: 100));
        expect((await eraser.erase())!.failed, [lockStep]);
        expect(await rig.enrollment.read(), isNotNull);
        // Not yet known to be gone: it is asked for.
        expect(await eraser.erase(), isNull);
        late.complete();
        await pumpEventQueue();
        expect((await eraser.erase())!.complete, isTrue);
        expect(await rig.enrollment.read(), isNull);
      });

      // T-292.
      test('where Windows Hello can be used, it is asked for, and a success ends "the PIN is gone"', () async {
        final late = Completer<void>();
        final (rig, _) = await start(pin: true, forgetting: late);
        final eraser = rig.eraserWith(const Duration(milliseconds: 100));
        expect((await eraser.erase())!.failed, [lockStep]);
        late.complete();
        await pumpEventQueue();
        final auth = rig.codes.lock.authenticator;
        expect(auth.pinForgotten, isTrue);

        var status = 'available', hello = 'cancelled';
        messenger.setMockMethodCallHandler(channel, (c) async => switch (c.method) {
              'status' => status,
              'authenticate' => hello,
              'forget' => throw PlatformException(code: 'key_failed'),
              _ => null,
            });
        expect(await eraser.erase(), isNull);
        expect(auth.pinForgotten, isTrue);
        hello = 'success';
        expect((await eraser.erase())!.failed, [lockStep]);
        expect(auth.pinForgotten, isFalse);
        status = hello = 'unavailable';
        expect(await eraser.erase(), isNull);
        expect(await rig.enrollment.read(), isNotNull);
      });

      test('without a wipe that succeeded, a PIN that is gone opens nothing', () async {
        final (rig, _) = await start(pin: true);
        rig.wipe.fail = true;
        final eraser = rig.eraser;
        expect((await eraser.erase())!.failed, ['Settings, history and saved data']);
        final auth = rig.codes.lock.authenticator;
        await auth.forget();
        expect(auth.pinForgotten, isTrue);
        expect(await auth.status(), BiometricStatus.unavailable);
        rig.wipe.fail = false;
        rig.order.calls.clear();
        expect(await eraser.erase(), isNull);
        expect(rig.order.calls, isEmpty);
        expect(await rig.enrollment.read(), isNotNull);
      });

      test('a phone that says "unavailable" is busy or locked out: it is never skipped', () async {
        final late = Completer<void>();
        final (rig, calls) = await start(pin: false, forgetting: late);
        final eraser = rig.eraserWith(const Duration(milliseconds: 100));
        expect((await eraser.erase())!.failed, [lockStep]);
        late.complete();
        await pumpEventQueue();
        calls.clear();
        expect(await eraser.erase(), isNull);
        expect(calls, isNot(contains('forget')));
        expect(await rig.enrollment.read(), isNotNull);
      });

      test('a PIN that could not be deleted is not taken as gone, and a new one is asked for again', () async {
        final (rig, _) = await start(pin: true, fails: true);
        expect((await rig.eraser.erase())!.failed, [lockStep]);
        expect(rig.codes.lock.authenticator.pinForgotten, isFalse);

        final (other, _) = await start(pin: true);
        expect((await other.eraser.erase())!.complete, isTrue);
        final auth = other.codes.lock.authenticator;
        expect(auth.pinForgotten, isTrue);
        messenger.setMockMethodCallHandler(channel, (c) async => 'success');
        await auth.authenticate('Unlock');
        expect(auth.pinForgotten, isFalse);
      });
    });

    test('what must outlive an erase is back also when a later step fails', () async {
      final rig = await Rig.create();
      rig.codes.auth.failForget = true;
      final eraser = rig.eraser;
      expect((await eraser.erase())!.failed, [lockStep]);
      expect(rig.restored, 1);
      // Not written back when the storage was not wiped: it is still there.
      final other = await Rig.create();
      other.wipe.fail = true;
      await other.eraser.erase();
      expect(other.restored, 0);
    });

    test('when it cannot be put back, that is told and what opens the app stays', () async {
      final rig = await Rig.create();
      rig.failRestore = true;
      final eraser = rig.eraser;
      expect((await eraser.erase())!.failed, hasLength(1));
      expect(rig.codes.auth.forgotten, 0);
      expect(await rig.enrollment.read(), isNotNull);
      rig.failRestore = false;
      expect((await eraser.erase())!.complete, isTrue);
      expect(rig.restored, 1);
    });

    test('the device keys of the app keep the lock when they are told to', () async {
      final keys = _KeepLock();
      final services = ApprovalServices(
          client: ApprovalClient(baseUrl: 'http://oidc.test', proof: const FakeDeviceProof()),
          keys: keys,
          enrollment: ObservableEnrollmentStore(MemoryEnrollmentStore()),
          gate: FakeGate(),
          history: MemoryHistoryStore());
      expect(services.keys, isNot(same(keys)), reason: 'the app reaches them through the gate');
      await services.keys.deleteKeys(keepLock: true);
      await services.keys.deleteKeys();
      expect(keys.kept, [true, false]);
    });

    test('the app gives the erase every one of these', () {
      final shell = File('lib/shell/app_shell.dart').readAsStringSync();
      for (final part in [
        'backupFiles: widget.codes.files',
        'forgetStayConnected: widget.stayConnected?.forget',
        'clearNotifications: widget.push?.notifier.cancelAll',
      ]) {
        expect(shell, contains(part));
      }
    });

    test('what must outlive an erase is put back after the wipe', () async {
      final rig = await Rig.create();
      var restored = 0;
      final eraser = PhoneEraser(
        lock: rig.codes.lock,
        vaultKeys: rig.codes.keys,
        vaultStorage: rig.codes.storage,
        vaultVersions: rig.codes.versions,
        deviceKeys: rig.deviceKeys,
        enrollment: rig.enrollment,
        secure: rig.wipe,
        backupFiles: rig.codes.files,
        afterWipe: () async {
          rig.order.calls.add('restore');
          restored++;
        },
      );
      await eraser.erase();
      expect(restored, 1);
      expect(
          rig.order.calls, ['device-key', 'secure', 'restore', 'enrollment']);
    });

    test('a hook that throws does not break the erase', () async {
      final rig = await Rig.create();
      rig.codes.lock.addLockListener(() => throw StateError('boom'));
      final result = await rig.eraser.erase();
      expect(result!.complete, isTrue);
    });

    test('a step that never answers is given up on, and the rest still runs',
        () async {
      final rig = await Rig.create();
      final hanging = PhoneEraser(
        lock: rig.codes.lock,
        vaultKeys: rig.codes.keys,
        vaultStorage: rig.codes.storage,
        vaultVersions: rig.codes.versions,
        deviceKeys: rig.deviceKeys,
        enrollment: rig.enrollment,
        secure: _Hangs(),
        backupFiles: rig.codes.files,
        stepTimeout: const Duration(milliseconds: 50),
      );
      final result = await hanging.erase();
      expect(result!.failed, ['Settings, history and saved data']);
      expect(await rig.enrollment.read(), isNotNull);
    });

    test('the vault file and its half-written copy are both removed', () async {
      final dir = await Directory.systemTemp.createTemp('erase');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/biatec_vault.bin')..writeAsStringSync('x');
      final temp = File('${file.path}.tmp')..writeAsStringSync('y');
      await FileVaultStorage(file).delete();
      expect(file.existsSync(), isFalse);
      expect(temp.existsSync(), isFalse);
      await FileVaultStorage(file).delete(); // nothing there is not an error
    });
  });

  group('the screen action', () {
    testWidgets('asks first, and keeping the data erases nothing',
        (tester) async {
      final rig = await Rig.create();
      await pumpScreen(tester, PrivacyScreen(eraser: rig.eraser));
      await tapErase(tester);
      await tester.pumpAndSettle();
      expect(find.text('Erase everything on this phone?'), findsOneWidget);
      expect(find.byKey(const Key('confirm-warning')), findsOneWidget);
      await tester.tap(find.byKey(const Key('keep-data')));
      await tester.pumpAndSettle();
      expect(rig.order.calls, isEmpty);
    });

    testWidgets(
        'confirming erases, a refused fingerprint says nothing was erased',
        (tester) async {
      final rig = await Rig.create();
      rig.codes.auth.outcome = BiometricOutcome.failed;
      await pumpScreen(tester, PrivacyScreen(eraser: rig.eraser));
      await tapErase(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-erase')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('erase-refused')), findsOneWidget);
      expect(rig.order.calls, isEmpty);

      rig.codes.auth.outcome = BiometricOutcome.success;
      await tapErase(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-erase')));
      await tester.pumpAndSettle();
      expect(rig.order.calls, contains('enrollment'));
    });

    testWidgets('a failed step is shown with what to do', (tester) async {
      final rig = await Rig.create(failKeys: true);
      await pumpScreen(tester, PrivacyScreen(eraser: rig.eraser));
      await tapErase(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-erase')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('erase-incomplete')), findsOneWidget);
      expect(find.textContaining('The device key'), findsWidgets);
      expect(find.textContaining('uninstalling the app also removes the rest; on an iPhone'), findsOneWidget);
    });
  });

  group('in the app', () {
    testWidgets(
        'Settings opens Privacy, and erasing takes the app back to enrollment',
        (tester) async {
      final semantics = tester.ensureSemantics();
      FlutterSecureStorage.setMockInitialValues({'biatec.theme': 'dark'});
      final rig = ShellRig();
      await rig.pump(tester, size: const Size(400, 3000));
      await tester.tap(find.descendant(
          of: find.byType(NavigationBar), matching: find.text('Settings')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('about-privacy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('about-privacy')));
      await tester.pumpAndSettle();
      expect(find.byType(PrivacyScreen), findsOneWidget);
      await tapErase(tester);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-erase')));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(await const FlutterSecureStorage().read(key: 'biatec.theme'), isNull);
      expect(find.byType(EnrollmentScreen), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      semantics.dispose();
      await rig.dispose(tester);
    });
  });
}

class _KeepLock extends RecordingDeviceKeys {
  _KeepLock() : super(Order());
  final kept = <bool>[];

  @override
  Future<void> deleteKeys({bool keepLock = false}) async => kept.add(keepLock);
}

class _Hangs implements SecureWipe {
  @override
  Future<void> deleteAll() => Completer<void>().future;
}
