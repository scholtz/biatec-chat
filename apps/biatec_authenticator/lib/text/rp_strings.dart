import 'dart:ui';

import '../l10n/texts.dart';

/// The texts of the relying-party features (protocol 1.2): linking a service by QR code and the payment, login and action cards. English and Slovak, chosen by the phone's language (Slovak for `sk`,
/// English otherwise). A text may hold `{name}` places that [t] fills; what goes into one is a value this app computed or text a service wrote that already passed the text rules, and it is always
/// drawn as plain text.
class RpStrings extends Texts {
  const RpStrings._(super.values);

  factory RpStrings.of([Locale? locale]) =>
      appLanguageIsSlovak(locale) ? sk : en;

  static final RegExp _place = RegExp(r'\{([A-Za-z]+)\}');

  /// The text for [key] with each `{name}` of it replaced from [args], in one pass (a value that itself holds `{name}` is never substituted again).
  String t(String key, [Map<String, String> args = const {}]) {
    return values[key]!.replaceAllMapped(_place, (m) => args[m[1]] ?? m[0]!);
  }

  static const en = RpStrings._({
    // The cards.
    'cannotShow': 'This request cannot be shown; update the app',
    'cannotShowBody': 'It cannot be approved here. Nothing was approved.',
    'cannotShowInFull':
        'This app cannot show all of what would be signed, so the request cannot be approved here. You can deny it. If you expected it, update the app and open the request again.',
    'writtenByService': 'Written by the service',
    'reportedByService': 'Reported by the service',
    'originLabel': 'Origin, as reported by the service',
    'paymentHeading': 'Confirm a payment',
    'payee': 'Payee',
    'account': 'Account',
    'accountNumber': 'Account number',
    'accountScheme': 'Account type',
    'remittance': 'Reference',
    'executionDate': 'Execution date',
    'signInTo': 'Sign in to {who}',
    'loginNothing': 'The service reported nothing about this sign-in.',
    'ctxIp': 'IP address',
    'ctxLocation': 'Location',
    'ctxUserAgent': 'Browser or app',
    // Link a service.
    'linkTitle': 'Link a service',
    'linkSummary': 'Link a service',
    'linkAServiceHelp':
        'Scan the QR code the service shows you. The service has to be one you started linking yourself.',
    'pasteCode': 'Paste a link code',
    'pasteField': 'Link code',
    'pasteOpen': 'Open',
    'cancel': 'Cancel',
    'notALinkCode': 'This is not a code for linking a service.',
    'differentService': 'This code is for a different authenticator service',
    'codeProblemTitle': 'This code cannot be used',
    'linkFailedTitle': 'The service was not linked',
    'linkWhat':
        'This service will be able to send you approval requests. It cannot move anything without your approval.',
    'serviceCallsYou': 'The service calls you: {label}',
    'linkButton': 'Link',
    'dontLink': 'Don\'t link',
    'unprovenTitle': 'This service has not proven who it is',
    'unprovenBody':
        'Biatec cannot confirm who this is. Link it only if you started this yourself and you know this service.',
    'linkAnyway': 'Link anyway',
    'linkedTitle': 'Linked.',
    'linkedBody':
        'This service can now send you approval requests. You can unlink it in Settings, Linked services.',
    'deniedTitle': 'Not linked.',
    'deniedBody': 'The service was not linked. Nothing was shared with it.',
    'goneTitle': 'This link is not available',
    'goneBody':
        'It has expired or was already used. Start again in the service to get a new code.',
    'closedTitle': 'Three wrong codes. The link was closed.',
    'closedBody': 'Start again in the service to get a new code.',
    'cannotShowLink': 'This link cannot be shown. Nothing was linked.',
    'notActive':
        'This device is not active yet, so it cannot link a service.',
    'wrongCode': 'Wrong code.',
    'wrongCodeOne': 'Wrong code. {n} attempt left.',
    'wrongCodeFew': 'Wrong code. {n} attempts left.',
    'wrongCodeMany': 'Wrong code. {n} attempts left.',
    'enterCode': 'Enter the six-digit code.',
    'linkCancelled': 'Linking cancelled. Nothing was sent.',
    'done': 'Done',
    'expiredTitle': 'This link has expired',
    'confirmUnproven':
        'This service has not proven who it is. Press Link and confirm to link it anyway.',
    'linkingOff': 'This build cannot link services.',
    'fromService': 'From {who}:',
    'checkAgain': 'Check again',
    'stillPending': 'Nothing was recorded. The link is still open.',
    'undeterminedTitle': 'The link is no longer open',
    'undeterminedBody':
        'If it went through, the service is now in Settings, Linked services.',
    'dismiss': 'Dismiss',
    'dismissed': 'Dismissed. Nothing was sent.',
    'promptTitle': 'Link this service',
    'touchObscured':
        'Another app is drawing over this screen, so nothing was sent. Close it and tap Link again.',
    'offline': 'Offline. Linking needs a connection to Biatec OIDC.',
    'offlineTitle': 'You are offline',
    'errorTitle': 'Something went wrong',
    'tryAgain': 'Try again',
    'notEnrolled': 'This device is not enrolled.',
    'couldNotLink': 'Could not link: {why}',
    'couldNotDecline': 'Could not decline: {why}',
    'refused': 'Refused ({status}): {why}',
    'unexpectedAnswer': 'Unexpected answer from Biatec OIDC.',
  });

  static const sk = RpStrings._({
    'cannotShow': 'Túto žiadosť nemožno zobraziť; aktualizujte aplikáciu',
    'cannotShowBody': 'Nemožno ju tu schváliť. Nič sa neschválilo.',
    'cannotShowInFull':
        'Táto aplikácia nedokáže zobraziť všetko, čo by sa podpísalo, preto sa tu žiadosť nedá schváliť. Môžete ju zamietnuť. Ak ste ju očakávali, aktualizujte aplikáciu a otvorte žiadosť znova.',
    'writtenByService': 'Text od služby',
    'reportedByService': 'Údaje od služby',
    'originLabel': 'Pôvod, ako ho uviedla služba',
    'paymentHeading': 'Potvrďte platbu',
    'payee': 'Príjemca',
    'account': 'Účet',
    'accountNumber': 'Číslo účtu',
    'accountScheme': 'Typ účtu',
    'remittance': 'Referencia',
    'executionDate': 'Dátum vykonania',
    'signInTo': 'Prihlásenie do {who}',
    'loginNothing': 'Služba o tomto prihlásení neuviedla nič.',
    'ctxIp': 'Adresa IP',
    'ctxLocation': 'Miesto',
    'ctxUserAgent': 'Prehliadač alebo aplikácia',
    'linkTitle': 'Prepojiť službu',
    'linkSummary': 'Prepojenie služby',
    'linkAServiceHelp':
        'Naskenujte QR kód, ktorý zobrazuje služba. Prepájajte iba službu, v ktorej ste prepojenie spustili vy sami.',
    'pasteCode': 'Vložiť kód prepojenia',
    'pasteField': 'Kód prepojenia',
    'pasteOpen': 'Otvoriť',
    'cancel': 'Zrušiť',
    'notALinkCode': 'Toto nie je kód na prepojenie služby.',
    'differentService': 'Tento kód je pre inú službu autentifikátora',
    'codeProblemTitle': 'Tento kód sa nedá použiť',
    'linkFailedTitle': 'Služba sa neprepojila',
    'linkWhat':
        'Táto služba vám bude môcť posielať žiadosti o schválenie. Bez vášho schválenia nemôže nič presunúť.',
    'serviceCallsYou': 'Služba vás eviduje ako: {label}',
    'linkButton': 'Prepojiť',
    'dontLink': 'Neprepájať',
    'unprovenTitle': 'Táto služba nepreukázala, kto je',
    'unprovenBody':
        'Biatec nevie potvrdiť, kto to je. Službu prepojte iba vtedy, ak ste prepájanie spustili sami a službu poznáte.',
    'linkAnyway': 'Aj tak prepojiť',
    'linkedTitle': 'Prepojené.',
    'linkedBody':
        'Táto služba vám teraz môže posielať žiadosti o schválenie. Prepojenie môžete zrušiť v časti Nastavenia › Prepojené služby.',
    'deniedTitle': 'Neprepojené.',
    'deniedBody': 'Služba sa neprepojila. Nič sme jej neposkytli.',
    'goneTitle': 'Tento kód prepojenia už neplatí',
    'goneBody':
        'Jeho platnosť vypršala alebo sa už použilo. Začnite v službe odznova a dostanete nový kód.',
    'closedTitle': 'Tri nesprávne kódy. Prepájanie sa skončilo.',
    'closedBody': 'Začnite v službe odznova a dostanete nový kód.',
    'cannotShowLink': 'Toto prepojenie nemožno zobraziť. Nič sa neprepojilo.',
    'notActive':
        'Toto zariadenie ešte nie je aktívne, preto nemôže prepojiť službu.',
    'wrongCode': 'Nesprávny kód.',
    'wrongCodeOne': 'Nesprávny kód. Zostáva {n} pokus.',
    'wrongCodeFew': 'Nesprávny kód. Zostávajú {n} pokusy.',
    'wrongCodeMany': 'Nesprávny kód. Zostáva {n} pokusov.',
    'enterCode': 'Zadajte šesťmiestny kód.',
    'linkCancelled': 'Prepájanie bolo zrušené. Nič sa neodoslalo.',
    'done': 'Hotovo',
    'expiredTitle': 'Platnosť kódu prepojenia vypršala',
    'confirmUnproven':
        'Táto služba nepreukázala, kto je. Ak ju chcete aj tak prepojiť, stlačte Prepojiť a potvrďte to.',
    'linkingOff': 'Táto verzia nemôže prepájať služby.',
    'fromService': '{who}:',
    'checkAgain': 'Skontrolovať znova',
    'stillPending': 'Nič sa nezaznamenalo. Žiadosť o prepojenie stále čaká.',
    'undeterminedTitle': 'Žiadosť o prepojenie už nečaká',
    'undeterminedBody':
        'Ak sa prepojenie podarilo, službu nájdete v časti Nastavenia › Prepojené služby.',
    'dismiss': 'Zavrieť',
    'dismissed': 'Zavreté. Nič sa neodoslalo.',
    'promptTitle': 'Prepojiť túto službu',
    'touchObscured':
        'Túto obrazovku prekrýva iná aplikácia, preto sa nič neodoslalo. Zatvorte ju a znova ťuknite na Prepojiť.',
    'offline': 'Ste offline. Na prepájanie treba spojenie s Biatec OIDC.',
    'offlineTitle': 'Ste offline',
    'errorTitle': 'Niečo sa pokazilo',
    'tryAgain': 'Skúsiť znova',
    'notEnrolled': 'Toto zariadenie nie je zaregistrované.',
    'couldNotLink': 'Nepodarilo sa prepojiť: {why}',
    'couldNotDecline': 'Nepodarilo sa odmietnuť: {why}',
    'refused': 'Odmietnuté ({status}): {why}',
    'unexpectedAnswer': 'Neočakávaná odpoveď od Biatec OIDC.',
  });
}
