import 'dart:ui';

import '../l10n/texts.dart';

/// The messages of the device keys that a screen shows (T-251): approvals switched off, keys gone, a key in software, a signature that failed.
class KeyTexts extends Texts {
  const KeyTexts._(super.values);

  factory KeyTexts.of([Locale? locale]) => appLanguageIsSlovak(locale) ? sk : en;

  static const en = KeyTexts._({
    'invalidated':
        'The fingerprint or face settings on this phone changed, so approvals are switched off on this device. You can still deny requests. Enroll this device again to approve.',
    'missing': 'The device keys are gone from this phone. Enroll this device again.',
    'softwareKey':
        'This device\'s key is held in software, not in secure hardware, so it cannot approve. Approve on a device with secure hardware.',
    'cancelled': 'The biometric check was cancelled.',
    'couldNotSign': 'The device key could not sign. Try again.',
    'checkFailed': 'The biometric check did not succeed.',
    'unlockVault': 'Unlock your two-factor accounts',
    'cancelButton': 'Cancel',
    'lockedOutComputer': 'Too many tries. Wait a moment, then try again.',
    'lockedOut':
        'Too many tries. Wait a moment or unlock the phone with its PIN or passcode, then try again.',
    'noBiometrics':
        'No fingerprint or face is set up on this phone, or its sensor is not available.',
    'noScreen':
        'There is no screen to show the check on. Open the app and try again.',
    'promptActive':
        'Another approval prompt is already open. Close it, then try again.',
    'phoneLocked':
        'Your phone does not open the keys of this device right now. Lock the phone, unlock it with its PIN or your fingerprint, then try again.',
  });

  static const sk = KeyTexts._({
    'invalidated':
        'Nastavenia odtlačkov prstov alebo tváre sa v tomto telefóne zmenili, preto je schvaľovanie v tomto zariadení vypnuté. Žiadosti môžete naďalej zamietať. Ak chcete schvaľovať, zaregistrujte toto zariadenie znova.',
    'missing':
        'Kľúče zariadenia v tomto telefóne už nie sú. Zaregistrujte toto zariadenie znova.',
    'softwareKey':
        'Kľúč tohto zariadenia je uložený v softvéri, nie v zabezpečenom hardvéri, preto nemôže schvaľovať. Schvaľujte v zariadení so zabezpečeným hardvérom.',
    'cancelled': 'Biometrické overenie bolo zrušené.',
    'couldNotSign': 'Kľúču zariadenia sa nepodarilo podpísať. Skúste to znova.',
    'checkFailed': 'Biometrické overenie sa nepodarilo.',
    'unlockVault': 'Odomknúť dvojfaktorové účty',
    'cancelButton': 'Zrušiť',
    'lockedOutComputer': 'Priveľa pokusov. Počkajte chvíľu a skúste to znova.',
    'lockedOut':
        'Priveľa pokusov. Počkajte chvíľu alebo odomknite telefón PIN kódom či heslom a skúste to znova.',
    'noBiometrics':
        'V tomto telefóne nie je nastavený odtlačok prsta ani tvár, alebo nie je dostupný snímač.',
    'noScreen':
        'Overenie nemá na ktorej obrazovke prebehnúť. Otvorte aplikáciu a skúste to znova.',
    'promptActive':
        'Už je otvorená iná výzva na schválenie. Zatvorte ju a skúste to znova.',
    'phoneLocked':
        'Telefón teraz neotvorí kľúče tohto zariadenia. Zamknite telefón, odomknite ho PIN kódom alebo odtlačkom prsta a skúste to znova.',
  });
}
