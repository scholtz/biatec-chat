import 'dart:ui' show Locale;

import '../../clients/trust_strings.dart';
import '../../text/rp_strings.dart';
import '../approval_controller.dart' show summarize;
import '../approval_texts.dart';
import '../consent_request.dart';
import '../history_store.dart';

/// What a stored decision was about, in the language of [locale] (the device's when null).
///
/// The store keeps one English line with the amounts as they were received. The screen makes its line again from the details that were signed, so the history
/// follows the language of the device. A receipt that has no details to read is shown with the stored line.
String shownSummary(HistoryEntry entry, [Locale? locale]) {
  if (entry.summary == ApprovalTexts.en.text('summaryCannotShow')) {
    return ApprovalTexts.of(locale).text('summaryCannotShow');
  }
  if (entry.receipt['version'] == 'link') {
    return RpStrings.of(locale).t('linkSummary');
  }
  try {
    final signed = entry.receipt['signed'] as Map;
    final details = signed['authorization_details'] as List;
    final detail = AuthorizationDetail.parse(
        (details.single as Map).cast<String, Object?>(),
        relyingParties: true);
    if (detail is UnsupportedDetail) return entry.summary;
    return summarize(detail, locale);
  } on Object {
    return entry.summary;
  }
}

/// Who asked, in the language of [locale] (the device's when null): a proven domain is the same everywhere; "Unproven application" is the app's own word.
String shownClient(HistoryEntry entry, [Locale? locale]) {
  final stored = TrustStrings.en.t('unprovenApplication');
  return entry.clientLabel.startsWith(stored)
      ? entry.clientLabel.replaceFirst(
          stored, TrustStrings.of(locale).t('unprovenApplication'))
      : entry.clientLabel;
}
