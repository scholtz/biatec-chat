import 'dart:ui';

import 'texts.dart';

/// Texts that many screens share, the navigation, and the screens around the app (T-251).
class CommonTexts extends Texts {
  const CommonTexts._(super.values);

  factory CommonTexts.of([Locale? locale]) => appLanguageIsSlovak(locale) ? sk : en;

  static const en = CommonTexts._({
    'tryAgain': 'Try again',
    'offline': 'Offline',
    'error': 'Error',
    'offlineTitle': 'You are offline',
    'somethingWrong': 'Something went wrong',
    'offlineMessage': 'Showing the last known state. Requests can only be approved with a live connection.',
    'loading': 'Loading',
    'note': 'Note',
    'success': 'Success',
    'warning': 'Warning',
    'problem': 'Problem',
    'pendingCount': '{n} pending',
    'tab.codes': 'Codes',
    'tab.approvals': 'Approvals',
    'tab.history': 'History',
    'tab.devices': 'Devices',
    'tab.settings': 'Settings',
    'stuckTitle': 'Still checking this device',
    'stuckMessage': 'The secure storage on this device is slow to answer. Your enrollment is not lost.',
    'unreadableTitle': 'Could not read this device',
    'unreadableMessage':
        'The secure storage on this device did not open. Your enrollment is not lost. Try again, and restart the app if it keeps failing.',
    'damagedTitle': 'The saved data on this device is damaged',
    'damagedMessage':
        'The app cannot read what it saved on this device, your enrollment included. Nothing was deleted. Restart the device and try again. If that does not help, set up the app again.',
    'damagedStays': 'The damaged data could not be deleted: another program may be using it. Restart the device and try again.',
    'damagedAction': 'Set up the app again',
    'damagedConfirmTitle': 'Delete the damaged data?',
    'damagedConfirmText':
        'The enrollment of this device, the history and the settings of the app are deleted. Then you sign in and enroll this device again. Without another active device of yours that activates it, this can take 24 hours.',
    'damagedConfirm': 'Delete and set up again',
    'recoveryTitle': 'Save your recovery code',
    'recoveryMessage': 'It is shown once and lets you replace this device if it is lost.',
    'showCode': 'Show code',
    'releasedTitle': 'Enroll this phone again',
    'releasedMessage': 'The fingerprints or faces on this phone changed, so it can no longer approve and your history is hidden. Your two-factor codes work as before.',
    'releasedWithoutKeys': 'You went on without the keys that this phone no longer opened, so it can no longer approve and your history is hidden. The two-factor codes that are on this phone work as before.',
    'releasedAction': 'Enroll again',
    'enrollAgainText': 'You sign in again and this phone gets new keys. If you sign in as the same person, your history comes back. Until this phone is active, the app shows the enrollment instead of your two-factor codes; without another active device of yours that activates it, this can take 24 hours. The codes stay on this phone.',
    'notNow': 'Not now',
    'newRequest': 'New approval request',
    'open': 'Open',
    'cannotStart': 'This build cannot start',
    'mockNotice': 'Mock Biatec OIDC · {url}',
  });

  static const sk = CommonTexts._({
    'tryAgain': 'Skúsiť znova',
    'offline': 'Offline',
    'error': 'Chyba',
    'offlineTitle': 'Ste offline',
    'somethingWrong': 'Niečo sa pokazilo',
    'offlineMessage':
        'Zobrazuje sa posledný známy stav. Žiadosti sa dajú schváliť iba s pripojením na internet.',
    'loading': 'Načítava sa',
    'note': 'Poznámka',
    'success': 'Hotovo',
    'warning': 'Upozornenie',
    'problem': 'Problém',
    'pendingCount': 'Čakajúce: {n}',
    'tab.codes': 'Kódy',
    'tab.approvals': 'Schválenia',
    'tab.history': 'História',
    'tab.devices': 'Zariadenia',
    'tab.settings': 'Nastavenia',
    'stuckTitle': 'Zariadenie sa stále kontroluje',
    'stuckMessage': 'Zabezpečené úložisko tohto zariadenia odpovedá pomaly. Vaša registrácia sa nestratila.',
    'unreadableTitle': 'Údaje v zariadení sa nepodarilo prečítať',
    'unreadableMessage':
        'Zabezpečené úložisko tohto zariadenia sa neotvorilo. Vaša registrácia sa nestratila. Skúste to znova, a ak to stále nepôjde, reštartujte aplikáciu.',
    'damagedTitle': 'Uložené údaje v tomto zariadení sú poškodené',
    'damagedMessage':
        'Aplikácia nedokáže prečítať, čo si v tomto zariadení uložila, ani vašu registráciu. Nič sa neodstránilo. Reštartujte zariadenie a skúste to znova. Ak to nepomôže, nastavte aplikáciu odznova.',
    'damagedStays': 'Poškodené údaje sa nepodarilo odstrániť, možno ich používa iný program. Reštartujte zariadenie a skúste to znova.',
    'damagedAction': 'Nastaviť aplikáciu odznova',
    'damagedConfirmTitle': 'Odstrániť poškodené údaje?',
    'damagedConfirmText':
        'Odstráni sa registrácia tohto zariadenia, história a nastavenia aplikácie. Potom sa prihlásite a zariadenie znova zaregistrujete. Bez iného vášho aktívneho zariadenia, ktoré ho aktivuje, to môže trvať 24 hodín.',
    'damagedConfirm': 'Odstrániť a nastaviť odznova',
    'recoveryTitle': 'Uložte si obnovovací kód',
    'recoveryMessage':
        'Zobrazí sa iba raz a umožní vám nahradiť toto zariadenie, ak ho stratíte.',
    'showCode': 'Zobraziť kód',
    'releasedTitle': 'Znova zaregistrujte tento telefón',
    'releasedMessage': 'Odtlačky prstov alebo tvár v tomto telefóne sa zmenili, preto už nemôže schvaľovať a vaša história je skrytá. Dvojfaktorové kódy fungujú ako predtým.',
    'releasedWithoutKeys': 'Pokračovali ste bez kľúčov, ktoré tento telefón už neotváral, preto už nemôže schvaľovať a vaša história je skrytá. Dvojfaktorové kódy, ktoré sú v tomto telefóne, fungujú ako predtým.',
    'releasedAction': 'Znova zaregistrovať',
    'enrollAgainText': 'Znova sa prihlásite a tento telefón dostane nové kľúče. Ak sa prihlásite ako tá istá osoba, vaša história sa vráti. Kým telefón nebude aktívny, aplikácia namiesto dvojfaktorových kódov zobrazuje registráciu; bez iného vášho aktívneho zariadenia, ktoré ho aktivuje, to môže trvať 24 hodín. Kódy zostanú v tomto telefóne.',
    'notNow': 'Teraz nie',
    'newRequest': 'Nová žiadosť o schválenie',
    'open': 'Otvoriť',
    'cannotStart': 'Túto verziu nemožno spustiť',
    'mockNotice': 'Testovací Biatec OIDC · {url}',
  });
}
