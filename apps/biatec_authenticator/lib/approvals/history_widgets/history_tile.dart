import 'package:material_ui/material_ui.dart';

import '../../theme.dart';
import '../history_store.dart';
import '../widgets/amount_text.dart';
import 'day_groups.dart';
import 'history_shown.dart';
import 'history_status.dart';
import 'history_texts.dart';

/// [s] as one spoken sentence: trimmed, and ending in exactly one of . ! ? (an empty text stays empty), so a text that already ends in a stop is not read with two.
String sentence(String s) {
  final t = s.trim();
  if (t.isEmpty) return '';
  return RegExp(r'[.!?]$').hasMatch(t) ? t : '$t.';
}

/// One recorded decision: its status (icon and word), what it was about, who asked and when. The whole card opens the receipt. A screen reader hears it as one button with everything in full.
class HistoryTile extends StatelessWidget {
  const HistoryTile({super.key, required this.entry, required this.onOpen});

  final HistoryEntry entry;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final format = DayFormat.of(context);
    final texts = HistoryTexts.of(format.locale);
    final time = clockText(entry.decidedAt);
    final summary = shownSummary(entry, format.locale);
    final who = shownClient(entry, format.locale);
    // The day is spoken too: a screen reader moving by item does not read the day heading with it.
    // Without a stop of its own: it sits mid-sentence, before the date.
    final client =
        who.trim().replaceFirst(RegExp(r'[.!?]+$'), '');
    final when = dayAndClock(entry.decidedAt, format);
    final spoken = [
      sentence(statusLabel(entry.decision, format.locale)),
      sentence(summary),
      // The date first: the client is a name from outside and is never read as a place to fill.
      sentence(client.isEmpty
          ? texts.text('spokenAt', {'when': when})
          : texts.text('spokenFrom', {'when': when, 'client': client})),
      texts.text('doubleTapReceipt'),
    ].where((s) => s.isNotEmpty).join(' ');
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        container: true,
        button: true,
        label: spoken,
        onTap: onOpen,
        excludeSemantics: true,
        child: InkWell(
          key: Key('history-${entry.authReqId}'),
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.m),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      StatusChip(decision: entry.decision),
                      const SizedBox(height: AppSpacing.s),
                      AmountText(summary,
                          style: theme.textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600)),
                      const SizedBox(height: AppSpacing.xs),
                      Text('$who · $time',
                          style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant)),
                    ]),
              ),
              const ExcludeSemantics(child: Icon(Icons.chevron_right)),
            ]),
          ),
        ),
      ),
    );
  }
}
