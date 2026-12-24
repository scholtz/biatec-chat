import 'dart:ui';

import 'package:biatec_authenticator/approvals/consent_request.dart';
import 'package:biatec_authenticator/enrollment/enrollment_controller.dart';
import 'package:biatec_authenticator/enrollment/enrollment_strings.dart';
import 'package:biatec_authenticator/l10n/formats.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _sk = Locale('sk');
const _en = Locale('en');
const _s = '\u00A0';

void main() {
  test('a Slovak amount has a decimal comma and groups of three, and every digit', () {
    for (final (amount, shown) in [
      ('0', '0'),
      ('0.00', '0,00'),
      ('7', '7'),
      ('999', '999'),
      ('999.99', '999,99'),
      ('1000', '1${_s}000'),
      ('1250.50', '1${_s}250,50'),
      ('1500.000000', '1${_s}500,000000'),
      ('12345', '12${_s}345'),
      ('123456', '123${_s}456'),
      ('1234567.1', '1${_s}234${_s}567,1'),
      ('0.000001', '0,000001'),
      // A third decimal is never read as thousands: the comma is only ever the decimal comma.
      ('1.500', '1,500'),
      ('0.1234567890123456789', '0,1234567890123456789'),
      // More digits than a double (or an int) can hold.
      ('99999999999999999999.9999999999999999999', '99${_s}999${_s}999${_s}999${_s}999${_s}999${_s}999,9999999999999999999'),
      ('9007199254740993', '9${_s}007${_s}199${_s}254${_s}740${_s}993'),
    ]) {
      expect(amountText(amount, _sk), shown);
      expect(amountText(amount, _en), amount, reason: 'English shows it as received');
      expect(amountText(amount, _sk).replaceAll(_s, '').replaceAll(',', '.'), amount, reason: 'nothing is lost');
    }
  });

  test('two different amounts never look the same', () {
    const amounts = ['1', '1.0', '10', '100', '1000', '1.000', '1000.0', '1000000', '1000.000', '0.001', '0.0010', '10.00', '100.0'];
    expect({for (final a in amounts) amountText(a, _sk)}, hasLength(amounts.length));
    expect({for (final a in amounts) amountText(a, _en)}, hasLength(amounts.length));
  });

  test('what is not a plain decimal is shown as it came', () {
    for (final odd in ['', '1,500', '007', '.5', '5.', '1e6', '-5', '+5', ' 5', '1 000', '٣', 'NaN', '5.5.5', '5\n']) {
      expect(amountText(odd, _sk), odd);
      expect(amountText(odd, _en), odd);
    }
  });

  test('the symbol of an asset cannot make the amount look larger', () {
    expect(amountWithUnit('5', 'USDC', _sk), '5 USDC');
    expect(amountWithUnit('5', 'USDC', _en), '5 USDC');
    expect(amountWithUnit('5', '000 USDC', _sk), '5 „000 USDC“');
    expect(amountWithUnit('5', '000 USDC', _en), '5 “000 USDC”');
    for (final symbol in ['.5 X', ',5 X', '-X', '\u0660X', '']) {
      expect(amountWithUnit('5', symbol, _sk), '5 „$symbol“');
    }
    // A word or a letter that reads as a larger number, also in front of a known symbol.
    for (final symbol in ['k', 'M', 'G', 'k USDC', 'M USDC', 'mil', 'MIL', 'tis', 'mld', 'million', 'thousand', 'milion', 'kEUR', 'MUSDC', 'mioEUR', 'e6', 'x1000', 'E9']) {
      expect(amountWithUnit('5', symbol, _sk), '5 „$symbol“');
      expect(amountWithUnit('5', symbol, _en), '5 “$symbol”');
    }
    // Letters that only look Latin, and letters of another script, are quoted: no list can tell what they read as.
    for (final symbol in ['\u041C', 'USD\u0421', 'тыс', '百万', 'ⅯUSD', 'ＵＳＤＣ']) {
      expect(amountWithUnit('5', symbol, _en), '5 “$symbol”');
    }
    // Letters that look like digits, and words for a number.
    for (final symbol in ['OOOUSDC', 'IOOO', 'lOO', 'mln', 'mill', 'thou', 'grand']) {
      expect(amountWithUnit('5', symbol, _sk), '5 „$symbol“');
      expect(amountWithUnit('5', symbol, _en), '5 “$symbol”');
    }
  });

  test('only the listed symbols stand without quotes, in exactly their case', () {
    const listed = ['ALGO', 'USDC', 'USDT', 'USDt', 'EURC', 'EURD', 'EURS', 'BTC', 'ETH', 'goBTC', 'goETH', 'EUR', 'USD', 'GBP', 'CHF', 'CZK'];
    for (final symbol in listed) {
      expect(amountWithUnit('5', symbol, _sk), '5 $symbol');
      expect(amountWithUnit('5', symbol, _en), '5 $symbol');
      for (final other in [symbol.toLowerCase(), symbol.toUpperCase(), '$symbol ', ' $symbol', '${symbol}2', '$symbol\n']) {
        if (!listed.contains(other)) expect(symbolText(other, _en), startsWith('“'), reason: other);
      }
    }
    // Ordinary names that are not listed: the quotes only mark where the name starts and ends.
    for (final symbol in ['MILK', 'VOTE', 'gALGO', 'xUSD']) {
      expect(amountWithUnit('5', symbol, _sk), '5 „$symbol“');
    }
  });

  test('what cannot be seen in a symbol is shown as a mark', () {
    const mark = '\uFFFD';
    for (final hidden in [
      '\u3164', '\u115F', '\u1160', '\uFFA0', '\u2800', // fillers that count as letters or symbols
      '\u200B', '\u200D', '\u2060', '\uFEFF', '\u00AD', // zero width
      '\u202E', '\u2066', '\u200F', // direction
      '\n', '\t', '\u0000', '\u0085', '\u2028', '\u00A0', '\u202F', '\u3000', // control characters and odd spaces
      '\uE000', '\uDB40\uDC41', '\uD800', // private use, a tag, half a pair
      '\u0338', '  ', // a mark under which no letter stands, a run of spaces
      '”', '“', '"', // its own quotation marks
    ]) {
      expect(amountWithUnit('5', '${hidden}000 U', _en), '5 “${mark}000 U”', reason: hidden.runes.map((r) => r.toRadixString(16)).join(' '));
      expect(symbolText('USD${hidden}C', _en), isNot('USD${hidden}C'));
    }
    expect(amountWithUnit('5', '${_s}000 X', _sk), '5 „${mark}000 X“');
  });

  test('dates and times', () {
    expect(isoDateText('2026-12-03', _sk), '3.${_s}12.${_s}2026');
    expect(isoDateText('2026-12-03', _en), '2026-12-03');
    expect(isoDateText('soon', _sk), 'soon');
    final when = DateTime(2026, 12, 3, 4, 5);
    expect(whenText(when, _sk), '3.${_s}12.${_s}2026 04:05');
    expect(whenText(when, _en), '2026-12-03 04:05');
    expect(whenText(when.toUtc(), _sk), whenText(when, _sk), reason: 'in the time zone of the device');
  });

  test('the amounts of a transaction follow the language, what was received does not change', () {
    final json = <String, Object?>{
      'type': 'biatec_transaction',
      'network': 'algorand-mainnet',
      'group_hash': 'H',
      'sender': 'S',
      'transfers': [
        {
          'receiver': 'R',
          'asset': {'id': '1', 'symbol': 'USDC', 'decimals': 6},
          'amount': '1500.000000',
          'fiat_value': {'amount': '1400.50', 'currency': 'EUR'},
        }
      ],
      'applications': const <Object?>[],
      'value_known': true,
      'fiat_value': {'amount': '1400.50', 'currency': 'EUR'},
      'origin': 'https://a.example',
    };
    final d = TransactionDetail.fromJson(json);
    expect(d.headlineIn(_sk), '1${_s}500,000000 USDC');
    expect(d.valueTextIn(_sk), '1${_s}400,50 EUR');
    expect(d.headlineIn(_en), '1500.000000 USDC');
    expect(d.valueTextIn(_en), '1400.50 EUR');
    expect(d.group!.transfers.single.amount, '1500.000000');
    expect(d.group!.total!.amount, '1400.50');
  });

  test('a default device name is English on the wire and in the language of the device that shows it', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final (platform, sent, shown) in [
      (TargetPlatform.android, 'Android phone', 'telefón s Androidom'),
      (TargetPlatform.iOS, 'iPhone', 'iPhone'),
      (TargetPlatform.windows, 'Windows computer', 'počítač s Windows'),
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(EnrollmentController.defaultDeviceName, sent);
      expect(EnrollStrings.sk.deviceName(sent), shown);
      expect(EnrollStrings.en.deviceName(sent), sent);
    }
    debugDefaultTargetPlatformOverride = null;
    expect(EnrollStrings.sk.deviceName(null), 'nové zariadenie');
    expect(EnrollStrings.sk.deviceName('Testovací mobil'), 'Testovací mobil');
  });
}
