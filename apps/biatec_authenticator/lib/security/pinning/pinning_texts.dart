import 'dart:ui';

import '../../l10n/texts.dart';
import 'pin_policy.dart';

/// What the user is told when a server's certificate was refused. One text per case the platform can tell apart, and never an offer to go on.
///
/// [PinningException.message] is the English text; a screen that got it as a string finds the case again with [caseOf].
class PinningTexts extends Texts {
  const PinningTexts._(super.values);

  static PinningTexts of([Locale? locale]) =>
      appLanguageIsSlovak(locale) ? sk : en;

  static String _key(PinDecision decision) => switch (decision) {
        PinDecision.expired => 'expired',
        PinDecision.notYetValid => 'notYetValid',
        PinDecision.wrongHost => 'wrongHost',
        _ => 'untrusted',
      };

  String refusal(PinDecision decision, String host) =>
      text(_key(decision), {'host': host});

  static final Map<String, RegExp> _patterns = {
    for (final e in en.values.entries)
      e.key: RegExp(
          '^${e.value.split('{host}').map(RegExp.escape).join(r'(\S+?)')}\$'),
  };

  /// The key and the host of an English [message] of this group, or null when it is something else.
  static (String, String)? caseOf(String message) {
    for (final e in _patterns.entries) {
      final m = e.value.firstMatch(message);
      if (m != null) return (e.key, m.group(1)!);
    }
    return null;
  }

  static const en = PinningTexts._({
    'untrusted':
        'The connection to {host} could not be verified, so nothing was sent. Something on this network may be answering in its place: try another network. If this keeps happening, update the app.',
    'wrongHost':
        'The server that answered for {host} has a certificate for another name, so nothing was sent. Try another network. If this keeps happening, tell your provider.',
    'expired':
        'By the clock of this device the certificate of {host} has expired, so nothing was sent. Check the date and time of this device. If they are right, the server has the problem: try again later.',
    'notYetValid':
        'By the clock of this device the certificate of {host} is not valid yet, so nothing was sent. The date or time is probably wrong: turn on the automatic date and time.',
  });

  static const sk = PinningTexts._({
    'untrusted':
        'Spojenie s {host} sa nepodarilo overiť, preto sa nič neodoslalo. Je možné, že v tejto sieti odpovedá niekto iný: skúste inú sieť. Ak sa to opakuje, aktualizujte aplikáciu.',
    'wrongHost':
        'Server, ktorý odpovedal za {host}, má certifikát na iný názov, preto sa nič neodoslalo. Skúste inú sieť. Ak sa to opakuje, oznámte to svojmu poskytovateľovi.',
    'expired':
        'Podľa hodín tohto zariadenia platnosť certifikátu {host} uplynula, preto sa nič neodoslalo. Skontrolujte dátum a čas zariadenia. Ak sú správne, problém je na strane servera: skúste to neskôr.',
    'notYetValid':
        'Podľa hodín tohto zariadenia certifikát {host} ešte neplatí, preto sa nič neodoslalo. Dátum alebo čas je pravdepodobne nesprávny: zapnite automatický dátum a čas.',
  });
}
