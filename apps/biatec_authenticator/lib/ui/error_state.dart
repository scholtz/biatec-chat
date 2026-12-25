import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'scrollable_center.dart';
import '../l10n/common_texts.dart';

/// Something failed: says what, and offers a retry when [onRetry] is given. [offline] changes the icon and wording for a missing connection.
class ErrorState extends StatelessWidget {
  const ErrorState({
    super.key,
    required this.message,
    this.title,
    this.offline = false,
    this.onRetry,
    this.retryLabel,
    this.actions = const [],
  });

  final String message;
  final String? title;
  final bool offline;
  final VoidCallback? onRetry;
  /// The text of the retry button; "Try again" in the language of the app when null.
  final String? retryLabel;

  /// Other ways on, in front of the retry.
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = CommonTexts.of(Localizations.maybeLocaleOf(context));
    return ScrollableCenter(
      child: Semantics(
        liveRegion: true,
        container: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(offline ? Icons.cloud_off : Icons.error_outline,
                size: 48,
                color: theme.colorScheme.error,
                semanticLabel: t.text(offline ? 'offline' : 'error')),
            const SizedBox(height: AppSpacing.m),
            Text(
                title ?? t.text(offline ? 'offlineTitle' : 'somethingWrong'),
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium),
            const SizedBox(height: AppSpacing.s),
            Text(message,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            for (final action in actions) ...[
              const SizedBox(height: AppSpacing.m),
              action,
            ],
            if (onRetry != null) ...[
              const SizedBox(height: AppSpacing.l),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: Text(retryLabel ?? t.text('tryAgain')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
