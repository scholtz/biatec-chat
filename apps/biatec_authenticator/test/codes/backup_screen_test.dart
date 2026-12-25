import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:biatec_authenticator/codes/backup_screen.dart';
import 'package:biatec_authenticator/codes/codes_controller.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_screens.dart';
import 'package:biatec_authenticator/totp/core/otp_account.dart';
import 'package:biatec_authenticator/totp/backup/backup_service.dart';

import 'package:biatec_authenticator/shell/app_lock_gate.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../totp/backup/backup_service_test.dart'
    show FakeFiles, cheapCodec, pass, serviceOf;
import '../totp/vault/support.dart' show account;
import 'support.dart';

Future<void> pumpScreen(WidgetTester tester, Widget home,
    {double text = 1, bool dark = false}) async {
  tester.view.physicalSize = const Size(400, 4400);
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(MaterialApp(
      theme: buildTheme(dark ? Brightness.dark : Brightness.light),
      home: home));
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// A list that takes one account and refuses the next.
class _StopsAfterOne extends CodesController {
  _StopsAfterOne(super.services);
  int _calls = 0;

  @override
  Future<CodeEntry> add(OtpAccount account) =>
      ++_calls > 1 ? Future.error(StateError('the vault is gone')) : super.add(account);
}

class BackupScreenParts {
  BackupScreenParts(this.service, this.controller);
  final BackupService service;
  final CodesController controller;
}

void main() {
  late CodesRig rig;
  late FakeFiles files;

  setUp(() async {
    rig = await CodesRig.create();
    files = FakeFiles();
  });

  BackupScreenParts parts() {
    final service = serviceOf(rig, files);
    return BackupScreenParts(service, CodesController(rig.services));
  }

  group('menu', () {
    for (final dark in [false, true]) {
      testWidgets('is readable at 3x text, dark=$dark', (tester) async {
        final p = parts();
        addTearDown(p.controller.dispose);
        await pumpScreen(
            tester, BackupScreen(service: p.service, controller: p.controller),
            text: 3, dark: dark);
        expect(find.byKey(const Key('backup-create')), findsOneWidget);
        expect(find.byKey(const Key('backup-restore')), findsOneWidget);
        expect(tester.takeException(), isNull);
        final handle = tester.ensureSemantics();
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        handle.dispose();
      });
    }
  });

  group('export screen', () {
    testWidgets('warns that the passphrase cannot be recovered',
        (tester) async {
      final p = parts();
      await pumpScreen(tester, ExportBackupScreen(service: p.service));
      expect(find.byKey(const Key('backup-warning')), findsOneWidget);
      expect(find.textContaining('cannot be recovered'), findsOneWidget);
    });

    testWidgets('the button waits for a good passphrase typed twice',
        (tester) async {
      final p = parts();
      await pumpScreen(tester, ExportBackupScreen(service: p.service));
      FilledButton button() =>
          tester.widget<FilledButton>(find.byKey(const Key('backup-make')));
      expect(button().onPressed, isNull);

      await tester.enterText(
          find.byKey(const Key('passphrase')), 'aaaaaaaaaaaa');
      await tester.pump();
      expect(find.byKey(const Key('passphrase-problem')), findsOneWidget);
      expect(button().onPressed, isNull);

      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.enterText(
          find.byKey(const Key('passphrase-confirm')), 'other');
      await tester.pump();
      expect(find.byKey(const Key('passphrase-mismatch')), findsOneWidget);
      // Said once, and the passphrase itself is judged on its own.
      expect(find.byKey(const Key('passphrase-problem')), findsNothing);
      expect(find.textContaining('not the same'), findsOneWidget);
      expect(find.textContaining('Strong'), findsOneWidget);
      expect(button().onPressed, isNull);

      await tester.enterText(find.byKey(const Key('passphrase-confirm')), pass);
      await tester.pump();
      expect(button().onPressed, isNotNull);
    });

    testWidgets('the passphrase is hidden until shown', (tester) async {
      final p = parts();
      await pumpScreen(tester, ExportBackupScreen(service: p.service));
      bool obscured() => tester
          .widget<TextField>(find.byKey(const Key('passphrase')))
          .obscureText;
      expect(obscured(), isTrue);
      await tester.tap(find.byKey(const Key('show-passphrase')));
      await tester.pump();
      expect(obscured(), isFalse);
    });

    testWidgets('makes the backup, shares it and clears the fields',
        (tester) async {
      await rig.addAccount(account(issuer: 'A', label: 'a', seed: 1));
      final p = parts();
      await pumpScreen(tester, ExportBackupScreen(service: p.service));
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.enterText(find.byKey(const Key('passphrase-confirm')), pass);
      await tester.pump();
      await tester.tap(find.byKey(const Key('backup-make')));
      await settle(tester);
      expect(find.byKey(const Key('backup-done')), findsOneWidget);
      expect(files.shared, hasLength(1));
      expect(
          tester
              .widget<TextField>(find.byKey(const Key('passphrase')))
              .controller!
              .text,
          isEmpty);
    });

    testWidgets('a refused fingerprint says that no backup was made',
        (tester) async {
      await rig.addAccount(account(seed: 1));
      rig.auth.outcome = BiometricOutcome.cancelled;
      final p = parts();
      await pumpScreen(tester, ExportBackupScreen(service: p.service));
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.enterText(find.byKey(const Key('passphrase-confirm')), pass);
      await tester.pump();
      await tester.tap(find.byKey(const Key('backup-make')));
      await settle(tester);
      expect(find.byKey(const Key('backup-problem')), findsOneWidget);
      expect(files.shared, isEmpty);
    });

    for (final dark in [false, true]) {
      testWidgets('fits at 3x text with a long warning, dark=$dark',
          (tester) async {
        final p = parts();
        await pumpScreen(tester, ExportBackupScreen(service: p.service),
            text: 3, dark: dark);
        await tester.enterText(find.byKey(const Key('passphrase')), pass);
        await tester.pump();
        expect(tester.takeException(), isNull);
        final handle = tester.ensureSemantics();
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        handle.dispose();
      });
    }
  });

  group('import screen', () {
    testWidgets('previews the accounts and adds them to the list',
        (tester) async {
      await rig.addAccount(account(issuer: 'A', label: 'a', seed: 1));
      files.next = await cheapCodec().encrypt([
        account(issuer: 'A', label: 'a', seed: 1),
        account(issuer: 'B', label: 'b', seed: 2),
      ], pass);
      final p = parts();
      addTearDown(p.controller.dispose);
      await p.controller.load();
      await pumpScreen(tester,
          ImportBackupScreen(service: p.service, controller: p.controller));
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.pump();
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      expect(find.byKey(const Key('restore-item-0')), findsOneWidget);
      expect(find.byKey(const Key('restore-duplicates')), findsOneWidget);
      await tester.tap(find.byKey(const Key('restore-apply')));
      await settle(tester);
      expect(find.byKey(const Key('restore-done')), findsOneWidget);
      expect(p.controller.entries.map((e) => e.info.issuer),
          containsAll(['A', 'B']));
      expect(p.controller.entries, hasLength(2));
    });

    testWidgets('a lock while the file is picked loses nothing: the preview waits, and what is there already is not added twice (BCHAT-081, #511)',
        (tester) async {
      await rig.addAccount(account(issuer: 'A', label: 'a', seed: 1));
      final bytes = await cheapCodec().encrypt([
        account(issuer: 'A', label: 'a', seed: 1),
        account(issuer: 'B', label: 'b', seed: 2),
      ], pass);
      final picked = Completer<Uint8List?>();
      files.waiting = picked;
      final p = parts();
      addTearDown(p.controller.dispose);
      await p.controller.load();
      await pumpScreen(
          tester,
          AppLockGate(
              lock: rig.lock,
              child: ImportBackupScreen(
                  service: p.service, controller: p.controller)));
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.pump();
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      rig.auth.outcome = BiometricOutcome.cancelled;
      rig.lock.lock();
      picked.complete(bytes);
      await settle(tester);
      expect(find.byKey(const Key('lock-screen')), findsOneWidget);
      expect(find.text('B'), findsNothing);
      rig.auth.outcome = BiometricOutcome.success;
      await tester.tap(find.byKey(const Key('unlock')));
      await settle(tester);
      expect(find.byKey(const Key('restore-item-0')), findsOneWidget);
      expect(find.byKey(const Key('restore-item-1')), findsNothing,
          reason: 'A is in the list, which was read again');
      await tester.tap(find.byKey(const Key('restore-apply')));
      await settle(tester);
      expect(find.byKey(const Key('restore-done')), findsOneWidget);
      expect(await rig.vault.list(), hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('when adding stops half way, the title does not say that nothing was added', (tester) async {
      files.next = await cheapCodec().encrypt([
        account(issuer: 'A', label: 'a', seed: 1),
        account(issuer: 'B', label: 'b', seed: 2),
      ], pass);
      final p = parts();
      final controller = _StopsAfterOne(rig.services);
      addTearDown(controller.dispose);
      await controller.load();
      await pumpScreen(tester, ImportBackupScreen(service: p.service, controller: controller));
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.pump();
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('restore-apply')));
      await settle(tester);
      expect(controller.entries, hasLength(1));
      expect(find.text('Not every account was added'), findsOneWidget);
      expect(find.text('Nothing was added'), findsNothing);
    });

    testWidgets('a wrong passphrase gives one generic message', (tester) async {
      files.next = await cheapCodec().encrypt([account(seed: 1)], pass);
      final p = parts();
      addTearDown(p.controller.dispose);
      await pumpScreen(tester,
          ImportBackupScreen(service: p.service, controller: p.controller));
      await tester.enterText(
          find.byKey(const Key('passphrase')), 'not the passphrase at all');
      await tester.pump();
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      expect(find.byKey(const Key('restore-problem')), findsOneWidget);
      expect(find.textContaining('could not be opened'), findsWidgets);
      expect(find.text('Nothing was added'), findsOneWidget);
      expect(find.byKey(const Key('restore-apply')), findsNothing);
      // A wrong passphrase is not kept: there is nothing to correct in a hidden one.
      expect(tester.widget<TextField>(find.byKey(const Key('passphrase'))).controller!.text, isEmpty);
    });

    testWidgets('a wrong passphrase on a small screen with large text: the keyboard goes and the message is in sight',
        (tester) async {
      files.next = await cheapCodec().encrypt([account(seed: 1)], pass);
      final p = parts();
      addTearDown(p.controller.dispose);
      await pumpScreen(tester,
          ImportBackupScreen(service: p.service, controller: p.controller), text: 2);
      tester.view.physicalSize = const Size(360, 330);
      await tester.pump();
      await tester.showKeyboard(find.byKey(const Key('passphrase')));
      await tester.enterText(
          find.byKey(const Key('passphrase')), 'not the passphrase at all');
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.scrollUntilVisible(find.byKey(const Key('restore-choose')), 60,
          scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first);
      final list = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
      expect(tester.state<ScrollableState>(list).position.pixels, isPositive);
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      expect(tester.testTextInput.isVisible, isFalse);
      final banner = tester.getRect(find.byKey(const Key('restore-problem')));
      expect(banner.top, greaterThanOrEqualTo(tester.getRect(find.byType(AppBar)).bottom));
      expect(banner.top, lessThan(120));
      expect(find.text('Nothing was added').hitTestable(), findsOneWidget);
    });

    for (final lost in [true, false]) {
    testWidgets('after a biometric change the restore ${lost ? 'replaces the vault' : 'adds to a vault that still opens'}, and says so',
        (tester) async {
      await rig.addAccount(account(issuer: 'Old', label: 'o', seed: 1));
      files.next = await cheapCodec()
          .encrypt([account(issuer: 'New', label: 'n', seed: 2)], pass);
      rig.keys.invalidated = lost;
      rig.lock.lock();
      rig.auth.changed = true;
      await rig.lock.unlock();
      final p = parts();
      await pumpScreen(
          tester,
          Builder(
              builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                          builder: (_) => ImportBackupScreen(
                              service: p.service,
                              afterBiometricsChanged: true))),
                  child: const Text('open'))));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('passphrase')), pass);
      await tester.pump();
      expect(find.textContaining('cannot be opened'), findsNothing,
          reason: 'not known yet');
      await tester.tap(find.byKey(const Key('restore-choose')));
      await settle(tester);
      expect(find.textContaining('cannot be opened any more'),
          lost ? findsOneWidget : findsNothing);
      expect(find.textContaining('so they stay as they are'),
          lost ? findsNothing : findsOneWidget);
      await tester.tap(find.byKey(const Key('restore-apply')));
      await settle(tester);
      await tester.pumpAndSettle();
      expect(find.text('open'), findsOneWidget, reason: 'closed itself');
      expect((await rig.vault.list()).map((i) => i.issuer),
          [if (!lost) 'Old', 'New']);
    });
    }
  });

  group('biometrics changed screen', () {
    testWidgets('offers the restore only when it is wired', (tester) async {
      await pumpScreen(tester, const BiometricsChangedScreen());
      expect(find.byKey(const Key('restore-from-backup')), findsNothing);
      await pumpScreen(tester,
          BiometricsChangedScreen(restoreBuilder: (_) => const SizedBox()),
          text: 3);
      expect(find.byKey(const Key('restore-from-backup')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('the seed stays inside the vault and the backup', () {
    test('only the vault, the backup and the OTP definitions touch it', () {
      const allowed = {
        'lib/totp/vault/totp_vault.dart',
        'lib/totp/backup/backup_format.dart',
        'lib/totp/backup/backup_service.dart',
        'lib/totp/core/otp_account.dart',
        'lib/totp/core/otp_uri.dart',
        'lib/totp/core/otp_generator.dart',
      };
      final needles = ['OtpUri.write', '.secret', 'copySecret'];
      final offenders = <String>[];
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))) {
        final path = f.path.replaceAll('\\', '/');
        if (allowed.contains(path)) continue;
        final text = f.readAsStringSync();
        for (final n in needles) {
          if (n == '.secret') {
            // Reading the seed of an account (not a "secret" key purpose or a word).
            if (RegExp(r'\b(account|a|acc|entry\.account)\.secret\b')
                .hasMatch(text)) {
              offenders.add('$path: $n');
            }
          } else if (text.contains(n)) {
            offenders.add('$path: $n');
          }
        }
      }
      expect(offenders, isEmpty);
    });

    test('the backup screens never print or store the passphrase', () {
      final text = File('lib/codes/backup_screen.dart').readAsStringSync();
      expect(text, isNot(contains('print(')));
      expect(text, isNot(contains('debugPrint')));
      expect(text, isNot(contains('SharedPreferences')));
      expect(text, isNot(contains('secure_storage')));
    });
  });
}
