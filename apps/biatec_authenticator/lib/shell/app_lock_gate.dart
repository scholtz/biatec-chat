import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../lock/biometric_authenticator.dart';
import '../lock/lock_controller.dart';
import 'lock_cover.dart';

/// Marks [child] as the secure area: it is built at the first unlock, and from then on the [LockCover] above the app's navigator lies over it (and over everything opened from it) whenever the [LockController] is not unlocked. When the lock closes for good (the biometrics changed, the phone cannot be trusted, an update is needed) the child is taken down.
///
/// Also reports the app's lifecycle to the controller (background delay, idle time; the cover reports the touches), and asks for the biometric at the start and on coming back.
class AppLockGate extends StatefulWidget {
  const AppLockGate(
      {super.key,
      required this.lock,
      required this.child,
      this.changed = const ChangedBiometricsActions()});

  final LockController lock;

  /// The ways on after the phone's biometrics changed.
  final ChangedBiometricsActions changed;
  final Widget child;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> {
  late final AppLifecycleListener _lifecycle;
  late final Timer _idleCheck;

  /// Whether the secure area exists. Not before the first unlock.
  late bool _built = widget.lock.isUnlocked;

  /// The app was really left. The system's own prompt only takes the focus away, and coming back from it is not a reason to ask again.
  bool _left = false;

  /// The one above the app's navigator, or (a screen shown on its own) the one this gate makes itself.
  final _ownCover = GlobalKey<LockCoverState>();
  LockCoverState? _above;
  LockCoverState? get _cover => _above ?? _ownCover.currentState;

  void _leave() {
    // Leaving while the app's own prompt is open ends that prompt; the user then asks again with the button.
    if (widget.lock.state != AppLockState.unlocking) _left = true;
    widget.lock.appPaused();
  }

  void _return() {
    final left = _left;
    _left = false;
    widget.lock.appResumed();
    // Back to a locked app: ask for the fingerprint straight away (not after a lockout, which only waiting ends).
    if (left &&
        widget.lock.state == AppLockState.locked &&
        widget.lock.lastOutcome != BiometricOutcome.lockout) {
      widget.lock.unlock();
    }
  }

  void _onLock() {
    final built = switch (widget.lock.state) {
      AppLockState.unlocked => true,
      AppLockState.biometricsChanged ||
      AppLockState.compromised ||
      AppLockState.updateRequired =>
        false,
      _ => _built,
    };
    if (built != _built && mounted) setState(() => _built = built);
  }

  @override
  void initState() {
    super.initState();
    _above = LockCover.maybeOf(context);
    _idleCheck = Timer.periodic(
        widget.lock.idleCheckEvery, (_) => widget.lock.checkIdle());
    _lifecycle = AppLifecycleListener(
      // Hidden comes first on desktop and Android; paused on iOS. Either starts a break.
      onHide: _leave,
      onPause: _leave,
      onResume: _return,
    );
    widget.lock.addListener(_onLock);
    // A start is a locked state: ask once the first frame is up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cover?.arm(this, widget.changed);
      if (widget.lock.state == AppLockState.locked) widget.lock.unlock();
    });
  }

  @override
  void dispose() {
    widget.lock.removeListener(_onLock);
    _above?.disarm(this);
    _idleCheck.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Until the cover lies over it nothing of the secure area is there to be seen.
    final area = _built
        ? widget.child
        : ColoredBox(color: Theme.of(context).colorScheme.surface);
    return _above != null
        ? area
        : LockCover(key: _ownCover, lock: widget.lock, child: area);
  }
}
