import 'package:material_ui/material_ui.dart';

import '../l10n/formats.dart';
import '../theme.dart';
import 'amounts.dart';
import 'trust_strings.dart';

/// Under a field for an amount: the amount that will be used, as the app writes amounts everywhere, so nobody has to guess how `1500,5` was read. Nothing while the entry is not an amount.
class AmountUsed extends StatelessWidget {
  const AmountUsed(this.typed, {super.key});

  /// What the field holds.
  final String typed;

  @override
  Widget build(BuildContext context) {
    final amount = canonicalAmount(typed);
    if (amount == null) return const SizedBox.shrink();
    final locale = Localizations.maybeLocaleOf(context);
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: Text(
          TrustStrings.of(locale).t('amountUsed',
              {'amount': amountWithUnit(amount, 'EUR', locale)}),
          key: const Key('amount-used'),
          style: Theme.of(context)
              .textTheme
              .bodyMedium
              ?.copyWith(fontWeight: FontWeight.w700)),
    );
  }
}
