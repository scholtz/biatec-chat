import 'package:biatec_authenticator/approvals/widgets/amount_text.dart';
import 'package:biatec_authenticator/l10n/formats.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// T-251: a number that breaks inside its digits leaves a second line that reads as another amount.
void main() {
  // The largest amount of an Algorand asset, with 6 decimals, with 19 and with none.
  const largest = ['18446744073709.551615', '1.8446744073709551615', '18446744073709551615'];

  Future<(int, double)> linesOfNumber(WidgetTester tester, String text, double scale) async {
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 260, child: AmountText(text, textKey: const Key('t'), style: const TextStyle(fontSize: 24))),
        ),
      ),
    ));
    final paragraph = tester.renderObject<RenderParagraph>(find.descendant(of: find.byKey(const Key('t')), matching: find.byType(RichText)));
    final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: text.indexOf(' ')));
    return ({for (final b in boxes) b.top.round()}.length, tester.widget<Text>(find.byKey(const Key('t'))).style!.fontSize!);
  }

  for (final scale in [1.0, 1.3, 2.0]) {
    testWidgets('the number stands on one line at a font size of $scale', (tester) async {
      for (final amount in largest) {
        for (final language in ['sk', 'en']) {
          final (lines, _) = await linesOfNumber(tester, amountWithUnit(amount, 'USDC', Locale(language)), scale);
          expect(lines, 1, reason: '$amount $language');
        }
      }
    });
  }

  testWidgets('an amount that fits keeps its size, and a text that is no amount is left alone', (tester) async {
    expect((await linesOfNumber(tester, '5 USDC', 1)).$2, 24);
    expect((await linesOfNumber(tester, 'Zmena limitov', 1)).$2, 24);
  });
}
