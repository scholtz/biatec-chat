// T-281 (BCHAT-081): the lock lies over everything the app shows, whatever navigator or overlay it is in, and what is under it is still there after the unlock.
import 'dart:async';

import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/security/pin_prompt.dart';
import 'package:biatec_authenticator/shell/app_lock_gate.dart';
import 'package:biatec_authenticator/shell/lock_cover.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../lock/support.dart';
import 'app_shell_test.dart' show ShellRig;

class _Home extends StatefulWidget {
  const _Home();

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(children: [
          const Text('my codes'),
          const TextField(key: Key('form')),
          PopupMenuButton<int>(
              key: const Key('menu'),
              itemBuilder: (_) =>
                  const [PopupMenuItem(value: 1, child: Text('menu secret'))]),
        ]),
      );
}

class _Rig {
  final auth = FakeAuthenticator();
  final navigator = GlobalKey<NavigatorState>();
  final messenger = GlobalKey<ScaffoldMessengerState>();
  final cover = GlobalKey<LockCoverState>();
  late final lock = LockController(authenticator: auth, store: MemoryLockStore());

  Future<void> pump(WidgetTester tester) async {
    addTearDown(lock.dispose);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      scaffoldMessengerKey: messenger,
      builder: (context, child) => LockScope(
          lock: lock,
          child: LockCover(
              key: cover, lock: lock, appNavigator: navigator, child: child!)),
      home: AppLockGate(lock: lock, child: const _Home()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('my codes'), findsOneWidget);
  }

  BuildContext get context => navigator.currentContext!;

  /// Locks, and the user does not answer the prompt.
  Future<void> shut(WidgetTester tester) async {
    auth.outcome = BiometricOutcome.cancelled;
    lock.lock();
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester) async {
    auth.outcome = BiometricOutcome.success;
    await tester.tap(find.byKey(const Key('unlock')));
    await tester.pumpAndSettle();
    expect(lock.isUnlocked, isTrue);
  }
}

void main() {
  final overlays = <String, (String, void Function(_Rig))>{
    'a dialog': (
      'dialog secret',
      (r) => showDialog<void>(
          context: r.context,
          builder: (_) => const AlertDialog(content: Text('dialog secret')))
    ),
    'a sheet': (
      'sheet secret',
      (r) => showModalBottomSheet<void>(
          context: r.context,
          builder: (_) => const SizedBox(height: 200, child: Text('sheet secret')))
    ),
    'a screen pushed on the app\'s own navigator (the link screen)': (
      'link secret',
      (r) => r.navigator.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('link secret'))))
    ),
    'a snackbar': (
      'snack secret',
      (r) => r.messenger.currentState!.showSnackBar(const SnackBar(
          duration: Duration(minutes: 5), content: Text('snack secret')))
    ),
    'a banner': (
      'banner secret',
      (r) => r.messenger.currentState!.showMaterialBanner(MaterialBanner(
          content: const Text('banner secret'),
          actions: [TextButton(onPressed: () {}, child: const Text('x'))]))
    ),
    'an entry in the overlay': (
      'overlay secret',
      (r) => r.navigator.currentState!.overlay!.insert(OverlayEntry(
          builder: (_) => const Material(child: Text('overlay secret'))))
    ),
  };

  group('under the lock nothing is seen, touched, focused or spoken:', () {
    for (final MapEntry(key: name, value: (text, show)) in overlays.entries) {
      testWidgets('$name that was open', (tester) async {
        final semantics = tester.ensureSemantics();
        final r = _Rig();
        await r.pump(tester);
        show(r);
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget);
        expect(spoken(tester), contains(text));

        await r.shut(tester);
        expect(find.text(text), findsNothing);
        expectCovered(tester, screen: _Home);
        expect(spoken(tester), isNot(contains('secret')));
        expect(spoken(tester), isNot(contains('my codes')));

        await r.open(tester);
        expect(find.text(text), findsOneWidget, reason: 'still there');
        semantics.dispose();
      });

      testWidgets('$name that appears while locked', (tester) async {
        final semantics = tester.ensureSemantics();
        final r = _Rig();
        await r.pump(tester);
        await r.shut(tester);
        show(r);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text(text), findsNothing);
        expectCovered(tester, screen: _Home);
        expect(spoken(tester), isNot(contains('secret')));
        semantics.dispose();
      });
    }

    testWidgets('an open menu', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await tester.tap(find.byKey(const Key('menu')));
      await tester.pumpAndSettle();
      expect(find.text('menu secret'), findsOneWidget);
      await r.shut(tester);
      expect(find.text('menu secret'), findsNothing);
      expectCovered(tester, screen: _Home);
    });

    testWidgets('the notice of a new request, in the real app', (tester) async {
      final auth = FakeAuthenticator();
      final lock = LockController(authenticator: auth, store: MemoryLockStore());
      addTearDown(lock.dispose);
      final rig = ShellRig(pending: 0);
      await rig.pump(tester, lock: lock);
      await tester.pumpAndSettle();
      auth.outcome = BiometricOutcome.cancelled;
      lock.lock();
      await tester.pumpAndSettle();
      // As `showRequestArrived` does, on the app's own messenger.
      final inside = tester.element(
          find.byType(NavigationBar, skipOffstage: false));
      ScaffoldMessenger.of(inside).showSnackBar(
          const SnackBar(content: Text('A new request arrived')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('A new request arrived'), findsNothing);
      expectCovered(tester);
      await rig.dispose(tester);
    });
  });

  testWidgets('a typed form is still there, and the keyboard goes at once',
      (tester) async {
    final r = _Rig();
    await r.pump(tester);
    await tester.tap(find.byKey(const Key('form')));
    await tester.enterText(find.byKey(const Key('form')), 'half typed');
    expect(tester.testTextInput.isVisible, isTrue);
    r.auth.outcome = BiometricOutcome.cancelled;
    r.lock.lock();
    // Before the next frame.
    expect(tester.testTextInput.log.map((c) => c.method), contains('TextInput.hide'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.hasAnyClients, isFalse,
        reason: 'keys typed now go nowhere');
    expectCovered(tester, screen: _Home);
    await r.open(tester);
    expect(find.text('half typed'), findsOneWidget);
  });

  testWidgets('a key press and the Tab key do not reach the app under the lock',
      (tester) async {
    final r = _Rig();
    await r.pump(tester);
    await r.shut(tester);
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expectCovered(tester, screen: _Home);
    }
  });

  testWidgets('a screen that is closed for good leaves nothing under it',
      (tester) async {
    for (final close in <void Function(LockController)>[
      (l) => l.markBiometricsChanged(),
      (l) => l.markCompromised(),
    ]) {
      final r = _Rig();
      await tester.pumpWidget(const SizedBox());
      await r.pump(tester);
      showDialog<void>(
          context: r.context,
          builder: (_) => const AlertDialog(content: Text('dialog secret')));
      await tester.pumpAndSettle();
      close(r.lock);
      await tester.pumpAndSettle();
      expect(find.byType(_Home, skipOffstage: false), findsNothing);
      expect(find.text('dialog secret', skipOffstage: false), findsNothing);
    }
  });

  testWidgets('the PIN dialog of a Windows computer is above the lock, and a lock closes it',
      (tester) async {
    final r = _Rig();
    await r.pump(tester);
    await r.shut(tester);
    final typed =
        showPinDialog(r.cover.currentState!.navigator!, create: false, reason: 'Unlock');
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    closePinDialog();
    await tester.pumpAndSettle();
    expect(await typed, isNull);
    expect(find.byType(TextField), findsNothing);
  });

  group('back on a locked app', () {
    testWidgets('leaves the app and does not close what is under the lock',
        (tester) async {
      final auth = FakeAuthenticator();
      final lock = LockController(authenticator: auth, store: MemoryLockStore());
      addTearDown(lock.dispose);
      final rig = ShellRig(pending: 0);
      await rig.pump(tester, lock: lock);
      await tester.pumpAndSettle();
      showDialog<void>(
          context: tester.element(find.byType(NavigationBar)),
          builder: (_) => const AlertDialog(content: Text('half done')));
      await tester.pumpAndSettle();
      auth.outcome = BiometricOutcome.cancelled;
      lock.lock();
      await tester.pumpAndSettle();
      final platform = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (c) async {
        platform.add(c.method);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(platform, contains('SystemNavigator.pop'));
      expect(find.text('half done', skipOffstage: false), findsOneWidget);
      await rig.dispose(tester);
    });
  });

  group('the prompt after coming back (#511)', () {
    testWidgets('Cancel does not open it again', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.shut(tester);
      final before = r.auth.prompts;
      r.auth.pending = Completer<BiometricOutcome>();
      await tester.tap(find.byKey(const Key('unlock')));
      await tester.pump();
      // The system's prompt takes the focus, and on some phones hides the app; then the user cancels.
      for (final s in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      r.auth.pending!.complete(BiometricOutcome.cancelled);
      r.auth.pending = null;
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(r.auth.prompts, before + 1);
      expect(find.byKey(const Key('lock-screen')), findsOneWidget);
    });

    testWidgets('leaving the app and coming back asks once', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.shut(tester);
      final before = r.auth.prompts;
      for (final s in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pumpAndSettle();
      expect(r.auth.prompts, before + 1);
    });
  });
}
