// T-281 (BCHAT-080, BCHAT-082): the lock measures with a clock nobody can set, and notices changed biometrics before it opens anything.
import 'dart:async';

import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/lock/steady_clock.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

class _Rig {
  _Rig({LockDelay delay = LockDelay.seconds30}) {
    store.value = delay.name;
    addTearDown(lock.dispose);
  }

  final auth = FakeAuthenticator();
  final store = MemoryLockStore();
  DateTime wall = DateTime.utc(2026, 11, 2, 10);
  Duration? up = const Duration(hours: 5);
  late final lock = LockController(
      authenticator: auth, store: store, clock: () => wall, steady: () => up);

  Future<void> open() async {
    await lock.load();
    await lock.unlock();
    expect(lock.isUnlocked, isTrue);
  }

  void pass(Duration d) {
    wall = wall.add(d);
    up = up! + d;
  }

  Future<void> settle() => Future<void>.delayed(Duration.zero);
}

void main() {
  test('this computer has a steady clock, and it only goes forward', () async {
    final a = deviceUptime();
    expect(a, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final passed = deviceUptime()! - a!;
    expect(passed, greaterThan(const Duration(milliseconds: 20)));
    expect(passed, lessThan(const Duration(seconds: 20)));
  });

  group('time away from the app', () {
    test('counts although the clock was set back meanwhile', () async {
      final r = _Rig();
      await r.open();
      r.lock.appPaused();
      r.up = r.up! + const Duration(minutes: 10);
      // Set back so that by the clock only 5 seconds passed.
      r.wall = r.wall.add(const Duration(seconds: 5));
      r.lock.appResumed();
      expect(r.lock.state, AppLockState.locked);
    });

    test('a clock behind the moment of leaving locks', () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.lock.appPaused();
      r.up = r.up! + const Duration(seconds: 1);
      r.wall = r.wall.subtract(const Duration(hours: 1));
      r.lock.appResumed();
      expect(r.lock.state, AppLockState.locked);
    });

    test('a clock set forward locks: too early is safe', () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.lock.appPaused();
      r.up = r.up! + const Duration(seconds: 1);
      r.wall = r.wall.add(const Duration(days: 1));
      r.lock.appResumed();
      expect(r.lock.state, AppLockState.locked);
    });

    test('a restart of the phone, or a steady clock without an answer, locks',
        () async {
      for (final after in [const Duration(seconds: 3), null]) {
        final r = _Rig(delay: LockDelay.minutes5);
        await r.open();
        r.lock.appPaused();
        r.wall = r.wall.add(const Duration(seconds: 1));
        r.up = after;
        r.lock.appResumed();
        expect(r.lock.state, AppLockState.locked, reason: '$after');
      }
    });

    test('a night asleep locks', () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.lock.appPaused();
      r.pass(const Duration(hours: 9));
      r.lock.appResumed();
      expect(r.lock.state, AppLockState.locked);
    });

    test('a short trip stays open', () async {
      final r = _Rig();
      await r.open();
      r.lock.appPaused();
      r.pass(const Duration(seconds: 29));
      r.lock.appResumed();
      await r.settle();
      expect(r.lock.isUnlocked, isTrue);
    });
  });

  group('two minutes without a touch', () {
    test('count although the clock is set back again and again', () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.up = r.up! + const Duration(minutes: 1);
      r.lock.checkIdle();
      expect(r.lock.isUnlocked, isTrue);
      r.up = r.up! + const Duration(minutes: 1);
      r.lock.checkIdle();
      expect(r.lock.state, AppLockState.locked);
    });

    test('lock with no steady clock at all', () async {
      final r = _Rig(delay: LockDelay.minutes5)..up = null;
      await r.lock.unlock();
      r.lock.checkIdle();
      expect(r.lock.state, AppLockState.locked);
    });
  });

  group('changed biometrics', () {
    test('are noticed at the unlock, without a prompt and before anything opens',
        () async {
      final r = _Rig();
      r.auth.changed = true;
      final seen = <AppLockState>[];
      r.lock.addListener(() => seen.add(r.lock.state));
      await r.lock.unlock();
      expect(r.lock.state, AppLockState.biometricsChanged);
      expect(seen, isNot(contains(AppLockState.unlocked)));
      expect(r.auth.prompts, 0, reason: 'the new finger is not even asked');
    });

    test('are noticed on coming back within the delay, and nothing is readable meanwhile',
        () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.lock.appPaused();
      r.pass(const Duration(seconds: 20));
      r.auth.changed = true;
      r.lock.appResumed();
      expect(r.lock.verifying, isTrue);
      await r.settle();
      expect(r.lock.verifying, isFalse);
      expect(r.lock.state, AppLockState.biometricsChanged);
    });

    test('are noticed before an approval, which is refused without a prompt',
        () async {
      final r = _Rig();
      await r.open();
      r.auth.changed = true;
      final before = r.auth.prompts;
      expect(await r.lock.reauthenticate('Approve'), isFalse);
      expect(r.auth.prompts, before);
      expect(r.lock.state, AppLockState.biometricsChanged);
    });

    test('all of them removed locks on coming back', () async {
      final r = _Rig(delay: LockDelay.minutes5);
      await r.open();
      r.lock.appPaused();
      r.pass(const Duration(seconds: 2));
      r.auth.statusResult = BiometricStatus.noneEnrolled;
      r.lock.appResumed();
      await r.settle();
      expect(r.lock.state, AppLockState.locked);
      await r.lock.unlock();
      expect(r.lock.state, AppLockState.noBiometric);
    });

    test('are accepted only after what the old ones protected was given up',
        () async {
      final r = _Rig();
      r.auth.changed = true;
      await r.lock.unlock();
      final order = <String>[];
      r.lock.beforeAccepting = () async => order
          .add('released while changed: ${r.auth.changed}, open: ${r.lock.isUnlocked}');
      await r.lock.acceptBiometrics();
      await r.settle();
      expect(order, ['released while changed: true, open: false']);
      expect(r.auth.changed, isFalse);
      expect(r.lock.isUnlocked, isTrue);
      expect(r.auth.prompts, 1, reason: 'the normal unlock asks');
    });

    test('nothing opens when that fails, and it can be tried again', () async {
      final r = _Rig();
      r.auth.changed = true;
      await r.lock.unlock();
      r.lock.beforeAccepting = () async => throw StateError('busy');
      await expectLater(r.lock.acceptBiometrics(), throwsStateError);
      expect(r.lock.state, AppLockState.biometricsChanged);
      expect(r.auth.changed, isTrue);
      r.lock.beforeAccepting = null;
      r.auth.failAccept = true;
      await expectLater(r.lock.acceptBiometrics(), throwsStateError);
      expect(r.lock.state, AppLockState.biometricsChanged);
      r.auth.failAccept = false;
      await r.lock.acceptBiometrics();
      await r.settle();
      expect(r.lock.isUnlocked, isTrue);
    });

    test('a dead vault key with the same biometrics gives up no device key',
        () async {
      final r = _Rig();
      await r.open();
      r.lock.markBiometricsChanged();
      r.lock.beforeAccepting = () async => fail('the set did not change');
      await r.lock.acceptBiometrics();
      await r.settle();
      expect(r.lock.isUnlocked, isTrue);
    });
  });

  group('a prompt that is open when the app locks', () {
    test('is closed, and a success that still arrives opens nothing and is cleared',
        () async {
      final r = _Rig();
      final answer = r.auth.pending = Completer<BiometricOutcome>();
      final opening = r.lock.unlock();
      await r.settle();
      final cancels = r.auth.cancels;
      r.lock.lock();
      expect(r.auth.cancels, cancels + 1);
      var cleared = 0;
      r.lock.addLockListener(() => cleared++);
      answer.complete(BiometricOutcome.success);
      await opening;
      expect(r.lock.state, AppLockState.locked);
      expect(cleared, 1, reason: 'what the platform opened with it is closed');
    });

    test('for an approval: refused, although the app was unlocked again meanwhile',
        () async {
      final r = _Rig();
      await r.open();
      final answer = r.auth.pending = Completer<BiometricOutcome>();
      final asking = r.lock.reauthenticate('Approve');
      await r.settle();
      r.lock.lock();
      r.auth.pending = null;
      await r.lock.unlock();
      expect(r.lock.isUnlocked, isTrue);
      answer.complete(BiometricOutcome.success);
      expect(await asking, isFalse);
    });
  });
}
