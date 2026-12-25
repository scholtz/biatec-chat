import 'dart:ui';

import '../l10n/texts.dart';

/// The texts of the Privacy screen, its inventory ([DataItem] names its texts by key) and the steps of the erase (T-251). English and Slovak.
class PrivacyTexts extends Texts {
  const PrivacyTexts._(super.values);

  /// The texts for [locale] (the phone's language when null).
  factory PrivacyTexts.of([Locale? locale]) =>
      appLanguageIsSlovak(locale) ? sk : en;

  static const en = PrivacyTexts._({
    // The screen.
    'title': 'Privacy',
    'intro':
        'Biatec Authenticator collects only what it needs to work. This is all of it.',
    'stored': 'Stored on this phone',
    'sentBiatec': 'Sent to Biatec OIDC',
    'sentPush': 'Sent to the push service',
    'never': 'Never collected',
    'erase': 'Erase',
    'eraseBody':
        'Removes what the list above says is stored on this phone, except the oldest version Biatec OIDC accepts: that stays on this phone. It cannot remove backup files that you saved or sent somewhere: delete those yourself. It does not remove what Biatec OIDC holds about your account, including its record of this device.',
    'refusedTitle': 'Nothing was erased',
    'refusedBody':
        'The check of your fingerprint, your face or the PIN of this app did not pass.',
    'incompleteTitle': 'Some data could not be removed',
    'incompleteBody':
        '{failed}. Try again. On Android, uninstalling the app also removes the rest; on an iPhone and on a Windows computer, keys and saved data can stay even after that.',
    'erasing': 'Erasing',
    'eraseButton': 'Erase everything on this phone',
    'confirmTitle': 'Erase everything on this phone?',
    'confirmBody':
        'This removes your two-factor accounts, the device key, your enrollment, your approval history and your settings from this phone, and signs the device out. The app goes back to the start.',
    'confirmWarning':
        'This cannot be undone. Without a backup file and its passphrase you lose your two-factor accounts: you will have to set them up again at each service, and some may not let you sign in without a code. This device can no longer approve until you enroll it again. Biatec OIDC keeps its record of it.',
    'confirmErase': 'Erase everything',
    'keepData': 'Keep my data',
    // Stored on this phone.
    'accounts.title': 'Your two-factor accounts',
    'accounts.text':
        'The service, the account name and the settings of each account are in a file in the app\'s private folder. The secret key of each one is encrypted. A key in the phone\'s secure hardware protects it, so it can be read on this phone only, after your fingerprint or face. The secret keys are not shown again. They leave the phone only in a backup file that you make yourself, encrypted with your passphrase.',
    'backups.title': 'Copies of backup files',
    'backups.text':
        'When you make or restore a backup, a copy of the encrypted file is in the app\'s temporary folder. A copy that was shared is deleted when you open the app an hour or more later, any other as soon as it is no longer needed. The file that you saved or sent somewhere is yours: the app cannot find or delete it.',
    'deviceKey.title': 'The device key',
    'deviceKey.text':
        'The key that signs your approvals. It is made in the device\'s secure hardware (on a Windows computer, in its TPM security chip) and cannot be copied out. A Windows computer without such a chip keeps it in your Windows account instead, where other programs that you run could use it. Settings shows where yours is.',
    'enrollment.title': 'Your enrollment',
    'enrollment.text':
        "The identifier of this device and the token it uses to talk to Biatec OIDC, in the phone's secure storage.",
    'history.title': 'Your approval history',
    'history.text':
        'What you approved or denied, with the amount, who asked and when, so you can read the receipt later. Nothing that would let someone else act on it.',
    'settings.title': 'Your settings',
    'settings.text':
        'The light or dark choice, when the app locks, whether codes are hidden until tapped, the latest time the app showed codes at, and since when the phone has not opened the keys of the app, if it does not. A sign that tells the app when a fingerprint or face was added to the phone or removed; it holds no fingerprint and no face. On Android also the “Stay connected for approvals” choice, the texts of its notification and whether you were asked about battery use.',
    'update.title': 'Update information',
    'update.text':
        'The oldest version of the app that Biatec OIDC still accepts, and a marker that says the storage was upgraded.',
    // Sent to Biatec OIDC.
    'enroll.title': 'When you enroll',
    'enroll.text':
        'The public half of the device key and, where the phone offers it, proof from the phone that this is the real app.',
    'request.title': 'With every request',
    'request.text':
        'The device token and a signature made with the device key, so Biatec OIDC knows the call comes from this phone.',
    'decisions.title': 'Your decisions',
    'decisions.text':
        'The approval or denial you give, signed, and a change to your security settings.',
    'pushAddress.title': 'The notification address',
    'pushAddress.text':
        'Only with the optional Apple wake: the token Apple gave this app, so Biatec OIDC can wake it. The app also keeps one connection open.',
    // Sent to the push service.
    'notice.title': 'A notice that something is waiting',
    'notice.text':
        'Apple delivers it, only with the optional wake. It carries no amount, name or code.',
    // Never collected.
    'neverSecrets':
        'Your two-factor secret keys and codes: they are not sent anywhere. The keys leave the phone only in an encrypted backup file, if you make one yourself.',
    'neverPictures':
        'Pictures: the camera is used only while you scan a QR code, and nothing is recorded.',
    'neverPersonal': 'Your location, contacts, photos or files.',
    'neverAnalytics':
        'An advertising identifier, analytics or usage statistics. The app has no analytics and no advertising.',
    // The erase: its biometric prompt and the steps that can fail.
    'eraseReason': 'Erase everything on this phone',
    'stepCodes': 'The codes shown on screen',
    'stepAccounts': 'The two-factor accounts',
    'stepVaultKeys': 'The keys that protect the two-factor accounts',
    'stepDeviceKey': 'The device key',
    'stepStorage': 'Settings, history and saved data',
    'stepBackups': 'Copies of backup files',
    'stepStayConnected': 'The “Stay connected for approvals” choice',
    'stepNotifications': 'Notifications of this app',
    'stepLock': 'What the app lock keeps: the sign that tells when fingerprints or faces change, or the PIN of this app',
    'stepUpdate': 'Update information',
    'stepEnrollment': 'The enrollment',
  });

  static const sk = PrivacyTexts._({
    'title': 'Súkromie',
    'intro':
        'Biatec Authenticator zbiera iba to, čo potrebuje na svoje fungovanie. Tu je úplný zoznam.',
    'stored': 'Uložené v tomto telefóne',
    'sentBiatec': 'Odosiela sa do Biatec OIDC',
    'sentPush': 'Odosiela sa službe na doručovanie upozornení',
    'never': 'Nikdy sa nezbiera',
    'erase': 'Vymazanie',
    'eraseBody':
        'Odstráni to, čo je podľa zoznamu vyššie uložené v tomto telefóne, okrem údaja o najstaršej verzii aplikácie, ktorú Biatec OIDC ešte prijíma: ten v telefóne zostane. Nemôže odstrániť záložné súbory, ktoré ste si niekam uložili alebo poslali: tie vymažte sami. Neodstráni ani to, čo o vašom účte uchováva Biatec OIDC, teda ani záznam o tomto zariadení.',
    'refusedTitle': 'Nič sa nevymazalo',
    'refusedBody':
        'Overenie odtlačkom prsta, tvárou alebo PIN-om tejto aplikácie neprešlo.',
    'incompleteTitle': 'Niektoré údaje sa nepodarilo odstrániť',
    'incompleteBody':
        '{failed}. Skúste to znova. V Androide sa zvyšok odstráni aj odinštalovaním aplikácie, v iPhone a v počítači s Windows však môžu kľúče a uložené údaje zostať aj po ňom.',
    'erasing': 'Maže sa',
    'eraseButton': 'Vymazať všetko v tomto telefóne',
    'confirmTitle': 'Vymazať všetko v tomto telefóne?',
    'confirmBody':
        'Z tohto telefónu sa odstránia vaše dvojfaktorové účty, kľúč zariadenia, vaša registrácia, história schválení aj nastavenia a zariadenie sa odhlási. Aplikácia sa vráti na začiatok.',
    'confirmWarning':
        'Vymazanie sa nedá vrátiť späť. Ak nemáte záložný súbor a jeho prístupovú frázu, o svoje dvojfaktorové účty prídete: v každej službe ich budete musieť nastaviť znova a do niektorej sa možno bez kódu neprihlásite. Týmto zariadením nebudete môcť schvaľovať, kým ho znova nezaregistrujete. Jeho záznam v Biatec OIDC zostane.',
    'confirmErase': 'Vymazať všetko',
    'keepData': 'Ponechať moje údaje',
    'accounts.title': 'Vaše dvojfaktorové účty',
    'accounts.text':
        'Služba, názov účtu a nastavenia každého účtu sú v súbore v súkromnom priečinku aplikácie. Tajný kľúč každého účtu je zašifrovaný. Chráni ho kľúč v zabezpečenom hardvéri telefónu, preto sa dá prečítať iba v tomto telefóne po overení odtlačkom prsta alebo tvárou. Tajné kľúče sa už znova nezobrazia. Telefón opustia iba v záložnom súbore, ktorý si sami vytvoríte a ktorý je zašifrovaný vašou prístupovou frázou.',
    'backups.title': 'Kópie záložných súborov',
    'backups.text':
        'Keď vytvárate alebo obnovujete zálohu, kópia zašifrovaného súboru je v dočasnom priečinku aplikácie. Zdieľaná kópia sa vymaže, keď aplikáciu otvoríte po hodine alebo neskôr, ostatné hneď, ako nie sú potrebné. Súbor, ktorý ste si niekam uložili alebo poslali, je váš: aplikácia ho nevie nájsť ani vymazať.',
    'deviceKey.title': 'Kľúč zariadenia',
    'deviceKey.text':
        'Kľúč, ktorým sa podpisujú vaše schválenia. Vzniká v zabezpečenom hardvéri zariadenia a nedá sa z neho skopírovať. V počítači s Windows je to bezpečnostný čip TPM. Ak ho počítač nemá, kľúč uchováva váš účet vo Windows, kde by ho mohli použiť aj iné programy, ktoré spustíte. Kde je ten váš, vidíte v Nastaveniach.',
    'enrollment.title': 'Vaša registrácia',
    'enrollment.text':
        'Identifikátor tohto zariadenia a token, ktorým komunikuje s Biatec OIDC, v zabezpečenom úložisku telefónu.',
    'history.title': 'Vaša história schválení',
    'history.text':
        'Čo ste schválili alebo zamietli, suma, kto o to žiadal a kedy, aby ste si potvrdenie mohli neskôr prečítať. Nič, čo by niekomu inému umožnilo použiť ho za vás.',
    'settings.title': 'Vaše nastavenia',
    'settings.text':
        'Voľba svetlého alebo tmavého vzhľadu, kedy sa aplikácia zamyká, či sú kódy skryté až do ťuknutia, posledný čas, keď aplikácia zobrazila kódy, a odkedy telefón neotvára kľúče aplikácie, ak ich neotvára. Znak, podľa ktorého aplikácia zistí, že v telefóne pribudol alebo ubudol odtlačok prsta alebo tvár; samotný odtlačok ani tvár neobsahuje. V Androide aj voľba „Trvalé pripojenie na príjem žiadostí“, texty jej upozornenia a to, či sme sa vás už pýtali na používanie batérie.',
    'update.title': 'Informácie o aktualizácii',
    'update.text':
        'Najstaršia verzia aplikácie, ktorú Biatec OIDC ešte prijíma, a značka, že úložisko prešlo na novú verziu.',
    'enroll.title': 'Pri registrácii',
    'enroll.text':
        'Verejná časť kľúča zariadenia a, ak to telefón ponúka, dôkaz od telefónu, že ide o pravú aplikáciu.',
    'request.title': 'S každou požiadavkou',
    'request.text':
        'Token zariadenia a podpis kľúčom zariadenia, aby Biatec OIDC vedel, že požiadavka prichádza z tohto telefónu.',
    'decisions.title': 'Vaše rozhodnutia',
    'decisions.text':
        'Vaše podpísané schválenia a zamietnutia a zmeny nastavení zabezpečenia.',
    'pushAddress.title': 'Adresa pre upozornenia',
    'pushAddress.text':
        'Iba ak je zapnuté voliteľné prebúdzanie cez Apple: token, ktorý tejto aplikácii pridelil Apple, aby ju Biatec OIDC mohol prebudiť. Aplikácia okrem toho udržiava jedno otvorené spojenie.',
    'notice.title': 'Upozornenie, že niečo čaká',
    'notice.text':
        'Doručuje ho Apple, iba ak je zapnuté voliteľné prebúdzanie. Neobsahuje sumu, meno ani kód.',
    'neverSecrets':
        'Tajné kľúče a kódy vašich dvojfaktorových účtov: nikam sa neodosielajú. Kľúče opustia telefón iba v šifrovanom záložnom súbore, ak si ho sami vytvoríte.',
    'neverPictures':
        'Obrázky: kamera sa používa iba počas skenovania QR kódu a nič sa nenahráva.',
    'neverPersonal': 'Vaša poloha, kontakty, fotografie ani súbory.',
    'neverAnalytics':
        'Reklamný identifikátor, analytické údaje ani štatistiky používania. Aplikácia neobsahuje žiadnu analytiku ani reklamu.',
    'eraseReason': 'Vymazať všetko v tomto telefóne',
    'stepCodes': 'Kódy zobrazené na obrazovke',
    'stepAccounts': 'Dvojfaktorové účty',
    'stepVaultKeys': 'Kľúče, ktoré chránia dvojfaktorové účty',
    'stepDeviceKey': 'Kľúč zariadenia',
    'stepStorage': 'Nastavenia, história a uložené údaje',
    'stepBackups': 'Kópie záložných súborov',
    'stepStayConnected': 'Voľba „Trvalé pripojenie na príjem žiadostí“',
    'stepNotifications': 'Upozornenia tejto aplikácie',
    'stepLock': 'Údaje zámku aplikácie: znak, podľa ktorého sa zistí zmena odtlačkov prstov alebo tváre, alebo PIN tejto aplikácie',
    'stepUpdate': 'Informácie o aktualizácii',
    'stepEnrollment': 'Registrácia',
  });
}
