import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../lock/lock_controller.dart';
import '../lock/lock_screens.dart';

/// The ways on from the screen that says that the biometrics changed.
class ChangedBiometricsActions {
  const ChangedBiometricsActions({this.restoreBuilder, this.onContinue});

  /// The screen that restores a backup into a new vault.
  final WidgetBuilder? restoreBuilder;

  /// Opens the app without a backup. False when the biometric was refused; throws when it did not work.
  final Future<bool> Function()? onContinue;
}

/// Lays the lock over the whole app: every screen, dialog, sheet, menu and snackbar, whichever navigator it is in.
///
/// It sits above the app's navigator (`MaterialApp.builder`). While the [lock] is closed, [child] is not painted, takes no touch, no key and no focus, tells a screen reader nothing and stands still, but it is kept: a form half filled in, a backup being restored and a decision being sent are still there after the unlock. What must not stay in memory is cleared by the lock's own hooks (`LockController.addLockListener`).
///
/// The lock screens are in a navigator of their own, so that what they open (the restore screen, the PIN dialog of a Windows computer) is above the lock and gone with it.
///
/// It covers only while an [AppLockGate] says that there is a secure area; the enrollment screens are not one.
class LockCover extends StatefulWidget {
  const LockCover(
      {super.key, required this.lock, this.appNavigator, required this.child});

  final LockController lock;

  /// The app's own navigator under the cover. When the lock closes for good, or the secure area goes (the device signed out), what was opened over it is closed.
  final GlobalKey<NavigatorState>? appNavigator;
  final Widget child;

  static LockCoverState? maybeOf(BuildContext context) =>
      context.findAncestorStateOfType<LockCoverState>();

  @override
  State<LockCover> createState() => LockCoverState();
}

class LockCoverState extends State<LockCover> {
  GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();
  Object? _gate;
  ChangedBiometricsActions _actions = const ChangedBiometricsActions();
  late bool _open = widget.lock.isUnlocked;

  /// The app is behind the lock.
  bool get isShut => _gate != null && !widget.lock.isUnlocked;

  /// The navigator of the lock screens, or null when none is showing.
  NavigatorState? get navigator => isShut ? _navigator.currentState : null;

  /// From here on [lock] covers the app. Not to be called during a build.
  void arm(Object gate, ChangedBiometricsActions actions) {
    if (!mounted) return;
    setState(() {
      _gate = gate;
      _actions = actions;
    });
    if (isShut) _quiet();
  }

  void disarm(Object gate) {
    if (!identical(gate, _gate)) return;
    _gate = null;
    // The gate goes while the tree is being built or taken down.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _closeOverlays();
      setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    widget.lock.addListener(_onLock);
  }

  @override
  void didUpdateWidget(LockCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lock == widget.lock) return;
    oldWidget.lock.removeListener(_onLock);
    widget.lock.addListener(_onLock);
    _open = widget.lock.isUnlocked;
  }

  @override
  void dispose() {
    widget.lock.removeListener(_onLock);
    super.dispose();
  }

  void _onLock() {
    final open = widget.lock.isUnlocked;
    if (_open && !open) {
      // Nothing of an earlier lock (a dialog that was open on it) comes back.
      _navigator = GlobalKey<NavigatorState>();
      if (_gate != null) _quiet();
    }
    _open = open;
    if (_gate != null &&
        const {
          AppLockState.biometricsChanged,
          AppLockState.compromised,
          AppLockState.updateRequired
        }.contains(widget.lock.state)) {
      _closeOverlays();
    }
    if (mounted) setState(() {});
  }

  /// Everything above the app's first screen is removed at once. Not popped: a closing animation would wait for the unlock and then show it.
  void _closeOverlays() {
    final navigator = widget.appNavigator?.currentState;
    if (navigator == null) return;
    while (true) {
      Route<dynamic>? top;
      navigator.popUntil((route) {
        top = route;
        return true;
      });
      final route = top;
      if (route == null || route.isFirst) return;
      navigator.removeRoute(route);
    }
  }

  /// The keyboard goes at once, not with the next frame.
  void _quiet() {
    FocusManager.instance.primaryFocus?.unfocus();
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide').ignore();
  }

  @override
  Widget build(BuildContext context) {
    final shut = isShut;
    // After coming back the checks run first: nothing can be read meanwhile, but what the user typed keeps its focus.
    final covered = shut || (_gate != null && widget.lock.verifying);
    void touched(PointerEvent _) => widget.lock.userActivity();
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: touched,
      onPointerMove: touched,
      onPointerUp: touched,
      child: Stack(fit: StackFit.expand, children: [
        Offstage(
          offstage: shut,
          child: TickerMode(
            enabled: !shut,
            child: ExcludeFocus(
              excluding: shut,
              child: ExcludeSemantics(
                excluding: covered,
                child: IgnorePointer(ignoring: covered, child: widget.child),
              ),
            ),
          ),
        ),
        if (shut)
          // Its own messenger: a notice of the app is not shown on the lock screen.
          HeroControllerScope.none(
            child: ScaffoldMessenger(
              child: Navigator(
                key: _navigator,
                onGenerateRoute: (settings) => PageRouteBuilder<void>(
                  settings: settings,
                  pageBuilder: (_, __, ___) =>
                      _LockScreens(lock: widget.lock, actions: _actions),
                ),
              ),
            ),
          )
        else if (covered)
          ColoredBox(
            key: const Key('integrity-cover'),
            color: Theme.of(context).colorScheme.surface,
            child: const Center(child: CircularProgressIndicator()),
          ),
      ]),
    );
  }
}

class _LockScreens extends StatelessWidget {
  const _LockScreens({required this.lock, required this.actions});

  final LockController lock;
  final ChangedBiometricsActions actions;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: lock,
        builder: (context, _) => switch (lock.state) {
          AppLockState.noBiometric => NoBiometricScreen(lock: lock),
          AppLockState.biometricsChanged => BiometricsChangedScreen(
              restoreBuilder: actions.restoreBuilder,
              onContinue: actions.onContinue,
              withoutKeys: lock.withoutKeys,
              onTryAgain: lock.withoutKeys ? lock.tryKeysAgain : null),
          AppLockState.compromised => CompromisedScreen(lock: lock),
          AppLockState.updateRequired => UpdateRequiredScreen(lock: lock),
          // Unlocked: the last frame before the cover goes.
          AppLockState.locked ||
          AppLockState.unlocking ||
          AppLockState.unlocked =>
            LockScreen(lock: lock),
        },
      );
}
