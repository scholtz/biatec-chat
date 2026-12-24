import 'dart:ui';

import '../text/text_rules.dart' show unseenMark, visibleText;
import 'texts.dart';

/// How amounts and dates are written on a screen (T-251). For showing only: a value that is signed, hashed, compared, stored, sent or typed into a
/// field never goes through here.

/// The amounts of the protocol: a plain decimal string (`decimalString` of the consent schemas).
final _decimal = RegExp(r'^(0|[1-9][0-9]*)(?:\.([0-9]+))?$');

/// Between the groups of three digits: a no-break space, so an amount is never split over two lines as if it were two numbers.
const _groupSpace = '\u00A0';

/// [amount], a decimal string such as `1500.000000`, in the language of [locale] (the device's when null): `1 500,000000` in Slovak, unchanged in English
/// (no thousands separator, so it cannot be mistaken for a decimal comma).
///
/// Works on the digits of the string: nothing is parsed to a number, and every digit stays, the last zeros too. What is not such a string is shown as it came.
String amountText(String amount, [Locale? locale]) {
  if (!appLanguageIsSlovak(locale)) return amount;
  final m = _decimal.firstMatch(amount);
  if (m == null) return amount;
  final whole = m.group(1)!;
  final grouped = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) grouped.write(_groupSpace);
    grouped.write(whole[i]);
  }
  final fraction = m.group(2);
  return fraction == null ? '$grouped' : '$grouped,$fraction';
}

/// [amount] and its [unit] (a currency or the symbol of an asset): `1 500,00 EUR`.
///
/// Whoever creates an asset chooses its symbol, so it is written by [symbolText]: `5` of an asset called `000 USDC`, `k USDC` or `M` does not read as five
/// thousand or five million.
String amountWithUnit(String amount, String unit, [Locale? locale]) =>
    '${amountText(amount, locale)} ${symbolText(unit, locale)}';

/// The symbols and currencies that stand beside a number without quotes, in exactly this case. A short list, so that no other name can read as a part of the
/// number (`OOOUSDC`, `k USDC`, `mln`). It says nothing about the asset: anybody can create one called `USDC`, and only the asset id tells them apart.
const _unquoted = {
  'ALGO', 'USDC', 'USDT', 'USDt', 'EURC', 'EURD', 'EURS', 'BTC', 'ETH', 'goBTC', 'goETH', //
  'EUR', 'USD', 'GBP', 'CHF', 'CZK',
};

/// The symbol of an asset, or a currency, as a screen shows it. Whoever created the asset chose the symbol, so every one that is not in [_unquoted] is put in
/// quotes. They mark where the name starts and ends and are no warning. A character that cannot be seen (a filler, a control or bidirectional character, an
/// odd space) and a quotation mark of its own become a visible mark: `“\uFFFD000 U”`.
String symbolText(String symbol, [Locale? locale]) {
  if (_unquoted.contains(symbol)) return symbol;
  return quotedText(
      visibleText(symbol).replaceAll(RegExp('["“”„‟«»]'), unseenMark), locale);
}

/// [text] in the quotation marks of the language: `„text“` in Slovak, `“text”` in English.
String quotedText(String text, [Locale? locale]) =>
    appLanguageIsSlovak(locale) ? '„$text“' : '“$text”';

/// [date], a calendar date such as `2026-10-20` (no time and no time zone), as `20. 10. 2026` in Slovak and unchanged in English. What is not such a date is
/// shown as it came.
String isoDateText(String date, [Locale? locale]) {
  final m = RegExp(r'^([0-9]{4})-([0-9]{2})-([0-9]{2})$').firstMatch(date);
  if (m == null || !appLanguageIsSlovak(locale)) return date;
  return _slovakDate(
      int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
}

/// [time] in the device's time zone: `20. 10. 2026 14:30` in Slovak, `2026-10-20 14:30` in English.
String whenText(DateTime time, [Locale? locale]) {
  final l = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final date = appLanguageIsSlovak(locale)
      ? _slovakDate(l.year, l.month, l.day)
      : '${l.year}-${two(l.month)}-${two(l.day)}';
  return '$date ${two(l.hour)}:${two(l.minute)}';
}

String _slovakDate(int year, int month, int day) =>
    '$day.$_groupSpace$month.$_groupSpace$year';
