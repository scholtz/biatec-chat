import 'package:material_ui/material_ui.dart';

import '../l10n/formats.dart';
import '../theme.dart';
import 'amounts.dart';
import 'trust_strings.dart';

/// Above a field for an amount, where the keyboard does not cover it: the amount that will be used, as the app writes amounts everywhere, so nobody has to guess how `1500,5` was read. An empty line while the entry is not an amount, so that the field does not move under the user's finger.
class AmountUsed extends StatelessWidget {
  const AmountUsed(this.typed, {super.key});

  /// What the field holds.
  final String typed;

  /// The `scrollPadding` of the field below: when it is scrolled into view, this line comes with it.
  static EdgeInsets inView(BuildContext context) => EdgeInsets.fromLTRB(
      20, 56 + MediaQuery.textScalerOf(context).scale(40), 20, 20);

  @override
  Widget build(BuildContext context) {
    final amount = canonicalAmount(typed);
    final locale = Localizations.maybeLocaleOf(context);
    final style = Theme.of(context)
        .textTheme
        .bodyMedium
        ?.copyWith(fontWeight: FontWeight.w700);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.m),
      child: amount == null
          ? ExcludeSemantics(child: Text('', style: style))
          : Text(
              TrustStrings.of(locale).t('amountUsed',
                  {'amount': amountWithUnit(amount, 'EUR', locale)}),
              key: const Key('amount-used'),
              style: style),
    );
  }
}
