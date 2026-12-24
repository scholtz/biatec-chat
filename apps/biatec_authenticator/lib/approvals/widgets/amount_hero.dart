import 'package:material_ui/material_ui.dart';

import '../../theme.dart';
import '../approval_texts.dart';
import 'amount_text.dart';

/// What the user is approving, large: the amount and its value in the user's currency. The two texts have every digit of the authorization details. A screen reader hears one sentence with both, in full.
class AmountHero extends StatelessWidget {
  const AmountHero({
    super.key,
    required this.amount,
    required this.fiat,
    this.amountKey = const Key('fact-amount'),
    this.fiatKey = const Key('fact-fiat'),
  });

  /// Already written for the language (`amountWithUnit`), for example `5000.000000 USDC`.
  final String amount;

  /// The same, for example `4500.00 EUR`.
  final String fiat;
  final Key amountKey;
  final Key fiatKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = ApprovalTexts.ofContext(context);
    return Semantics(
      container: true,
      label: t.text('youAreApprovingSpoken', {'amount': amount, 'fiat': fiat}), // l10n-ignore: both come written for the language
      child: ExcludeSemantics(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(t.text('youAreApproving'),
              style: theme.textTheme.labelLarge
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const SizedBox(height: AppSpacing.xs),
          AmountText(amount, // l10n-ignore: written by `amountWithUnit`
              textKey: amountKey,
              style: theme.textTheme.headlineMedium
                  ?.copyWith(fontWeight: FontWeight.w700)),
          AmountText(fiat, textKey: fiatKey, style: theme.textTheme.titleMedium),
        ]),
      ),
    );
  }
}
