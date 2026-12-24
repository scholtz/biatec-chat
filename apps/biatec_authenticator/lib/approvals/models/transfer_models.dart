/// The parts of a protocol 1.1 `biatec_transaction` detail: the outgoing
/// transfers, the applications and the EUR value. Parsed strictly: anything
/// the card could not show faithfully throws [FormatException].
library;

import 'dart:ui' show Locale;

import '../../l10n/formats.dart';
import '../../text/text_rules.dart' show visibleText;

/// `decimalString` of the schemas.
final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]*)(\.[0-9]+)?$');

/// [v] when it is a text the card can draw as it is: not empty, and no character in it that cannot be seen.
String shownText(Object? v, String where) {
  if (v is! String || v.isEmpty || visibleText(v) != v) {
    throw FormatException('detail: $where');
  }
  return v;
}

/// [v] when it is a decimal string of the protocol, never a number.
String decimalText(Object? v, String where) {
  if (v is! String || !_decimal.hasMatch(v)) {
    throw FormatException('detail: $where');
  }
  return v;
}

/// An amount in a currency, as the decimal string received. [textIn] is what a screen shows.
class FiatValue {
  const FiatValue({required this.amount, required this.currency});

  final String amount;
  final String currency;

  /// The amount as a screen shows it, in the language of [locale] (the device's when null).
  String textIn(Locale? locale) => amountWithUnit(amount, currency, locale);

  @override
  String toString() => '$amount $currency'; // l10n-ignore: for logs and tests, not a screen

  static FiatValue fromJson(Object? json, String where) {
    if (json is! Map) throw FormatException('detail: $where');
    // The limits and the threshold are in EUR, and so is every value of the schema.
    if (json['currency'] != 'EUR') throw FormatException('detail: $where');
    return FiatValue(
        amount: decimalText(json['amount'], where), currency: 'EUR');
  }
}

class AssetRef {
  const AssetRef(
      {required this.id, required this.symbol, required this.decimals});

  final String id;
  final String symbol;
  final int decimals;
}

/// One payment or asset transfer the sender sends out.
class TransferEntry {
  const TransferEntry({
    required this.receiver,
    required this.asset,
    required this.amount,
    this.fiat,
  });

  final String receiver;
  final AssetRef asset;

  /// Decimal string. A screen shows every digit of it (`amountText`).
  final String amount;

  /// Absent when the transfer could not be priced.
  final FiatValue? fiat;

  static TransferEntry fromJson(Object? json) {
    if (json is! Map) throw const FormatException('detail: transfer');
    final asset = json['asset'];
    if (asset is! Map) throw const FormatException('detail: transfer');
    // Whoever creates an asset chooses its symbol, so an odd one is not refused: the card shows what cannot be seen in it (`symbolText`).
    final symbol = asset['symbol'];
    final decimals = asset['decimals'];
    if (symbol is! String ||
        symbol.isEmpty ||
        decimals is! int ||
        decimals < 0 ||
        decimals > 19) {
      throw const FormatException('detail: transfer asset');
    }
    return TransferEntry(
      receiver: shownText(json['receiver'], 'transfer receiver'),
      asset: AssetRef(
          id: shownText(asset['id'], 'transfer asset'),
          symbol: symbol,
          decimals: decimals),
      amount: decimalText(json['amount'], 'transfer amount'),
      // A member that is there and null is not one that is absent: it would be signed.
      fiat: json.containsKey('fiat_value')
          ? FiatValue.fromJson(json['fiat_value'], 'transfer fiat_value')
          : null,
    );
  }
}

/// One application the group calls. [trusted] is true only when the user
/// trusted it for this client on their own phone.
class ApplicationEntry {
  const ApplicationEntry({required this.id, required this.trusted});

  final String id;
  final bool trusted;

  static ApplicationEntry fromJson(Object? json) {
    if (json is! Map) throw const FormatException('detail: application');
    final id = json['id'];
    final trusted = json['trusted'];
    // 0 is the creation of an application, which nobody can have trusted.
    if (id is! int || id < 0 || trusted is! bool || (id == 0 && trusted)) {
      throw const FormatException('detail: application');
    }
    return ApplicationEntry(id: '$id', trusted: trusted);
  }
}

/// The 1.1 members of a transaction detail.
class GroupFacts {
  const GroupFacts({
    required this.transfers,
    required this.applications,
    required this.valueKnown,
    required this.total,
    required this.origin,
  });

  final List<TransferEntry> transfers;
  final List<ApplicationEntry> applications;
  final bool valueKnown;

  /// Present exactly when [valueKnown].
  final FiatValue? total;
  final String origin;

  static GroupFacts fromJson(Map<String, Object?> json) {
    final transfers = json['transfers'];
    final applications = json['applications'];
    final known = json['value_known'];
    if (transfers is! List ||
        transfers.length > 16 ||
        applications is! List ||
        applications.length > 16 ||
        // A group that moves nothing and calls nothing is not one the card can describe.
        transfers.length + applications.length == 0 ||
        known is! bool) {
      throw const FormatException('detail: transfers, applications or value');
    }
    // fiat_value is present exactly when value_known is.
    if (json.containsKey('fiat_value') != known) {
      throw const FormatException('detail: fiat_value and value_known differ');
    }
    final outgoing = [for (final t in transfers) TransferEntry.fromJson(t)];
    final called = [for (final a in applications) ApplicationEntry.fromJson(a)];
    // A known value covers all of it: every transfer is priced and every application is trusted.
    if (known &&
        (outgoing.any((t) => t.fiat == null) || called.any((a) => !a.trusted))) {
      throw const FormatException('detail: value_known');
    }
    return GroupFacts(
      transfers: outgoing,
      applications: called,
      valueKnown: known,
      total:
          known ? FiatValue.fromJson(json['fiat_value'], 'fiat_value') : null,
      origin: shownText(json['origin'], 'origin'),
    );
  }
}
