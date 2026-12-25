import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../keys/device_key_store.dart';
import '../security/settings_frame.dart' show confirmSheet;
import '../theme.dart';
import '../ui/ui.dart';
import 'enrollment_controller.dart';
import 'enrollment_state.dart';
import 'enrollment_strings.dart';
import 'onboarding_texts.dart';
import 'pairing_code.dart';
import 'enrollment_store.dart';
import 'observable_enrollment_store.dart';
import 'widgets/enrollment_problem.dart';
import 'widgets/key_protection_card.dart';
import 'widgets/onboarding_step.dart';
import 'widgets/recovery_code_view.dart';

export 'widgets/recovery_code_view.dart';

/// Enrollment as a guided onboarding: welcome, connect, protect the key (with the activation delay), recovery code, done.
///
/// The controller decides where the user is; this screen only adds the welcome step in front of it and says each state in words.
class EnrollmentScreen extends StatefulWidget {
  const EnrollmentScreen({super.key, required this.config, this.controller});

  final AppConfig config;

  /// Injected in tests; built from [config] otherwise.
  final EnrollmentController? controller;

  @override
  State<EnrollmentScreen> createState() => _EnrollmentScreenState();
}

class _EnrollmentScreenState extends State<EnrollmentScreen> {
  /// A Windows computer keeps its keys elsewhere than a phone, and asks for something else.
  static bool get _computer => defaultTargetPlatform == TargetPlatform.windows;

  late final EnrollmentController _controller;
  late final TextEditingController _token;
  late final TextEditingController _recoveryCode;
  Timer? _ticker;
  int _ticks = 0;

  /// Whether the user left the welcome step. A device that already tried (a failed attempt) is past it.
  bool _started = false;

  /// Whether the login token is shown in clear.
  bool _showToken = false;

  @override
  void initState() {
    super.initState();
    _controller = widget.controller ?? _buildController();
    _recoveryCode = TextEditingController();
    // The mock accepts the seeded login token; a real build gets the token
    // from the OIDC login.
    _token =
        TextEditingController(text: widget.config.isMock ? 'login-alice' : ''); // l10n-ignore: the test login of the mock
    _controller.addListener(_forgetToken);
    _controller.refresh();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      final s = _controller.state;
      // A slow keystore is not asked again every second.
      if (s.phase == EnrollmentPhase.inactive && !_controller.refreshing) {
        _controller.refresh();
      }
      // While the device waits, Biatec OIDC is asked every 5 seconds whether another device activated it (only while this screen is open).
      if (s.phase == EnrollmentPhase.inactive && ++_ticks % 5 == 0) {
        _controller.pollActivation();
      }
    });
  }

  EnrollmentController _buildController() => EnrollmentController.forConfig(
        widget.config,
        keys: const PlatformDeviceKeyStore(),
        // The observable store keeps an enrollment whose write failed (the controller relies on it).
        store: ObservableEnrollmentStore(SecureEnrollmentStore()),
      );

  /// True once this screen has seen the device enrolled; the next time it is not enrolled, it signed out.
  bool _wasEnrolled = false;

  /// The login token is for one enrollment: once the device is enrolled (or has signed out again after being so) it is not kept in memory. A refresh that merely finds nothing stored does not touch what the user is typing.
  void _forgetToken() {
    final p = _controller.state.phase;
    final enrolled = p == EnrollmentPhase.inactive ||
        p == EnrollmentPhase.activeRecoveryPending ||
        p == EnrollmentPhase.active;
    if (enrolled) {
      _wasEnrolled = true;
    } else if (p == EnrollmentPhase.notEnrolled && _wasEnrolled) {
      _wasEnrolled = false;
    } else {
      return;
    }
    if (_token.text.isNotEmpty) _token.clear();
  }

  @override
  void dispose() {
    _controller.removeListener(_forgetToken);
    _ticker?.cancel();
    _token.dispose();
    _recoveryCode.dispose();
    if (widget.controller == null) _controller.dispose();
    super.dispose();
  }

  /// The language of this screen: the app's locale, the device's language when there is none.
  Locale? get _locale => Localizations.maybeLocaleOf(context);
  OnboardingTexts get _t => OnboardingTexts.of(_locale);
  EnrollStrings get _strings => EnrollStrings.of(_locale);

  String _format(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  /// [text] with the login token (when it is long enough to be one) replaced; best effort, for a server that echoes what it was sent.
  String _withoutToken(String text) {
    final token = _token.text.trim();
    return token.length < 6 ? text : text.replaceAll(token, '(token)');
  }

  bool _checking = false;

  /// Asks the device what it has stored. When it has nothing, the user is told, instead of the screen looking unchanged.
  Future<void> _checkAgain() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      await _controller.refresh();
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (!mounted) return;
    final String? say;
    if (_controller.readFailed) {
      say = _t.text('storageUnreadable');
    } else if (_controller.state.phase == EnrollmentPhase.failed) {
      say = _t.text('noEnrollmentYet');
    } else {
      say = null;
    }
    if (say != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(say)));
    }
  }

  OnboardingStep _stepFor(EnrollmentState s) => switch (s.phase) {
        EnrollmentPhase.notEnrolled =>
          _started ? OnboardingStep.connect : OnboardingStep.welcome,
        EnrollmentPhase.failed => OnboardingStep.connect,
        EnrollmentPhase.generatingKey ||
        EnrollmentPhase.enrolling ||
        EnrollmentPhase.inactive =>
          OnboardingStep.protect,
        EnrollmentPhase.activeRecoveryPending => OnboardingStep.recovery,
        EnrollmentPhase.active => OnboardingStep.done,
      };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_t.text('appBarTitle'))),
      body: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final s = _controller.state;
          final step = _stepFor(s);
          return ScrollableCenter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                StepIndicator(
                    key: const Key('onboarding-progress'), step: step),
                const SizedBox(height: AppSpacing.l),
                ..._content(context, s, step),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _title(BuildContext context, String text) => Semantics(
        header: true,
        child: Text(text, style: Theme.of(context).textTheme.titleLarge),
      );

  /// The key's protection level in words, once the controller knows it.
  List<Widget> _keyLevel() {
    final level = _controller.keyLevel;
    if (level == null) return const [];
    return [
      const SizedBox(height: AppSpacing.m),
      KeyProtectionCard(level: level, strings: _strings),
    ];
  }

  List<Widget> _content(
      BuildContext context, EnrollmentState s, OnboardingStep step) {
    switch (step) {
      case OnboardingStep.welcome:
        return _welcome(context, s);
      case OnboardingStep.connect:
        return _connect(context, s);
      case OnboardingStep.protect:
        return _protect(context, s);
      case OnboardingStep.recovery:
        return _recovery(context);
      case OnboardingStep.done:
        return _done(context);
    }
  }

  List<Widget> _welcome(BuildContext context, EnrollmentState s) {
    Widget point(IconData icon, String title, String text) => Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.m),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ExcludeSemantics(child: Icon(icon)),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.titleSmall),
                    Text(text),
                  ]),
            ),
          ]),
        );
    final t = _t;
    return [
      KeyedSubtree(
        key: const Key('step-welcome'),
        child: _title(context, t.text('welcomeTitle')),
      ),
      const SizedBox(height: AppSpacing.s),
      Text(t.text(_computer ? 'welcomeIntroComputer' : 'welcomeIntro')),
      if (s.notice != null) ...[
        const SizedBox(height: AppSpacing.m),
        StatusBanner(
          key: const Key('welcome-notice'),
          severity: StatusSeverity.warning,
          message: t.message(s.notice!),
        ),
      ],
      if (s.error == EnrollmentController.legacyKeyNotice) ...[
        const SizedBox(height: AppSpacing.m),
        StatusBanner(
          key: const Key('legacy-key-notice'),
          severity: StatusSeverity.warning,
          icon: Icons.fingerprint,
          title: t.text('legacyKeyTitle'),
          message: t.message(EnrollmentController.legacyKeyNotice),
        ),
      ],
      const SizedBox(height: AppSpacing.l),
      point(Icons.key_outlined, t.text('holdsTitle'),
          t.text(_computer ? 'holdsTextComputer' : 'holdsText')),
      point(Icons.block, t.text('neverHoldsTitle'), t.text('neverHoldsText')),
      point(Icons.restore, t.text('lostTitle'), t.text('lostText')),
      const SizedBox(height: AppSpacing.s),
      FilledButton(
        key: const Key('onboarding-start'),
        onPressed: () => setState(() => _started = true),
        child: Text(t.text('getStarted')),
      ),
    ];
  }

  /// The sign-in button exists when the build has the browser login AND the controller can do it (it is built with the browser client then).
  bool get _inApp => widget.config.signIn && _controller.auth != null;

  String? get _recoveryText {
    final t = _recoveryCode.text.trim();
    return t.isEmpty ? null : t;
  }

  List<Widget> _connect(BuildContext context, EnrollmentState s) {
    final raw = s.error;
    final problem =
        raw == null ? null : classifyEnrollmentError(raw, locale: _locale);
    final again = problem?.checksAgain ?? false;
    final strings = _strings;
    final t = _t;
    final inApp = _inApp;
    // Debug builds only (see AppConfig.pasteLoginToken): the field is not part of a release build.
    final paste = widget.config.pasteLoginToken;
    final busy = _checking || _controller.signingIn;
    final noKeyStore = problem?.kind == EnrollmentProblemKind.noKeyStore;
    return [
      KeyedSubtree(
        key: const Key('step-connect'),
        child: _title(context, t.text('connectTitle')),
      ),
      const SizedBox(height: AppSpacing.s),
      if (inApp)
        // "You always sign in again" is said only where the server enforces it (the in-app login, `auth_time`); a plain browser login may reuse the browser's session.
        Text(widget.config.inAppLogin ? strings.signInIntro : strings.signInIntroPlain,
            key: const Key('sign-in-intro'))
      else if (paste)
        Text(t.text('pasteIntro'))
      else
        Text(strings.signInUnavailable, key: const Key('sign-in-unavailable')),
      if (problem != null) ...[
        const SizedBox(height: AppSpacing.m),
        StatusBanner(
          key: Key('enrollment-problem-${problem.kind.name}'),
          severity: StatusSeverity.danger,
          title: problem.title,
          // A server's detail text could echo what was sent; the token is never shown back.
          message: _withoutToken(problem.message),
        ),
      ],
      if (s.notice != null) ...[
        const SizedBox(height: AppSpacing.m),
        StatusBanner(
          key: const Key('connect-notice'),
          severity: StatusSeverity.warning,
          message: t.message(s.notice!),
        ),
      ],
      // The recovery code is a feature of the in-app login's server side (T-242); a plain browser login has none to send.
      if (inApp && widget.config.inAppLogin) ...[
        const SizedBox(height: AppSpacing.m),
        TextField(
          key: const Key('recovery-code-field'),
          controller: _recoveryCode,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          textCapitalization: TextCapitalization.characters,
          decoration: InputDecoration(
            labelText: strings.recoveryFieldLabel,
            helperText: strings.recoveryFieldHelp,
            helperMaxLines: 3,
          ),
        ),
      ],
      if (inApp) ...[
        const SizedBox(height: AppSpacing.m),
        FilledButton(
          key: const Key('sign-in-button'),
          // Off while the browser is open or the device is asked, so a second tap does not start a second sign-in.
          // Off too on a device with no key store: signing in again would end the same way.
          onPressed: busy || noKeyStore
              ? null
              : () => again
                  ? _checkAgain()
                  : _controller.signInAndEnroll(recoveryCode: _recoveryText),
          child: Text(_controller.signingIn
              ? strings.signingIn
              : _checking
                  ? t.text('checking')
                  : s.notice != null
                      ? strings.signInAgainButton
                      : problem?.actionLabel ?? strings.signInButton),
        ),
        // The desktop login waits for the browser to come back; closing the browser tells the app nothing, so the wait can be ended here.
        if (_controller.canCancelSignIn) ...[
          const SizedBox(height: AppSpacing.s),
          TextButton(
            key: const Key('sign-in-cancel'),
            onPressed: _controller.cancelSignIn,
            child: Text(strings.signInCancel),
          ),
        ],
      ],
      if (paste) ...[
        const SizedBox(height: AppSpacing.m),
        TextField(
          key: const Key('login-token'),
          controller: _token,
          // A token is a secret: it is hidden unless the user asks, and the keyboard does not learn it or suggest it.
          obscureText: !_showToken,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          decoration: InputDecoration(
            labelText: t.text('loginTokenLabel'),
            helperText: inApp
                ? t.text('loginTokenHelpMock')
                : t.text('loginTokenHelp'),
            suffixIcon: IconButton(
              key: const Key('login-token-toggle'),
              tooltip: t.text(_showToken ? 'hideToken' : 'showToken'),
              icon: Icon(_showToken ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => _showToken = !_showToken),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.m),
        (inApp ? OutlinedButton.new : FilledButton.new)(
          key: const Key('enroll-button'),
          // Off while the device is being asked, so a second tap does not start a second check.
          // Off on a device with no key store, like the sign-in button: connecting again would end the same way.
          onPressed: busy || noKeyStore
              ? null
              : () => again && !inApp
                  ? _checkAgain()
                  : _controller.enroll(
                      loginToken: _token.text, recoveryCode: _recoveryText),
          child: Text(_checking
              ? t.text('checking')
              : inApp
                  ? t.text('connectPasted')
                  : noKeyStore
                      ? t.text('connectCreate')
                      : problem?.actionLabel ?? t.text('connectCreate')),
        ),
        if (again && !inApp) ...[
          const SizedBox(height: AppSpacing.s),
          // The server has the device but this app may not: enrolling again is still possible.
          OutlinedButton(
            key: const Key('enroll-again-button'),
            onPressed: () => _controller.enroll(
                loginToken: _token.text, recoveryCode: _recoveryText),
            child: Text(t.text('connectAgain')),
          ),
        ],
      ],
    ];
  }

  List<Widget> _protect(BuildContext context, EnrollmentState s) {
    final theme = Theme.of(context);
    final t = _t;
    if (s.phase == EnrollmentPhase.inactive) {
      final left = s.remaining(_controller.now);
      return [
        KeyedSubtree(
          key: const Key('step-protect'),
          child: _title(context, t.text('inactiveTitle')),
        ),
        const SizedBox(height: AppSpacing.s),
        ..._waitingProblem(),
        // A device Biatec OIDC does not recognise waits for nothing.
        if (_controller.waitingProblem != WaitingProblem.notRecognised) ...[
          Text(t.text('inactiveText')),
          ..._activationHelp(context, s),
          const SizedBox(height: AppSpacing.l),
          Center(
            child: Column(children: [
              const ExcludeSemantics(
                  child: Icon(Icons.hourglass_top, size: 40)),
              const SizedBox(height: AppSpacing.s),
              // The spoken label only changes when the minute does, so a screen reader is not given a new sentence every second.
              Semantics(
                container: true,
                label: t.spokenTimeLeft(left),
                child: ExcludeSemantics(
                  child: Text(t.text('timeLeft', {'time': _format(left)}),
                      key: const Key('activation-countdown'),
                      style: theme.textTheme.headlineSmall),
                ),
              ),
            ]),
          ),
          ..._cancelThisDevice(context),
        ],
        ..._removeFromThisDevice(context),
        ..._keyLevel(),
      ];
    }
    final creating = s.phase == EnrollmentPhase.generatingKey;
    return [
      KeyedSubtree(
        key: const Key('step-protect'),
        child: _title(context, t.text('protectTitle')),
      ),
      const SizedBox(height: AppSpacing.s),
      Text(t.text(_computer ? 'protectTextComputer' : 'protectText')),
      const SizedBox(height: AppSpacing.l),
      Center(
        child: Column(children: [
          Semantics(
              label: t.text('working'),
              child: const CircularProgressIndicator()),
          const SizedBox(height: AppSpacing.m),
          Text(t.text(creating ? 'creatingKey' : 'enrollingDevice'),
              style: theme.textTheme.titleMedium),
          if (s.notice != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.s),
              child: Text(t.message(s.notice!),
                  key: const Key('enrollment-notice')),
            ),
        ]),
      ),
      ..._keyLevel(),
    ];
  }

  /// While the device waits: the pairing code to compare with an active device, and the 24 hour text. Only against a Biatec OIDC that has the activation flow.
  List<Widget> _activationHelp(BuildContext context, EnrollmentState s) {
    if (!widget.config.inAppLogin) return const [];
    final strings = _strings;
    final theme = Theme.of(context);
    final code = s.record?.pairingCode;
    return [
      if (code != null) ...[
        const SizedBox(height: AppSpacing.m),
        Center(
          child: Column(children: [
            Text(strings.pairingTitle, style: theme.textTheme.titleMedium),
            Semantics(
              label: code.split('').join(' '),
              child: ExcludeSemantics(
                child: Text(spacedPairingCode(code),
                    key: const Key('pairing-code'),
                    style: theme.textTheme.displaySmall?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()])),
              ),
            ),
          ]),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(strings.pairingHelp, key: const Key('pairing-help')),
      ],
      const SizedBox(height: AppSpacing.m),
      Text(strings.waitingText, key: const Key('waiting-text')),
    ];
  }

  /// "Cancel this device": the pending enrollment is cancelled at Biatec OIDC and removed from this phone.
  List<Widget> _cancelThisDevice(BuildContext context) {
    if (!widget.config.inAppLogin || _controller.devices == null) {
      return const [];
    }
    final strings = _strings;
    final t = _t;
    return [
      const SizedBox(height: AppSpacing.l),
      OutlinedButton(
        key: const Key('cancel-this-device'),
        onPressed: () async {
          final messenger = ScaffoldMessenger.of(context);
          final yes = await confirmSheet(
            context,
            title: strings.cancelThisTitle,
            message: strings.cancelThisMessage,
            confirmLabel: strings.cancelThisConfirm,
            cancelLabel: strings.keep,
            confirmKey: const Key('confirm-cancel-this-device'),
            cancelKey: const Key('keep-this-device'),
            icon: Icons.phone_android,
          );
          if (!yes) return;
          final done = await _controller.cancelThisDevice();
          if (!done && mounted) {
            messenger.showSnackBar(SnackBar(
                content: Text(_controller.cancelError ??
                    t.text('cancelFailed'))));
          }
        },
        child: Text(strings.cancelThisDevice),
      ),
    ];
  }

  /// Why Biatec OIDC gives no answer about this device, when the user has to know.
  List<Widget> _waitingProblem() {
    final t = _t;
    final (title, message) = switch (_controller.waitingProblem) {
      null => (null, ''),
      WaitingProblem.notRecognised => (
          t.text('unknownDeviceTitle'),
          t.text('msgDeviceUnknown')
        ),
      WaitingProblem.proofRefused => (
          t.text('proofRefusedTitle'),
          t.text('msgDeviceProofRefused')
        ),
      WaitingProblem.keyUnavailable => (
          t.text('keyUnavailableTitle'),
          t.text('msgDeviceKeyUnavailable')
        ),
    };
    if (title == null) return const [];
    return [
      StatusBanner(
        key: const Key('waiting-problem'),
        severity: StatusSeverity.warning,
        title: title,
        message: message,
      ),
      const SizedBox(height: AppSpacing.m),
    ];
  }

  /// The way out when Biatec OIDC does not recognise this device or did not cancel it: the user decides to delete the enrollment here. Nothing else removes it.
  List<Widget> _removeFromThisDevice(BuildContext context) {
    final problem = _controller.waitingProblem;
    if (_controller.cancelError == null &&
        problem != WaitingProblem.notRecognised &&
        problem != WaitingProblem.keyUnavailable) {
      return const [];
    }
    final strings = _strings;
    return [
      const SizedBox(height: AppSpacing.m),
      OutlinedButton(
        key: const Key('remove-from-this-device'),
        onPressed: () async {
          final yes = await confirmSheet(
            context,
            title: strings.removeHereTitle,
            message: strings.removeHereMessage,
            confirmLabel: strings.removeHereConfirm,
            cancelLabel: strings.keep,
            confirmKey: const Key('confirm-remove-from-this-device'),
            cancelKey: const Key('keep-enrollment'),
            icon: Icons.phone_android,
          );
          if (yes) await _controller.removeFromThisDevice();
        },
        child: Text(strings.removeHere),
      ),
    ];
  }

  List<Widget> _recovery(BuildContext context) {
    final code = _controller.recoveryCodeToShow;
    if (code == null) {
      final err = _controller.recoveryCodeError;
      final t = _t;
      return [
        KeyedSubtree(
          key: const Key('step-recovery'),
          child: _title(context, t.text('recoveryTitle')),
        ),
        const SizedBox(height: AppSpacing.m),
        if (err == null)
          const Center(child: CircularProgressIndicator())
        else
          ErrorState(
            offline: isUnreachableError(err),
            title: t.text('recoveryLoadFailed'),
            message: t.message(err),
            retryLabel: t.text('tryAgain'),
            onRetry: _controller.loadRecoveryCode,
          ),
      ];
    }
    return [
      KeyedSubtree(
        key: const Key('step-recovery'),
        child: RecoveryCodeView(
          code: code,
          error: _controller.recoveryCodeError,
          onSaved: _controller.acknowledgeRecoveryCode,
        ),
      ),
    ];
  }

  List<Widget> _done(BuildContext context) {
    final theme = Theme.of(context);
    final t = _t;
    return [
      KeyedSubtree(
        key: const Key('step-done'),
        child: Column(children: [
          const ExcludeSemantics(
              child: Icon(Icons.check_circle_outline, size: 56)),
          const SizedBox(height: AppSpacing.m),
          Semantics(
            header: true,
            child: Text(t.text('doneTitle'),
                textAlign: TextAlign.center, style: theme.textTheme.titleLarge),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(t.text('doneText')),
        ]),
      ),
      ..._keyLevel(),
    ];
  }
}
