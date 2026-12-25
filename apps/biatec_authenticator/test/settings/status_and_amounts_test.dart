// T-290 (issue #511): what the last step said stays on the screen it was done on, and an amount with a decimal comma is taken as what it is.
import 'package:biatec_authenticator/clients/amounts.dart';
import 'package:biatec_authenticator/clients/trust_widgets.dart';
import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/main.dart';
import 'package:biatec_authenticator/security/settings_controller.dart';
import 'package:biatec_authenticator/security/settings_frame.dart';
import 'package:biatec_authenticator/settings/threshold_screen.dart';
import 'package:biatec_authenticator/shell/shell_controller.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../clients/support.dart' show TrustRig;
import '../shell/app_shell_test.dart' show ShellRig, inBar;

const _applied = 'status-notice';
const _error = 'status-error';

Future<void> _settle(WidgetTester tester) async {
  // The list of requests polls, so the tree never settles by itself.
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 300));
  }
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)).last);
  await _settle(tester);
  await tester.tap(find.byKey(Key(key)).last);
  await _settle(tester);
}

Finder _shown(String key) => find.byKey(Key(key)).hitTestable();

void main() {
  /// The app on its Settings tab, with the user-held trust settings.
  Future<(ShellRig, TrustRig)> open(WidgetTester tester) async {
    final rig = ShellRig(pending: 0);
    final trust = TrustRig();
    await rig.pump(tester);
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = const Size(400, 2400);
    await tester.pumpWidget(AuthenticatorApp(
      config: AppConfig.resolve(''),
      lock: rig.codes.lock,
      codes: rig.codes.services,
      approvals: rig.approvals,
      settings: trust.services,
      shell: rig.shell,
    ));
    await _settle(tester);
    await tester.tap(inBar('Settings'));
    await _settle(tester);
    return (rig, trust);
  }

  group('what the last step said', () {
    testWidgets('stays on its screen: not on the one opened next, nor on the one it goes back to',
        (tester) async {
      final (rig, trust) = await open(tester);
      await _tap(tester, 'threshold');
      await tester.enterText(find.byKey(const Key('threshold-field')), '250,50');
      await _tap(tester, 'threshold-save');
      expect(trust.oidc.puts.single['change'], {'threshold_eur': '250.50'});
      expect(_shown(_applied), findsOneWidget);
      rig.shell.navigators[AppTab.settings]!.currentState!.pop();
      await _settle(tester);
      expect(find.byKey(const Key('linked-services')).hitTestable(), findsOneWidget);
      expect(_shown(_applied), findsNothing);

      // And a problem on one page does not lie over the next one.
      trust.oidc.deviceInactive = true;
      await _tap(tester, 'linked-services');
      await _tap(tester, 'open-biatec-chat');
      await _tap(tester, 'always-ask');
      expect(_shown(_error), findsOneWidget);
      rig.shell.navigators[AppTab.settings]!.currentState!.pop();
      await _settle(tester);
      expect(_shown(_error), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('unlinking closes the screen of the service, and the list says that it was done',
        (tester) async {
      final (rig, trust) = await open(tester);
      await _tap(tester, 'linked-services');
      await _tap(tester, 'open-bank-example');
      await _tap(tester, 'unlink');
      await _tap(tester, 'confirm-unlink');
      expect(trust.oidc.puts, hasLength(1));
      expect(find.byKey(const Key('open-biatec-chat')).hitTestable(), findsOneWidget);
      expect(_shown(_applied), findsOneWidget);
      rig.shell.navigators[AppTab.settings]!.currentState!.pop();
      await _settle(tester);
      expect(_shown(_applied), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('devices that did not load are told on the Devices tab only', (tester) async {
      final rig = ShellRig(pending: 0);
      await rig.pump(tester);
      await tester.tap(inBar('Settings'));
      await _settle(tester);
      rig.settings.oidc.failDevicesList = true;
      rig.shell.reloads[AppTab.settings]!.value++;
      await _settle(tester);
      expect(find.textContaining('Could not load devices').hitTestable(), findsNothing);
      expect(find.textContaining('Could not load settings (503): unavailable').hitTestable(), findsOneWidget);
      await tester.tap(inBar('Devices'));
      await _settle(tester);
      expect(_shown(_error), findsNothing);
      rig.shell.reloads[AppTab.devices]!.value++;
      await _settle(tester);
      expect(find.textContaining('Could not load devices').hitTestable(), findsOneWidget);
      await rig.dispose(tester);
    });

    testWidgets('a first load that fails at the devices: Settings speaks of the settings, with the reason', (tester) async {
      final rig = ShellRig(pending: 0);
      rig.settings.oidc.failDevicesList = true;
      await rig.pump(tester);
      await tester.tap(inBar('Settings'));
      await _settle(tester);
      expect(find.text('Could not load settings (503): unavailable').hitTestable(), findsOneWidget);
      await tester.tap(inBar('Devices'));
      await _settle(tester);
      expect(find.textContaining('Could not load devices').hitTestable(), findsOneWidget);
      await rig.dispose(tester);
    });
  });

  group('an amount', () {
    test('with a decimal comma is read; one that could be thousands is refused, not guessed', () {
      expect({
        for (final v in ['250', '250.50', '250,50', '250,5', '0,50', ' 1500,00 ', '1500'])
          v: canonicalAmount(v)
      }, {
        '250': '250',
        '250.50': '250.50',
        '250,50': '250.50',
        '250,5': '250.5',
        '0,50': '0.50',
        ' 1500,00 ': '1500.00',
        '1500': '1500',
      });
      for (final v in [
        '1,500', '1.500', '1,500.50', '1.500,50', '1 500', '1\u00a0500', '1 500,50', '1,500,00', //
        ',50', '250,', '01,50', '-1,50', '1e3', '', 'lots', '1,5O', '1234567890123456,00',
      ]) {
        expect(canonicalAmount(v), isNull, reason: v);
      }
    });

    for (final (locale, typed, used) in [
      ('sk', '1500,5', 'Použije sa: 1\u00a0500,5 EUR'),
      ('en', '1500,50', 'Will be used: 1500.50 EUR'),
    ]) {
      testWidgets('the screen shows the amount that will be used ($locale)', (tester) async {
        tester.platformDispatcher.localesTestValue = [Locale(locale)];
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        final rig = TrustRig();
        await tester.pumpWidget(MaterialApp(
            theme: buildTheme(Brightness.light),
            locale: Locale(locale),
            supportedLocales: const [Locale('en'), Locale('sk')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: ThresholdScreen(services: rig.services)));
        await tester.pumpAndSettle();
        final field = find.byKey(const Key('threshold-field'));
        await tester.enterText(field, typed);
        await tester.pump();
        expect(tester.widget<Text>(find.byKey(const Key('amount-used'))).data, used);

        // Nothing is used, and nothing sent, for an entry that could mean two amounts.
        await tester.enterText(field, '1,500');
        await tester.pump();
        expect(find.byKey(const Key('amount-used')), findsNothing);
        await tester.ensureVisible(find.byKey(const Key('threshold-save')));
        await tester.tap(find.byKey(const Key('threshold-save')));
        await tester.pumpAndSettle();
        expect(rig.oidc.puts, isEmpty);
        expect(tester.widget<TextField>(field).decoration!.errorText, isNotNull);
      });
    }

    /// Every word of the refusal is drawn: cut to fewer lines, the end is lost.
    void expectWhole(WidgetTester tester, Finder field) {
      final reason = tester.widget<TextField>(field).decoration!.errorText!;
      expect(reason, contains('tisíce'));
      final text = find.descendant(of: field, matching: find.text(reason));
      final paragraph = tester.renderObject<RenderParagraph>(find.descendant(of: text, matching: find.byType(RichText)));
      expect(paragraph.didExceedMaxLines, isFalse);
      expect(paragraph.size.height, greaterThan(paragraph.getFullHeightForCaret(const TextPosition(offset: 0)) * 1.5), reason: 'it needs more than one line here, so the check says something');
      expect(tester.takeException(), isNull);
    }

    for (final scale in [1.0, 2.0]) {
      testWidgets('why it is refused can be read to the end: Slovak, 320 dp, text $scale', (tester) async {
        tester.platformDispatcher
          ..localesTestValue = [const Locale('sk')]
          ..textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        tester.view
          ..physicalSize = const Size(320, 640)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        Future<void> refuse(String field, String save) async {
          await tester.enterText(find.byKey(Key(field)), '1 500,50');
          await tester.pumpAndSettle();
          await tester.ensureVisible(find.byKey(Key(save)));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(Key(save)));
          await tester.pumpAndSettle();
          expectWhole(tester, find.byKey(Key(field)));
        }

        Widget app(Widget home) => MaterialApp(
            theme: buildTheme(Brightness.light),
            locale: const Locale('sk'),
            supportedLocales: const [Locale('en'), Locale('sk')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: home);
        await tester.pumpWidget(app(ThresholdScreen(services: TrustRig().services)));
        await tester.pumpAndSettle();
        await refuse('threshold-field', 'threshold-save');
        await tester.pumpWidget(app(Builder(
            key: UniqueKey(),
            builder: (context) => Scaffold(
                    body: Column(children: [
                  TextButton(onPressed: () => askEur(context, title: 'Hranica', initial: '', hint: ''), child: const Text('eur')),
                  TextButton(onPressed: () => askAmount(context, title: 'Hranica', initial: '', hint: '', current: '10'), child: const Text('amount')),
                ])))));
        for (final (open, save, cancel) in [('eur', 'eur-save', 'eur-cancel'), ('amount', 'amount-save', 'amount-cancel')]) {
          await tester.tap(find.text(open));
          await tester.pumpAndSettle();
          await refuse('$open-field', save);
          await tester.ensureVisible(find.byKey(Key(cancel)));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(Key(cancel)));
          await tester.pumpAndSettle();
        }
      });
    }

    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('what will be used stays in view over the keyboard (text $scale)', (tester) async {
        final (rig, _) = await open(tester);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        tester.view.physicalSize = const Size(400, 890);
        await _settle(tester);
        await _tap(tester, 'threshold');
        final field = find.byKey(const Key('threshold-field'));
        await tester.ensureVisible(field);
        await tester.showKeyboard(field);
        tester.view.viewInsets = const FakeViewPadding(bottom: 320);
        await _settle(tester);
        await tester.enterText(field, '250,');
        await _settle(tester);
        final before = tester.getTopLeft(field).dy;
        await tester.enterText(field, '250,50');
        await _settle(tester);
        final used = find.byKey(const Key('amount-used'));
        expect(used.hitTestable(), findsOneWidget);
        expect(tester.getRect(used).bottom, lessThan(890 - 320));
        expect(tester.getRect(used).top, greaterThan(tester.getRect(find.byType(AppBar).last).bottom));
        // (In larger text the line needs two in the wide letters of the test font.)
        if (scale == 1) expect(tester.getTopLeft(field).dy, before);
        await rig.dispose(tester);
      });
    }

    testWidgets('the sheets for an amount do the same', (tester) async {
      final rig = ShellRig(pending: 0);
      await rig.pump(tester);
      await tester.tap(inBar('Settings'));
      await _settle(tester);
      await _tap(tester, 'threshold-change');
      await tester.enterText(find.byKey(const Key('eur-field')), '1,500');
      await _tap(tester, 'eur-save');
      expect(find.byKey(const Key('amount-used')), findsNothing);
      expect(rig.settings.oidc.puts, isEmpty);
      await tester.enterText(find.byKey(const Key('eur-field')), '250,5');
      await tester.pump();
      expect(find.text('Will be used: 250.5 EUR'), findsOneWidget);
      expect(find.text('This lowers it: it applies at once.'), findsOneWidget);
      await _tap(tester, 'eur-save');
      expect(rig.settings.oidc.puts.single['change'], {'threshold_eur': '250.5'});
      await rig.dispose(tester);

      final (shell, trust) = await open(tester);
      await _tap(tester, 'linked-services');
      await _tap(tester, 'open-biatec-chat');
      await _tap(tester, 'threshold-edit');
      await tester.enterText(find.byKey(const Key('amount-field')), '99,90');
      await tester.pump();
      expect(find.text('Will be used: 99.90 EUR'), findsOneWidget);
      await _tap(tester, 'amount-save');
      expect(trust.oidc.puts.single['change'], {
        'clients': {
          'biatec-chat': {'per_client_threshold_eur': '99.90'}
        }
      });
      await shell.dispose(tester);
    });
  });

  test('the phase of the controller is not touched by a change of screen', () {
    final c = TrustRig().services.controller();
    c.screenChanged();
    expect(c.phase, SettingsPhase.loading);
    c.dispose();
  });
}
