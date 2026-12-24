import 'package:material_ui/material_ui.dart';

/// An amount in large letters whose number always stands on one line.
///
/// A number that is wider than the screen would break inside its digits, and the second line would read as an amount of its own
/// (`18 446 744 073 709,5516` / `15 USDC`). So the letters get smaller until the number fits; only the unit may go to the next line. Any text that does not start
/// with a digit is an ordinary text.
class AmountText extends StatelessWidget {
  const AmountText(this.text, {super.key, this.textKey, this.style});

  /// Written by `amountWithUnit`: the first ordinary space is the one between the number and the unit.
  final String text;
  final Key? textKey;
  final TextStyle? style;

  /// Below this size, as it is shown, nobody can read it, so a number that long breaks after all. The largest amount of an Algorand asset fits well above it.
  static const _smallest = 8.0;

  @override
  Widget build(BuildContext context) {
    if (!text.startsWith(RegExp('[0-9]'))) {
      return Text(text, key: textKey, style: style);
    }
    return LayoutBuilder(
      builder: (context, box) => Text(text, key: textKey, style: _fitting(context, box.maxWidth)),
    );
  }

  TextStyle _fitting(BuildContext context, double width) {
    var shown = DefaultTextStyle.of(context).style.merge(style);
    final number = text.split(' ').first;
    final scaler = MediaQuery.textScalerOf(context);
    // The scale of the user's font size is not linear, so the size is found in a few steps.
    for (var i = 0; i < 8; i++) {
      final painter = TextPainter(
        text: TextSpan(text: number, style: shown),
        textDirection: Directionality.of(context),
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final needed = painter.width;
      painter.dispose();
      final size = shown.fontSize ?? 14;
      if (needed <= width || scaler.scale(size) <= _smallest) break;
      shown = shown.copyWith(fontSize: size * width / needed * 0.99);
    }
    return shown;
  }
}
