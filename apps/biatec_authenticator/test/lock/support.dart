import 'dart:async';

import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/shell/app_shell.dart';
import 'package:biatec_authenticator/shell/lock_cover.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A scripted strong-biometric authenticator.
class FakeAuthenticator implements BiometricAuthenticator {
  BiometricStatus statusResult = BiometricStatus.available;
  BiometricOutcome outcome = BiometricOutcome.success;

  /// When set, [authenticate] waits for it (a prompt that is still open).
  Completer<BiometricOutcome>? pending;

  /// The phone's biometrics are not the ones the app was last opened with.
  bool changed = false;

  /// The set changed, and only this biometric check brings it to light (a first unlock after an update).
  bool changedShowsAfterPrompt = false;

  /// What the phone says from the next biometric check on.
  BiometricStatus? afterPrompt;

  /// The next successful check settles a [BiometricStatus.unclear].
  bool settles = false;

  /// When set, [acceptChange] fails.
  bool failAccept = false;

  /// How often the app asked to close an open prompt.
  int cancels = 0;

  int prompts = 0;
  final List<String> reasons = [];
  final StreamController<void> _locked = StreamController.broadcast();

  void screenLocks() => _locked.add(null);

  @override
  Stream<void> get screenLocked => _locked.stream;

  @override
  Future<BiometricStatus> status() async =>
      changed && statusResult == BiometricStatus.available
          ? BiometricStatus.changed
          : statusResult;

  @override
  Future<void> cancel() async => cancels++;

  @override
  Future<void> acceptChange() async {
    if (failAccept) throw StateError('the keystore is busy');
    changed = false;
  }

  @override
  bool pinForgotten = false;

  int forgotten = 0;

  /// When set, [forget] fails.
  bool failForget = false;

  /// Runs in each [forget] that does not fail.
  void Function()? onForget;

  @override
  Future<void> forget() async {
    if (failForget) throw StateError('the keystore is busy');
    onForget?.call();
    forgotten++;
  }

  @override
  Future<BiometricOutcome> authenticate(String reason) async {
    prompts++;
    reasons.add(reason);
    if (changedShowsAfterPrompt) changed = true;
    if (settles) statusResult = BiometricStatus.available;
    statusResult = afterPrompt ?? statusResult;
    final p = pending;
    if (p != null) return p.future;
    return outcome;
  }
}

class MemoryLockStore implements LockSettingsStore {
  String? value;
  bool failReads = false;

  @override
  Future<String?> read() async {
    if (failReads) throw StateError('locked');
    return value;
  }

  @override
  Future<void> write(String v) async => value = v;

  String? unclear;

  @override
  Future<String?> readUnclear() async => unclear;

  @override
  Future<void> writeUnclear(String? v) async => unclear = v;
}

/// A lock whose fake biometric succeeds, already unlocked, so a test of another screen starts inside the app. It is disposed when the test ends.
Future<LockController> unlockedLock(
    {DateTime Function()? clock, FakeAuthenticator? authenticator}) async {
  final lock = LockController(
      authenticator: authenticator ?? FakeAuthenticator(),
      store: MemoryLockStore(),
      clock: clock);
  addTearDown(lock.dispose);
  await lock.unlock();
  return lock;
}

/// The app is behind the lock although its screens are kept: nothing under [LockCover] is painted, can be hit, has the focus or is told to a screen reader. (Before the first unlock, and when the lock closed for good, there is nothing under it at all.)
void expectCovered(WidgetTester tester, {Type screen = AppShell}) {
  expect(find.byKey(const Key('lock-screen')), findsOneWidget);
  final kept = find.byType(screen, skipOffstage: false);
  expect(kept, findsOneWidget, reason: 'kept, for after the unlock');
  expect(find.byType(screen), findsNothing, reason: 'not on stage');
  expect(find.byType(NavigationBar), findsNothing);

  final cover = tester.element(find.byType(LockCover));
  final app = tester
      .element(find.descendant(
          of: find.byType(LockCover),
          matching: find.byType(ExcludeSemantics, skipOffstage: false),
          skipOffstage: false).first)
      .renderObject!;
  final size = (cover.renderObject! as RenderBox).size;
  for (var x = 4.0; x < size.width; x += 24) {
    for (var y = 4.0; y < size.height; y += 24) {
      final hit = tester.hitTestOnBinding(Offset(x, y));
      for (final entry in hit.path) {
        final target = entry.target;
        if (target is! RenderObject) continue;
        for (RenderObject? r = target; r != null; r = r.parent) {
          expect(identical(r, app), isFalse,
              reason: 'a touch at $x,$y reaches the app under the lock');
        }
      }
    }
  }
  final focus = FocusManager.instance.primaryFocus?.context;
  if (focus != null) {
    var under = false;
    focus.visitAncestorElements((e) {
      under = under || identical(e.renderObject, app);
      return true;
    });
    expect(under, isFalse, reason: 'the focus is on the app under the lock');
  }
}

/// Every label, value and hint a screen reader can reach.
String spoken(WidgetTester tester) {
  final all = StringBuffer();
  void visit(SemanticsNode node) {
    final d = node.getSemanticsData();
    all.writeln('${d.label} ${d.value} ${d.hint} ${d.tooltip}');
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(tester.binding.rootPipelineOwner.semanticsOwner?.rootSemanticsNode ??
      tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
  return all.toString();
}
