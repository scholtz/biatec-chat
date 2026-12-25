// T-290 (issue #511): what the shell does to the screens inside its tabs: the room for the keyboard, notices, and the labels of the bar.
import 'package:biatec_authenticator/approvals/approval_screen.dart';
import 'package:biatec_authenticator/approvals/widgets/approval_actions.dart';
import 'package:biatec_authenticator/main.dart';
import 'package:biatec_authenticator/push/device_event.dart';
import 'package:biatec_authenticator/push/device_event_controller.dart';
import 'package:biatec_authenticator/shell/app_shell.dart' show tabLabelScale;
import 'package:biatec_authenticator/shell/shell_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../push/support.dart' show FakeNotifier, FakeSource;
import 'app_shell_test.dart' show ShellRig, inBar;

const _notice = Key('request-arrived');
const _second = Duration(seconds: 1);

void main() {
  Future<void> openCard(WidgetTester tester, ShellRig rig) async {
    await tester.tap(find.byKey(Key('pending-${rig.requestId}')));
    await tester.pump(_second);
    await tester.pump(_second);
    expect(find.byType(ApprovalScreen), findsOneWidget);
  }

  group('the keyboard', () {
    testWidgets('takes its height from a screen in a tab once', (tester) async {
      final rig = ShellRig(pending: 0);
      await rig.pump(tester);
      late BuildContext inner;
      rig.shell.navigators[AppTab.codes]!.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => Scaffold(
              body: Builder(builder: (context) {
                inner = context;
                return const Align(
                    alignment: Alignment.bottomCenter,
                    child: SizedBox(key: Key('last-line'), height: 10, width: 10));
              }))));
      await tester.pump(_second);
      await tester.pump(_second);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      expect(find.byType(NavigationBar), findsNothing);
      expect(tester.getBottomLeft(find.byKey(const Key('last-line'))).dy, 600,
          reason: 'the screen ends where the keyboard begins');
      expect(MediaQuery.viewInsetsOf(inner).bottom, 0,
          reason: 'a sheet of the tab does not make room for it again');
      await rig.dispose(tester);
    });

    testWidgets('the bar with Approve and Deny still gives up room while it is up',
        (tester) async {
      final rig = ShellRig();
      await rig.pump(tester);
      await openCard(tester, rig);
      final before = tester.getSize(find.byType(ApprovalActionBar)).height;
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      final bar = tester.getRect(find.byType(ApprovalActionBar));
      expect(bar.height, lessThan(before));
      expect(bar.bottom, 600);
      await rig.dispose(tester);
    });
  });

  testWidgets('the height of the status bar is not added to the bottom bar', (tester) async {
    final rig = ShellRig(pending: 0);
    await rig.pump(tester);
    final height = tester.getSize(find.byType(NavigationBar)).height;
    tester.view.padding = const FakeViewPadding(top: 52);
    tester.view.viewPadding = const FakeViewPadding(top: 52);
    await tester.pump();
    expect(tester.getSize(find.byType(NavigationBar)).height, height);
    await rig.dispose(tester);
  });

  group('the notice of a new request', () {
    final messenger = GlobalKey<ScaffoldMessengerState>();

    testWidgets('goes away by itself', (tester) async {
      final rig = ShellRig(pending: 0);
      await rig.pump(tester);
      showRequestArrived(messenger, rig.shell);
      await tester.pump();
      await tester.pump(_second);
      expect(find.byKey(_notice), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
      await tester.pump(_second);
      await tester.pump(_second);
      expect(find.byKey(_notice), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('is not shown over an open approval card; the list still loads', (tester) async {
      final rig = ShellRig();
      final source = FakeSource();
      final events = DeviceEventController(
          enrollment: rig.approvals.enrollment,
          client: rig.approvals.client,
          notifier: FakeNotifier(),
          watchLifecycle: false);
      addTearDown(events.dispose);
      // As main does.
      events.requestArrived.listen((_) => showRequestArrived(messenger, rig.shell));
      await rig.pump(tester, push: events);
      await events.start(source);
      await openCard(tester, rig);
      expect(rig.shell.pendingCount.value, 1);
      rig.pending = 2;
      source.controller.add(const ConsentRequested('ciba_new'));
      await tester.pump();
      await tester.pump(_second);
      await tester.pump(_second);
      expect(find.byKey(_notice), findsNothing);
      expect(rig.shell.pendingCount.value, 2);
      expect(inBar('2'), findsOneWidget, reason: 'the number on the tab tells of the new request');

      // On another tab it is shown, and the card is not touched.
      await tester.tap(inBar('History'));
      await tester.pump(_second);
      showRequestArrived(messenger, rig.shell);
      await tester.pump();
      await tester.pump(_second);
      expect(find.byKey(_notice), findsOneWidget);
      await rig.dispose(tester);
    });

    for (final cover in ['a screen', 'a dialog', 'a sheet of the tab']) {
      testWidgets('$cover over the card changes nothing: no notice of a request, and any other above the buttons',
          (tester) async {
        final rig = ShellRig();
        await rig.pump(tester);
        await openCard(tester, rig);
        final card = tester.element(find.byType(ApprovalActionBar));
        final root = Navigator.of(card, rootNavigator: true);
        final buttons = tester.getRect(find.byType(ApprovalActionBar));
        switch (cover) {
          case 'a screen':
            root.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('over'))));
          case 'a dialog':
            root.push(DialogRoute<void>(context: root.context, builder: (_) => const AlertDialog(content: Text('over'))));
          case _:
            showModalBottomSheet<void>(context: card, builder: (_) => const Text('over'));
        }
        await tester.pump(_second);
        await tester.pump(_second);
        expect(find.text('over'), findsOneWidget);
        showRequestArrived(messenger, rig.shell);
        await tester.pump();
        await tester.pump(_second);
        expect(find.byKey(_notice, skipOffstage: false), findsNothing);

        // The word that linking is off, for a link opened now.
        await tester.binding.handlePushRoute('biatec-authenticator://link?iss=a&id=b&s=c');
        await tester.pump();
        await tester.pump(_second);
        cover == 'a sheet of the tab' ? Navigator.of(card).pop() : root.pop();
        await tester.pump(_second);
        await tester.pump(_second);
        final notice = find.byKey(const Key('linking-off'));
        expect(notice, findsOneWidget);
        expect(tester.getRect(notice).bottom, lessThanOrEqualTo(buttons.top));
        expect(find.byKey(const Key('approve')).hitTestable(), findsOneWidget);
        expect(find.byKey(const Key('deny')).hitTestable(), findsOneWidget);
        await rig.dispose(tester);
      });
    }

    testWidgets('any notice of a card lies above its buttons, and stays in its tab',
        (tester) async {
      final rig = ShellRig();
      await rig.pump(tester);
      await openCard(tester, rig);
      ScaffoldMessenger.of(tester.element(find.byType(ApprovalActionBar))).showSnackBar(
          const SnackBar(key: Key('word'), content: Text('a word'), persist: true));
      await tester.pump();
      await tester.pump(_second);
      expect(find.byKey(const Key('word')).hitTestable(), findsOneWidget);
      expect(tester.getRect(find.text('a word')).bottom,
          lessThan(tester.getRect(find.byType(ApprovalActionBar)).top));
      expect(find.byKey(const Key('approve')).hitTestable(), findsOneWidget);
      expect(find.byKey(const Key('deny')).hitTestable(), findsOneWidget);
      await tester.tap(inBar('History'));
      await tester.pump(_second);
      expect(find.byKey(const Key('word')), findsNothing);
      await rig.dispose(tester);
    });

    testWidgets('a screen over the shell shows it itself', (tester) async {
      final navigator = GlobalKey<NavigatorState>();
      final root = GlobalKey<ScaffoldMessengerState>();
      final shell = ShellController();
      await tester.pumpWidget(MaterialApp(
          navigatorKey: navigator,
          scaffoldMessengerKey: root,
          home: ScaffoldMessenger(
              key: shell.messengers[AppTab.codes],
              child: const Scaffold(body: Text('tab')))));
      expect(shell.messenger, isNotNull);
      navigator.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('link'))));
      await tester.pumpAndSettle();
      expect(shell.messenger, isNull);
      showRequestArrived(root, shell);
      await tester.pump();
      await tester.pump(_second);
      expect(find.byKey(_notice).hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      shell.dispose();
    });
  });

  group('the labels of the bar', () {
    for (final (width, locale) in [(400.0, 'en'), (480.0, 'sk'), (700.0, 'sk')]) {
      for (final scale in [1.0, 1.3, 2.0, 3.0]) {
        testWidgets('$width dp, $locale, text $scale: every label is whole, on one line',
            (tester) async {
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          tester.platformDispatcher.localesTestValue = [Locale(locale)];
          addTearDown(tester.platformDispatcher.clearAllTestValues);
          final rig = ShellRig(pending: 0);
          await rig.pump(tester, size: Size(width, 900));
          expect(tester.takeException(), isNull);
          for (final tab in AppTab.values) {
            final label = tab.labelIn(Locale(locale));
            final text = tester.renderObject<RenderBox>(find.descendant(
                of: inBar(label), matching: find.byType(RichText)));
            final wanted = tester.widget<RichText>(find.descendant(
                of: inBar(label), matching: find.byType(RichText)));
            final line = wanted.textScaler.scale(12) * 1.7;
            expect(text.size.height, lessThan(line), reason: label);
          }
          await rig.dispose(tester);
        });
      }
    }

    for (final scale in [1.0, 2.0]) {
      testWidgets('a long press shows the whole name in the size of the user ($scale)', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        tester.platformDispatcher.localesTestValue = [const Locale('sk')];
        addTearDown(tester.platformDispatcher.clearAllTestValues);
        final rig = ShellRig(pending: 0);
        await rig.pump(tester, size: const Size(360, 780));
        final name = AppTab.devices.labelIn(const Locale('sk'));
        double drawn(Finder f) => tester.widget<RichText>(find.descendant(of: f, matching: find.byType(RichText))).textScaler.scale(10);
        expect(drawn(inBar(name)), lessThan(10 * scale), reason: 'the label is smaller here');
        await tester.longPress(inBar(name));
        await tester.pump(_second);
        final all = find.text(name);
        final shown = [for (var i = 0; i < all.evaluate().length; i++) all.at(i)]
            .where((f) => tester.getRect(f).bottom < tester.getRect(find.byType(NavigationBar)).top)
            .toList();
        expect(shown, hasLength(1), reason: 'one tooltip, above the bar');
        expect(drawn(shown.single), 10 * scale);
        await tester.pump(const Duration(seconds: 5));
        await rig.dispose(tester);
      });
    }

    test('no larger than the user asked for, and no larger than fits', () {
      double scale(double user, double slot) => tabLabelScale(
          labels: const ['Codes', 'Approvals'],
          style: const TextStyle(fontSize: 12),
          user: TextScaler.linear(user),
          slot: slot);
      expect(scale(1, 500), 1);
      expect(scale(1.2, 500), 1.2);
      expect(scale(3, 500), 1.3, reason: 'the most the bar itself draws');
      // The test font: every letter is as wide as it is high, 9 x 12.
      expect(scale(1.3, 128), closeTo(126 / 108, 0.001));
      expect(scale(1, 80), closeTo(78 / 108, 0.001));
    });
  });
}
