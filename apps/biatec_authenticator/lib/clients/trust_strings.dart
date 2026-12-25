import 'dart:ui';
import '../l10n/texts.dart';

/// The texts of the user-held trust settings: how a service is shown, the "New service" banner and "don't ask again" on the approval card, the approval threshold and the linked services. English and Slovak,
/// chosen by the phone's language (Slovak for `sk`, English otherwise). A text may hold `{name}` places that [t] fills; what goes into one is the user's own value or a value this app computed
/// (an application id, a date), never a name from Biatec OIDC or a service.
class TrustStrings {
  const TrustStrings._(this._t);

  factory TrustStrings.of([Locale? locale]) {
    final language =
        (locale ?? deviceLocale()).languageCode;
    return language == 'sk' ? sk : en;
  }

  final Map<String, String> _t;

  /// The text for [key] with each `{name}` of it replaced from [args].
  String t(String key, [Map<String, String> args = const {}]) {
    // One pass over the template: a value that itself holds `{name}` is never substituted again.
    return _t[key]!.replaceAllMapped(
        RegExp(r'\{([A-Za-z]+)\}'), (m) => args[m[1]] ?? m[0]!);
  }

  /// Every key, so a test can check that both languages have all of them.
  Iterable<String> get keys => _t.keys;

  /// The texts of this language, by key (`test/l10n/settings_texts_test.dart` compares the two languages).
  Map<String, String> get values => _t;

  static const en = TrustStrings._({
    // The identity widget.
    'warning': 'Warning',
    'unprovenApplication': 'Unproven application',
    'unprovenExplain':
        'Biatec cannot confirm who this is. Approve only if you started this action yourself.',
    'provenDomain': 'Proven domain',
    'application': 'application',
    'youCallIt': 'You call it:',
    // The approval card.
    'newServiceTitle': 'New service',
    'newServiceBody':
        'Approving links this service to your authenticator. It can then send you requests, and those up to your approval threshold can be signed without asking you. You can unlink it in Settings.',
    'dontAskAgain':
        "Don't ask again for application {id} from {who} while the amount is under my threshold",
    // Settings.
    'eur': 'EUR',
    'amount': 'Amount',
    'save': 'Save',
    'cancel': 'Cancel',
    'thresholdTitle': 'Approval threshold',
    'thresholdTileSubtitle':
        '{amount}. Requests above it ask you on this device.',
    'thresholdTileAlways': 'Every request asks you on this device.',
    'currentThreshold': 'Now',
    'thresholdIntro':
        'You approve requests above this amount on this device. The others are signed without your approval. A new service, a service set to “Always ask” and, on main networks, a request of unknown value always need it.',
    'thresholdHelp': 'Choose an amount or type your own, for example 250.50.',
    'alwaysAsk': 'Always ask',
    'otherAmount': 'Other amount',
    'amountProblem':
        'Enter an amount like 250 or 250.50, with nothing between the thousands.',
    'amountUsed': 'Will be used: {amount}',
    'raiseExplain':
        'Requests under this amount will be signed without your approval.',
    'raiseNeedsApproval':
        'Raising it is a change you approve on this device with your fingerprint or face.',
    'lowerExplain': 'This lowers it. It applies at once.',
    'sameAmount': 'This is the amount it already has.',
    'askTestNetworks': 'Ask on test networks',
    'askTestNetworksHelp':
        'Also ask for requests on test networks that are above the threshold or of unknown value. Turning it off is approved on this device.',
    'blockUnproven': 'Block services without a proven domain',
    'blockUnprovenHelp':
        'A service that has not proven its domain cannot ask you for anything. Turning it off is approved on this device.',
    'inactiveTitle': 'This device is not active yet',
    'inactiveBody':
        'You can read your settings here, but not change them, until this device is active.',
    'inactiveUntil': 'It becomes active on {when}.',
    // Linked services.
    'linkedServicesTitle': 'Linked services',
    'linkedServicesTile': 'Linked services',
    'linkedServicesSubtitle':
        'The services that may send you requests, and what each may do without asking.',
    'noLinkedServices':
        'No service is linked yet. A service is linked when you approve its first request.',
    'linkedOn': 'Linked {when}',
    'notLinkedDate': 'Link date not known',
    'pausedShort': 'Paused',
    'alwaysAskShort': 'Always asks',
    'serviceTitle': 'Linked service',
    'serviceGone': 'This service is not linked any more.',
    'yourLabel': 'Your label',
    'noLabel': 'None. Add a name that helps you recognise it.',
    'editLabel': 'Edit label',
    'labelField': 'Label',
    'labelHelp':
        'Your own name for this service, up to {max} characters. It is shown next to the service, never instead of it.',
    'labelEmpty': 'Type a label.',
    'labelTooLong': 'At most {max} characters.',
    'labelPadded': 'No space at the start or the end.',
    'labelNotAllowed':
        'Letters, digits, punctuation and emoji only: no line breaks, invisible, right-to-left or combining characters.',
    'alwaysAskService': 'Always ask for this service',
    'alwaysAskServiceHelp':
        'Every request from it asks you on this device, whatever the amount. Turning it off is approved on this device.',
    'serviceThresholdTitle': 'Threshold for this service',
    'usesMyThreshold': 'Uses your threshold ({amount}).',
    'changeThreshold': 'Change threshold',
    'useMyThreshold': 'Use my threshold',
    'trustedApplications': 'Applications it may call without asking',
    'noTrustedApplications':
        'None. You can trust an application when you approve a request that calls it.',
    'applicationOn': 'Application {id} on {network}',
    'removeApplication': 'Stop trusting this application',
    'pauses': 'Pauses',
    'notPaused': 'Not paused.',
    'pausedUntil': 'Paused until {when}',
    'pausedOrigin': '{origin} is paused until {when}',
    'pausedBody':
        'It cannot ask for approvals while paused. Lifting the pause is approved on this device.',
    'liftPause': 'Lift pause',
    'liftPauseTitle': 'Lift the pause for {origin}?',
    'liftPauseBody': 'It will be able to ask for approvals again straight away.',
    'keepPaused': 'Keep paused',
    'unlink': 'Unlink this service',
    'unlinkHelp':
        'Its next request is a new service again, and the applications you trusted for it are forgotten.',
    'unlinkTitle': 'Unlink this service?',
    'unlinkBody':
        'It can no longer send you requests without you approving it as a new service again. Applications you trusted for it and its settings are removed.',
    'pausesTitle': 'Paused services',
    'thresholdChangedTitle': 'The threshold changed',
    'thresholdChangedBody':
        'It was changed while you were typing, so the field shows the new amount. Check it before you save.',
    'askTestNetworksOffTitle': 'Stop asking on test networks?',
    'askTestNetworksOffBody':
        'Requests on test networks will no longer ask because of their amount or an unknown value. Every other reason to ask still applies.',
    'blockUnprovenOffTitle': 'Let services without a proven domain ask?',
    'blockUnprovenOffBody':
        'A service that has not proven its domain will be able to send you requests again.',
    'turnOff': 'Turn off',
    'keepOn': 'Keep it on',
    'moreApplications': 'More applications could be trusted than the {max} offered here. Only the first {max} can be remembered with one approval.',
    'keepLinked': 'Keep it linked',
    // The clients screen of before the trust settings (LegacyClientsScreen).
    'legacyTitle': 'Trusted clients and thresholds',
    'legacyNoClients':
        'No client has asked for an approval yet. Each one that does will appear here.',
    'legacyThisService': 'this service',
    'legacyPausedUntil': 'Paused until {when}',
    'legacyPausedBody':
        'This client cannot ask for approvals while paused. Lifting the pause needs approval on this device.',
    'legacyLiftTitle': 'Lift the pause for {name}?',
    'legacyLiftBody':
        '{name} will be able to ask for approvals again straight away.',
    'legacyAlwaysAskHelp':
        'Every action from this client needs your phone. Turning it off needs approval on this device.',
    'legacyAlwaysAskOffTitle': 'Stop always asking for {name}?',
    'legacyAlwaysAskOffBody':
        'Small actions from {name} will no longer need your phone. Large ones still do.',
    'legacyClientThreshold': 'Threshold for this client',
    'legacyUsesAccount': 'Uses the account threshold ({amount}).',
    'legacyOwn': '{amount}. Raising it needs approval on this device.',
    'legacyThresholdFor': 'Threshold for {name}',
    'legacyResetTitle': 'Use the account threshold for {name}?',
    'legacyResetBody':
        'It goes back to the account threshold of {amount}. Actions up to that amount will no longer need your phone.',
    'legacyUseAccount': 'Use account threshold',
  });

  static const sk = TrustStrings._({
    'warning': 'Upozornenie',
    'unprovenApplication': 'Neoverená služba',
    'unprovenExplain':
        'Biatec nevie potvrdiť, kto to je. Akciu schváľte iba vtedy, ak ste ju spustili sami.',
    'provenDomain': 'Overená doména',
    'application': 'služba',
    'youCallIt': 'Nazývate ju:',
    'newServiceTitle': 'Nová služba',
    'newServiceBody':
        'Schválením sa táto služba prepojí s vaším autentifikátorom. Potom vám môže posielať žiadosti a tie, ktoré neprekročia vašu hranicu pre schvaľovanie, sa môžu podpísať aj bez vášho schválenia. Prepojenie môžete zrušiť v Nastaveniach.',
    'dontAskAgain':
        'Pri žiadostiach od {who} sa na aplikáciu {id} už nepýtať, ak je suma pod mojou hranicou',
    'eur': 'EUR',
    'amount': 'Suma',
    'save': 'Uložiť',
    'cancel': 'Zrušiť',
    'thresholdTitle': 'Hranica pre schvaľovanie',
    'thresholdTileSubtitle':
        '{amount}. Žiadosti nad touto sumou schvaľujete v tomto zariadení.',
    'thresholdTileAlways': 'Každú žiadosť schvaľujete v tomto zariadení.',
    'currentThreshold': 'Teraz',
    'thresholdIntro':
        'Žiadosti nad touto sumou schvaľujete v tomto zariadení. Ostatné sa podpíšu bez vášho schválenia. Schválenie si však vždy vyžiada nová služba, služba s nastavením „Vždy sa pýtať“ a v hlavných sieťach aj žiadosť s neznámou hodnotou.',
    'thresholdHelp':
        'Vyberte sumu alebo zadajte vlastnú, napríklad 250,50.',
    'alwaysAsk': 'Vždy sa pýtať',
    'otherAmount': 'Iná suma',
    'amountProblem':
        'Zadajte sumu ako 250 alebo 250,50 a tisíce ničím neoddeľujte.',
    'amountUsed': 'Použije sa: {amount}',
    'raiseExplain': 'Žiadosti pod touto sumou sa podpíšu bez vášho schválenia.',
    'raiseNeedsApproval':
        'Zvýšenie potvrdíte v tomto zariadení odtlačkom prsta alebo tvárou.',
    'lowerExplain': 'Týmto sa hranica zníži. Prejaví sa to hneď.',
    'sameAmount': 'Hranica je už teraz nastavená na túto sumu.',
    'askTestNetworks': 'Pýtať sa aj v testovacích sieťach',
    'askTestNetworksHelp':
        'Pýtať sa aj pri žiadostiach v testovacích sieťach, ktoré sú nad hranicou alebo majú neznámu hodnotu. Vypnutie schvaľujete v tomto zariadení.',
    'blockUnproven': 'Blokovať služby bez overenej domény',
    'blockUnprovenHelp':
        'Služba, ktorá nepreukázala svoju doménu, vás nemôže o nič požiadať. Vypnutie schvaľujete v tomto zariadení.',
    'inactiveTitle': 'Toto zariadenie ešte nie je aktívne',
    'inactiveBody':
        'Nastavenia tu môžete čítať, ale nie meniť, kým toto zariadenie nebude aktívne.',
    'inactiveUntil': 'Aktívne bude {when}.',
    'linkedServicesTitle': 'Prepojené služby',
    'linkedServicesTile': 'Prepojené služby',
    'linkedServicesSubtitle':
        'Služby, ktoré vám môžu posielať žiadosti, a čo smie ktorá bez pýtania.',
    'noLinkedServices':
        'Zatiaľ nie je prepojená žiadna služba. Služba sa prepojí, keď schválite jej prvú žiadosť.',
    'linkedOn': 'Prepojená {when}',
    'notLinkedDate': 'Dátum prepojenia nie je známy',
    'pausedShort': 'Pozastavená',
    'alwaysAskShort': 'Vždy sa pýtať',
    'serviceTitle': 'Prepojená služba',
    'serviceGone': 'Táto služba už nie je prepojená.',
    'yourLabel': 'Váš názov',
    'noLabel': 'Žiadny. Pridajte názov, podľa ktorého ju spoznáte.',
    'editLabel': 'Upraviť názov',
    'labelField': 'Názov',
    'labelHelp':
        'Váš vlastný názov tejto služby, najviac {max} znakov. Zobrazuje sa popri službe, nikdy nie namiesto nej.',
    'labelEmpty': 'Zadajte názov.',
    'labelTooLong': 'Najviac {max} znakov.',
    'labelPadded': 'Názov nesmie mať medzeru na začiatku ani na konci.',
    'labelNotAllowed':
        'Iba písmená, číslice, interpunkcia a emoji: žiadne zalomenia riadkov, neviditeľné znaky, znaky písané sprava doľava ani kombinačné znaky.',
    'alwaysAskService': 'Vždy sa pýtať pri tejto službe',
    'alwaysAskServiceHelp':
        'Každú jej žiadosť schvaľujete v tomto zariadení bez ohľadu na sumu. Aj vypnutie schvaľujete v tomto zariadení.',
    'serviceThresholdTitle': 'Hranica pre túto službu',
    'usesMyThreshold': 'Používa vašu hranicu ({amount}).',
    'changeThreshold': 'Zmeniť hranicu',
    'useMyThreshold': 'Použiť moju hranicu',
    'trustedApplications': 'Aplikácie, ktoré smie volať bez pýtania',
    'noTrustedApplications':
        'Žiadne. Aplikáciu môžete označiť ako dôveryhodnú, keď schvaľujete žiadosť, ktorá ju volá.',
    'applicationOn': 'Aplikácia {id} v sieti {network}',
    'removeApplication': 'Prestať dôverovať tejto aplikácii',
    'pauses': 'Pozastavenia',
    'notPaused': 'Nie je pozastavená.',
    'pausedUntil': 'Pozastavená do {when}',
    'pausedOrigin': 'Pozastavené do {when}: {origin}',
    'pausedBody':
        'Počas pozastavenia nemôže žiadať o schválenie. Zrušenie pozastavenia schvaľujete v tomto zariadení.',
    'liftPause': 'Zrušiť pozastavenie',
    'liftPauseTitle': 'Zrušiť pozastavenie pre {origin}?',
    'liftPauseBody': 'Bude môcť hneď znova žiadať o schválenie.',
    'keepPaused': 'Ponechať pozastavenie',
    'unlink': 'Zrušiť prepojenie tejto služby',
    'unlinkHelp':
        'Pri ďalšej žiadosti sa bude opäť považovať za novú službu a aplikácie, ktoré ste pre ňu označili ako dôveryhodné, sa zabudnú.',
    'unlinkTitle': 'Zrušiť prepojenie tejto služby?',
    'unlinkBody':
        'Nebude vám môcť posielať žiadosti, kým ju znova neschválite ako novú službu. Odstránia sa aj jej nastavenia a aplikácie, ktoré ste pre ňu označili ako dôveryhodné.',
    'pausesTitle': 'Pozastavené služby',
    'thresholdChangedTitle': 'Hranica sa zmenila',
    'thresholdChangedBody':
        'Zmenila sa počas písania, preto pole ukazuje novú sumu. Pred uložením ju skontrolujte.',
    'askTestNetworksOffTitle': 'Prestať sa pýtať v testovacích sieťach?',
    'askTestNetworksOffBody':
        'Pri žiadostiach v testovacích sieťach už suma ani neznáma hodnota nebude dôvodom na vaše schválenie. Všetky ostatné dôvody platia naďalej.',
    'blockUnprovenOffTitle': 'Povoliť služby bez overenej domény?',
    'blockUnprovenOffBody':
        'Služba, ktorá nepreukázala svoju doménu, vám bude môcť znova posielať žiadosti.',
    'turnOff': 'Vypnúť',
    'keepOn': 'Nechať zapnuté',
    'moreApplications':
        'Ako dôveryhodné by sa dalo označiť viac aplikácií, než koľko ich tu ponúkame ({max}). Jedným schválením sa dá zapamätať iba prvých {max}.',
    'keepLinked': 'Ponechať prepojenú',
    'legacyTitle': 'Dôveryhodní klienti a hranice',
    'legacyNoClients':
        'Zatiaľ žiadny klient nepožiadal o schválenie. Každý, ktorý tak urobí, sa zobrazí tu.',
    'legacyThisService': 'táto služba',
    'legacyPausedUntil': 'Pozastavený do {when}',
    'legacyPausedBody':
        'Počas pozastavenia tento klient nemôže žiadať o schválenie. Zrušenie pozastavenia treba schváliť v tomto zariadení.',
    'legacyLiftTitle': '{name}: zrušiť pozastavenie?',
    'legacyLiftBody': '{name} bude môcť hneď znova žiadať o schválenie.',
    'legacyAlwaysAskHelp':
        'Každú akciu tohto klienta schvaľujete v telefóne. Vypnutie treba schváliť v tomto zariadení.',
    'legacyAlwaysAskOffTitle': '{name}: prestať sa vždy pýtať?',
    'legacyAlwaysAskOffBody':
        'Malé akcie ({name}) už nebudete musieť schvaľovať v telefóne. Veľké áno.',
    'legacyClientThreshold': 'Hranica pre tohto klienta',
    'legacyUsesAccount': 'Používa hranicu účtu ({amount}).',
    'legacyOwn': '{amount}. Zvýšenie treba schváliť v tomto zariadení.',
    'legacyThresholdFor': 'Hranica: {name}',
    'legacyResetTitle': '{name}: použiť hranicu účtu?',
    'legacyResetBody':
        'Znova bude platiť hranica účtu {amount}. Akcie do tejto sumy už nebudete musieť schvaľovať v telefóne.',
    'legacyUseAccount': 'Použiť hranicu účtu',
  });
}
