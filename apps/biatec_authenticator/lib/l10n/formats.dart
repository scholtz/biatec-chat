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

/// The symbols that stand beside a number without quotes: one word of at least three plain Latin letters, then letters and digits (`USDC`, `goBTC`, `EURS2`).
/// No punctuation: nothing it could add is worth a symbol that reads as a part of the number.
final _plainSymbol = RegExp(r'^[A-Za-z]{3}[A-Za-z0-9]*$');

/// Words of that form that make a number larger: a numeral in English or Slovak, or a prefix before a known currency (`kEUR`, `MUSDC`).
final _multiplier = RegExp(
    r'^(?:hundreds?|thousands?|millions?|billions?|trillions?|lakhs?|crores?|dozens?|sto|tis|tisic[a-z]*|mil|mio|mln|mld|bln|bil|bio|mrd|tsd|tril'
    r'|mili[oa][a-z]*|bili[oa][a-z]*|trili[oa][a-z]*|kilo|mega|giga|tera|times|krat'
    r'|(?:k|m|g|b|t|bn|mn|mm|mio|mil|mld|tis)(?:EUR|USD|GBP|CHF|CZK|JPY|BTC|ALGO|ETH|USDC|USDT|EURS|EURC|EURD))$',
    caseSensitive: false);

/// The symbol of an asset as a screen shows it. Whoever created the asset chose it, so everything but a plain word is put in quotes, and a character that cannot
/// be seen (a filler, a control or bidirectional character, an odd space) and a quotation mark of its own become a visible mark: `“\uFFFD000 U”`.
String symbolText(String symbol, [Locale? locale]) {
  if (_plainSymbol.hasMatch(symbol) && !_multiplier.hasMatch(symbol)) {
    return symbol;
  }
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
