// T-282 (BCHAT-085): a clock that was fast hides the codes only until it is right again, and a clock that is behind still hides them.
import 'package:biatec_authenticator/codes/codes_controller.dart';
import 'package:biatec_authenticator/codes/server_clock.dart';
import 'package:biatec_authenticator/codes/widgets/code_tile.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

import '../totp/vault/support.dart' show account;
import 'codes_screen_test.dart' show base, leave, pumpCodes, settle;
import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const days20 = Duration(days: 20);
  final banner = find.byKey(const Key('clock-reset'));

  Future<CodesRig> rigWith({Duration savedAhead = Duration.zero}) async {
    final rig = await CodesRig.create(now: base);
    if (savedAhead > Duration.zero) rig.prefs.seen = base.add(savedAhead);
    await rig.addAccount(account(seed: 1));
    return rig;
  }

  group('codes were shown while the clock was 20 days fast, and it is right again:', () {
    testWidgets('the server\'s time shows them again by itself, also after a restart',
        (tester) async {
      final rig = await rigWith(savedAhead: days20);
      await pumpCodes(tester, rig);
      expect(banner, findsOneWidget);
      expect(find.byType(CodeTile), findsNothing);
      rig.serverSays();
      await settle(tester);
      expect(banner, findsNothing);
      expect(find.byType(CodeTile), findsOneWidget);
      // The screen's next tick notes the right time.
      rig.advance(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(rig.prefs.seen!.isAfter(base.add(const Duration(minutes: 1))), isFalse);
      await leave(tester);

      rig.serverClock.reset();
      await pumpCodes(tester, rig);
      expect(banner, findsNothing);
      await leave(tester);
    });

    testWidgets('without a server the user looks at the time and says so',
        (tester) async {
      final semantics = tester.ensureSemantics();
      final rig = await rigWith(savedAhead: days20);
      await pumpCodes(tester, rig);
      expect(find.textContaining('November 2, 2026'), findsOneWidget);
      final button = find.text('The time is right');
      expect(tester.getSemantics(button).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await tester.tap(button);
      await settle(tester);
      expect(banner, findsNothing);
      expect(find.byType(CodeTile), findsOneWidget);
      expect(rig.prefs.seen, base);
      semantics.dispose();
      await leave(tester);
    });

    test('in the running app too', () async {
      final rig = await rigWith();
      final c = CodesController(rig.services);
      addTearDown(c.dispose);
      await c.load();
      await c.noteShownAt(rig.now);
      rig.now = base.add(days20);
      await c.noteShownAt(rig.now);
      expect(rig.prefs.seen, rig.now);
      rig.now = base.add(const Duration(minutes: 1));
      expect(c.clockIsDoubted(rig.now), isTrue);
      rig.serverSays();
      expect(c.clockIsDoubted(rig.now), isFalse);
      await c.noteShownAt(rig.now);
      expect(rig.prefs.seen, rig.now);
      rig.serverClock.reset();
      expect(c.clockIsDoubted(rig.now), isFalse);
    });
  });

  group('the check still holds:', () {
    test('a clock that is behind hides the codes until it is right or the user says so', () async {
      final rig = await rigWith();
      final c = CodesController(rig.services);
      addTearDown(c.dispose);
      await c.load();
      await c.noteShownAt(rig.now);
      rig.serverSays();
      // Set back 20 days since: the server's answer says so without asking it again.
      rig.now = base.subtract(days20);
      expect(c.clockIsDoubted(rig.now), isTrue);
      expect(c.canConfirmClock(rig.now), isFalse);
      await c.confirmClock();
      expect(c.clockIsDoubted(rig.now), isTrue);
      await c.noteShownAt(rig.now);
      expect(rig.prefs.seen, base, reason: 'not lowered');
      rig.now = base;
      expect(c.clockIsDoubted(rig.now), isFalse);
    });

    test('a clock before the first release cannot be confirmed', () async {
      final rig = await rigWith();
      final c = CodesController(rig.services);
      addTearDown(c.dispose);
      await c.load();
      rig.now = DateTime.utc(2019);
      await c.confirmClock();
      expect(c.canConfirmClock(rig.now), isFalse);
      expect(c.clockIsDoubted(rig.now), isTrue);
      expect(rig.prefs.seen, isNull);
    });

    test('a server that says the clock is wrong by days ends nothing', () async {
      final rig = await rigWith(savedAhead: days20);
      final c = CodesController(rig.services);
      addTearDown(c.dispose);
      await c.load();
      rig.serverSays(ahead: days20);
      expect(c.clockIsDoubted(rig.now), isTrue);
      expect(c.canConfirmClock(rig.now), isFalse);
    });
  });

  test('a time that the server says is wrong is not noted', () async {
    final rig = await rigWith();
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    await c.load();
    rig.serverSays();
    rig.now = base.add(days20);
    await c.noteShownAt(rig.now);
    expect(rig.prefs.seen, isNull);
    rig.now = base;
    expect(c.clockIsDoubted(rig.now), isFalse);
  });

  group('the server clock', () {
    late DateTime now;
    late Duration? uptime;
    late ServerClock clock;
    setUp(() {
      now = base;
      uptime = const Duration(hours: 3);
      clock = ServerClock(clock: () => now, uptime: () => uptime)
        ..observe('Mon, 02 Nov 2026 10:00:00 GMT', base, base);
    });

    test('notices at once that the phone\'s clock was set, and set right again', () {
      expect(clock.isOff, isFalse);
      now = base.add(const Duration(minutes: 10));
      expect(clock.isOff, isTrue);
      expect(clock.offset!.inMinutes, inInclusiveRange(-10, -9));
      now = base;
      expect(clock.isOff, isFalse);
    });

    test('takes no notice of time that passes, nor of clocks that drift a little', () {
      now = base.add(const Duration(days: 1, seconds: 4));
      uptime = uptime! + const Duration(days: 1);
      expect(clock.isOff, isFalse);
      expect(clock.agrees(const Duration(seconds: 5)), isTrue);
    });

    test('says nothing when it was not asked, or the steady clock does not answer', () {
      expect(ServerClock(clock: () => now, uptime: () => uptime).agrees(days20),
          isNull);
      uptime = null;
      expect(clock.agrees(days20), isNull);
      uptime = const Duration(hours: 1);
      expect(clock.agrees(days20), isNull);
      expect(clock.isOff, isFalse);
    });
  });
}
