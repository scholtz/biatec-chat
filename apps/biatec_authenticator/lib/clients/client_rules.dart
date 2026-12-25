/// The two members that say who a service is, as the schemas define them (`consent-request.schema.json`, `link-request.schema.json`). One check for everything: what a screen draws and
/// what the device signs pass the same one.
library;

final RegExp _fingerprint = RegExp(r'^[0-9a-f]{16}$');
final RegExp _domain = RegExp(
    r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$');

/// The domain to draw as a proven one: only a proven, well-formed ASCII (A-label) host. Everything that names a client (the card, the list, the settings, the prompt of the operating system)
/// and everything that marks it as proven uses this value, so the name and the mark always agree.
String? provenDomainOf(bool domainProven, String? domain) =>
    domainProven && isClientDomain(domain) ? domain : null;

/// 16 lowercase hex characters.
bool isClientFingerprint(Object? value) =>
    value is String && _fingerprint.hasMatch(value);

/// A host in ASCII (A-label) form, lower case, at most 253 characters.
bool isClientDomain(Object? value) =>
    value is String && value.length <= 253 && _domain.hasMatch(value);
