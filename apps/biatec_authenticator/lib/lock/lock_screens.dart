import 'package:material_ui/material_ui.dart';

import '../security/settings_frame.dart' show confirmSheet;
import '../totp/vault/vault_key_store.dart' show VaultNewer, VaultNotOpening;
import '../theme.dart';
import '../totp/totp_texts.dart';
import '../update/update_guard.dart';
import '../ui/ui.dart';
import 'biometric_authenticator.dart';
import 'lock_controller.dart';
import 'lock_texts.dart';

/// The screen over a locked app: the name, one sentence and one button. It shows no count, name or code, and offers no other way in.
class LockScreen extends StatelessWidget {
  const LockScreen({super.key, required this.lock});

  final LockController lock;

  String? _problem(LockTexts t, BiometricOutcome? outcome) => switch (outcome) {
        BiometricOutcome.failed => t.text('failed'),
        BiometricOutcome.lockout => t.text('lockout'),
        BiometricOutcome.unavailable => t.text('unavailable'),
        BiometricOutcome.unclear => t.text('unclear'),
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    // A computer asks for Windows Hello or the app's PIN, not a fingerprint or a face.
    final desktop = theme.platform == TargetPlatform.windows ||
        theme.platform == TargetPlatform.macOS ||
        theme.platform == TargetPlatform.linux;
    return Scaffold(
      key: const Key('lock-screen'),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: lock,
          builder: (context, _) {
            final busy = lock.state == AppLockState.unlocking;
            final problem = _problem(t, lock.lastOutcome);
            return ScrollableCenter(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Center(child: BrandMark(size: 72)),
                  const SizedBox(height: AppSpacing.m),
                  Semantics(
                    header: true,
                    child: Text('Biatec Authenticator',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall),
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(t.text(desktop ? 'lockedDesktop' : 'locked'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge),
                  if (lock.integrityWarning.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.m),
                    StatusBanner(
                      key: const Key('integrity-warning'),
                      severity: StatusSeverity.warning,
                      title: t.text('integrityTitle'),
                      message: t.text('integrityDev'),
                    ),
                  ],
                  if (problem != null) ...[
                    const SizedBox(height: AppSpacing.m),
                    Semantics(
                      liveRegion: true,
                      child: StatusBanner(
                        key: const Key('lock-problem'),
                        severity: StatusSeverity.warning,
                        title: t.text('notUnlocked'),
                        message: problem,
                      ),
                    ),
                  ],
                  const SizedBox(height: AppSpacing.l),
                  FilledButton.icon(
                    key: const Key('unlock'),
                    onPressed: busy ? null : lock.unlock,
                    icon: const Icon(Icons.fingerprint),
                    label: Text(t.text(busy ? 'checking' : 'unlock')),
                  ),
                  if (lock.canGoOnWithoutKeys) ...[
                    const SizedBox(height: AppSpacing.s),
                    TextButton(
                      key: const Key('go-on-without-keys'),
                      onPressed: lock.goOnWithoutKeys,
                      child: Text(t.text('unclearGoOn')),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A phone with no enrolled strong biometric: how to enroll one, and nothing else. The app never falls back to a weaker lock.
class NoBiometricScreen extends StatelessWidget {
  const NoBiometricScreen({super.key, required this.lock});

  final LockController lock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    return Scaffold(
      key: const Key('no-biometric'),
      body: SafeArea(
        child: ScrollableCenter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(
                  child: Icon(Icons.fingerprint,
                      size: 64, color: theme.colorScheme.primary)),
              const SizedBox(height: AppSpacing.m),
              Semantics(
                header: true,
                child: Text(t.text('noBiometricTitle'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(t.text('noBiometricText')),
              const SizedBox(height: AppSpacing.m),
              Text(t.text('toUseIt')),
              const SizedBox(height: AppSpacing.xs),
              Text(t.text('step1')),
              Text(t.text('step2')),
              Text(t.text('step3')),
              Text(t.text('step4')),
              const SizedBox(height: AppSpacing.l),
              FilledButton.icon(
                key: const Key('check-again'),
                onPressed: lock.unlock,
                icon: const Icon(Icons.refresh),
                label: Text(t.text('checkAgain')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The phone's fingerprints or faces changed, so the hardware keys stopped working. Says what happened and what to do. Neither way on opens anything the old biometrics protected.
///
/// The same screen, with other words, for keys that still do not open after a restart ([withoutKeys]).
class BiometricsChangedScreen extends StatefulWidget {
  const BiometricsChangedScreen(
      {super.key,
      this.restoreBuilder,
      this.onContinue,
      this.withoutKeys = false,
      this.onTryAgain});

  /// Opens the restore-from-backup screen; null hides the action.
  final WidgetBuilder? restoreBuilder;

  /// Goes on without a backup: the accounts that cannot be opened are given up. False when the biometric was refused; null hides the action.
  final Future<bool> Function()? onContinue;

  /// The user chose to come here because the keys give no clear answer; whether the biometrics changed is not known.
  final bool withoutKeys;

  /// Back to the lock screen; null hides the action.
  final VoidCallback? onTryAgain;

  @override
  State<BiometricsChangedScreen> createState() =>
      _BiometricsChangedScreenState();
}

class _BiometricsChangedScreenState extends State<BiometricsChangedScreen> {
  bool _busy = false;

  /// What the last try to continue came to, or null.
  String? _problem;

  Future<void> _continue() async {
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    final yes = await confirmSheet(
      context,
      title: t.text('continueTitle'),
      message: t.text('continueText'),
      warning: t.text(widget.withoutKeys ? 'unclearWarning' : 'continueWarning'),
      confirmLabel: t.text('continueConfirm'),
      cancelLabel: t.text('back'),
      confirmKey: const Key('confirm-continue'),
      biometric: true,
      icon: Icons.warning_amber_rounded,
    );
    if (!yes || !mounted) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    String? problem;
    try {
      if (!await widget.onContinue!()) problem = 'continueFailed';
    } on Object catch (e) {
      // The same way out as on the lock screen.
      problem = e is KeysNotOpening || e is VaultNotOpening
          ? 'unclear'
          : e is VaultNewer
              ? 'vaultNewer'
              : 'continueFailed';
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _problem = problem;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    final restoreBuilder = widget.restoreBuilder;
    return Scaffold(
      key: const Key('biometrics-changed'),
      body: SafeArea(
        child: ScrollableCenter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(
                  child: Icon(Icons.warning_amber_rounded,
                      size: 64, color: theme.colorScheme.error)),
              const SizedBox(height: AppSpacing.m),
              Semantics(
                header: true,
                child: Text(t.text(widget.withoutKeys ? 'unclearTitle' : 'changedTitle'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(t.text(widget.withoutKeys ? 'unclearText' : 'changedText')),
              const SizedBox(height: AppSpacing.m),
              Text(t.text('whatToDo')),
              const SizedBox(height: AppSpacing.xs),
              Text(t.text('changedStep1')),
              Text(t.text('changedStep2')),
              if (restoreBuilder != null) ...[
                const SizedBox(height: AppSpacing.l),
                FilledButton.icon(
                  key: const Key('restore-from-backup'),
                  onPressed: _busy
                      ? null
                      : () => Navigator.of(context).push(
                          MaterialPageRoute<void>(builder: restoreBuilder)),
                  icon: const Icon(Icons.download),
                  label: Text(t.text('restoreFromBackup')),
                ),
              ],
              if (_problem != null) ...[
                const SizedBox(height: AppSpacing.m),
                Semantics(
                  liveRegion: true,
                  child: StatusBanner(
                    key: const Key('continue-problem'),
                    severity: StatusSeverity.warning,
                    title: t.text('notUnlocked'),
                    message: _problem == 'vaultNewer'
                        ? TotpTexts.of(Localizations.maybeLocaleOf(context)).text('vaultNewer')
                        : t.text(_problem!),
                  ),
                ),
              ],
              if (widget.onContinue != null) ...[
                const SizedBox(height: AppSpacing.s),
                TextButton(
                  key: const Key('continue-without-backup'),
                  onPressed: _busy ? null : _continue,
                  child: Text(t.text('continueConfirm')),
                ),
              ],
              if (widget.onTryAgain != null) ...[
                const SizedBox(height: AppSpacing.s),
                TextButton(
                  key: const Key('try-keys-again'),
                  onPressed: _busy ? null : widget.onTryAgain,
                  child: Text(t.text('unclearTryAgain')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The integrity check found that the phone cannot be trusted.
class CompromisedScreen extends StatelessWidget {
  const CompromisedScreen({super.key, required this.lock});

  final LockController lock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    return Scaffold(
      key: const Key('compromised'),
      body: SafeArea(
        child: ScrollableCenter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(
                  child: Icon(Icons.gpp_bad_outlined,
                      size: 64, color: theme.colorScheme.error)),
              const SizedBox(height: AppSpacing.m),
              Semantics(
                header: true,
                child: Text(t.text('compromisedTitle'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(t.text('compromisedText')),
              if (lock.canRecheckIntegrity) ...[
                const SizedBox(height: AppSpacing.l),
                OutlinedButton.icon(
                  key: const Key('integrity-recheck'),
                  onPressed: lock.recheckIntegrity,
                  icon: const Icon(Icons.refresh),
                  label: Text(t.text('checkAgain')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// This build is too old, or has expired. Says what to do and nothing else: no way in, no data.
class UpdateRequiredScreen extends StatelessWidget {
  const UpdateRequiredScreen({super.key, required this.lock});

  final LockController lock;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = LockTexts.of(Localizations.maybeLocaleOf(context));
    final store = t.text(Theme.of(context).platform == TargetPlatform.iOS ? 'storeApple' : 'storeGoogle');
    final expired = lock.updateReason == UpdateReason.expired;
    return Scaffold(
      key: const Key('update-required'),
      body: SafeArea(
        child: ScrollableCenter(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(
                  child: Icon(Icons.system_update,
                      size: 64, color: theme.colorScheme.primary)),
              const SizedBox(height: AppSpacing.m),
              Semantics(
                header: true,
                child: Text(t.text('updateTitle'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(t.text(expired ? 'updateExpired' : 'updateTooOld'), key: const Key('update-reason')),
              const SizedBox(height: AppSpacing.m),
              Text(t.text('updateHow', {'store': store})),
            ],
          ),
        ),
      ),
    );
  }
}
