# Authenticator: which servers the app trusts

The authenticator talks to Biatec OIDC with device tokens, binding codes and signed receipts. It must reach Biatec OIDC and nothing that merely
holds a certificate the phone happens to trust. So the app never uses the system's list of certificate authorities for it, nor an authority that a
user or an administrator installed. This follows [PRODUCT-DESCRIPTION.md](../PRODUCT-DESCRIPTION.md), "Security Standard For The App", rule 3
(OWASP MASVS NETWORK-2).

## The two rules

| Host | Rule | What a renewal needs |
| --- | --- | --- |
| Biatec OIDC's own hosts, `oidc.biatec.io` and `stage.oidc.biatec.io` (`authorityHosts` in `lib/security/pinning/pins.dart`) | **Bundled authorities.** The certificate must have a full chain to one of the four roots below, name the host and be inside its validity dates. | Nothing, with or without a new key. |
| Any other provider, or any build made with `--dart-define=OIDC_PINS=` | **Explicit pins.** The public key of the leaf certificate must be one of the build's pins, inside the certificate's validity dates. The authorities are not used, and the names in the certificate are not compared. | Nothing while the key stays the same. A new key needs a pin released before it is used. |

A host with neither does not start the app: there is no HTTPS on the system's trust. A build talks to one host; every other host is refused before a
connection is opened, also as the target of a redirect of the WebSocket. HTTP redirects are not followed. Through a proxy the same check runs on the
host's certificate inside the tunnel. Plain `http` is for the mock on the developer's own machine in a debug build and nowhere else. Neither rule
checks revocation.

The same rule holds in every place that connects:

| Layer | For Biatec OIDC's hosts | Where |
| --- | --- | --- |
| The Dart client, on every platform: every call of the app to the server, the WebSocket of the device channel, and the sign-in's discovery document and exchange of the code | The rule of the table above, explicit pins included | `lib/security/pinning/`, `lib/enrollment/oidc_code_flow.dart` |
| Android's own network stack | The same roots as the only trust anchors for Biatec OIDC's hosts; for any other host the system's authorities | `android/app/src/main/res/xml/network_security_config.xml`, `res/raw/biatec_oidc_authorities.pem`; the debug build has the same block |
| iOS's own network stack | The keys of the same roots for Biatec OIDC's hosts, and iOS also asks its own list of authorities | `NSPinnedDomains` in `ios/Runner/Info.plist` |
| The browser that shows the login page | **The browser's own trust**, on every platform. The app has no say in it. | |

`dart:io` ignores Android's and iOS's files, which is why the Dart client carries the list itself. The app sends nothing to the server through the
platform's stack: the two native files are a second line, for code that would. The phone's sign-in uses AppAuth only to open the browser and take the
code back; AppAuth gets the endpoints from the app and makes no call of its own (it would use the platform's stack, which does not know explicit pins).
The Android file has no `pin-set` on purpose: Android silently stops enforcing one after its expiration date.

The user types the credentials into the browser. So a certificate that the browser accepts and the app would refuse can still show a login page; the
app then refuses the exchange of the code, and the code is worth nothing without the verifier, which stays in the app.

## The bundled authorities

The four self-signed roots of Let's Encrypt (ISRG), taken from [letsencrypt.org/certificates](https://letsencrypt.org/certificates/) on 2026-12-25;
their fingerprints were compared with the [CCADB](https://www.ccadb.org/resources) list of all certificate records.

| Root | Key | Certificate ends (UTC) | SHA-256 of the certificate | Pin of the key |
| --- | --- | --- | --- | --- |
| ISRG Root X1 | RSA 4096 | 2035-06-04 | `96BCEC06264976F37460779ACF28C5A7CFE8A3C0AAE11A8FFCEE05C0BDDF08C6` | `C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=` |
| ISRG Root X2 | ECDSA P-384 | 2040-09-17 | `69729B8E15A86EFC177A57AFB7171DFC64ADD28C2FCA8CF1507E34453CCB1470` | `diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=` |
| ISRG Root YR | RSA 4096 | 2045-09-02 | `E57B7E6F150C419102E8D5C055729FF967B9D1A829BF00CEC89CA604EBF4A86F` | `fk6IOKit1ild5647BH06ujSIq5XbCgqlbYl6ANhhi88=` |
| ISRG Root YE | ECDSA P-384 | 2045-09-02 | `E14FFCAD5B0025731006CAA43A121A22D8E9700F4FB9CF852F02A708AA5D5666` | `sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=` |

Why these: both hosts send today `leaf, YR2, Root YR signed by ISRG Root X1`. An ECDSA certificate would come from Root YE, signed by X2. The new
generation (YR, YE) is meant to replace X1 and X2. With all four in the app, the key type and the generation of the chain can change, and the
cross-signed copies can disappear, without a release. Intermediates are not bundled: Let's Encrypt may change them at any time without notice.

What the four do not give: a second organisation. If Let's Encrypt itself is lost or replaced as the issuer, installed apps stop connecting until
an app with another list is released. A certificate from another issuer (or the ingress controller's placeholder) is refused.

### How long they last

- **The certificates above** end from 2035-06-04 on. That is the only limit the app applies.
- **Let's Encrypt's own page** expects browsers to trust X1 until 2030-06-04 and X2 until 2035-09-04. The app does not depend on that, but from
  then on the servers will send chains to YR and YE, which are bundled.
- **The cross-signed copies** that servers send (YR by X1, YE by X2, X2 by X1) end on 2032-09-02. They matter only to software that does not have
  YR and YE.
- YR and YE are not yet in the lists of Apple, Google, Microsoft and Mozilla (CCADB, 2026-12-25). The app's own calls do not need that; the browser with the
  login page and iOS's own stack do, and need the chain to X1 until then.
- Certificates of the servers get shorter: 64 days from 2027-02-10 and 45 days from 2028-02-16
  ([upcoming features](https://letsencrypt.org/upcoming-features/)). The app does not notice.

**What must happen:** read the page of Let's Encrypt at each release of the app. When it announces a further root, add it and release well before the
servers' chains need it: the servers may only change to an issuer or root that nearly all installed apps carry. A test fails two years before the
first bundled certificate ends.

### Changing the list

1. Download the self-signed root from the official page, into a folder of its own, and compare `openssl x509 -in root.pem -noout -fingerprint -sha256`
   with a second official source (the CCADB, or the authority's certificate policy).
2. Add it to `lib/security/pinning/authorities.dart` and the same PEM text, in the same order, to `res/raw/biatec_oidc_authorities.pem` (no comments in
   that file); its key to `Info.plist` under both hosts; and the table above. The tests in `test/pinning/` compare all of them.
3. Release the app, wait until nearly every installed app has it, then change the server.

## What Biatec's operations must do

1. **Keep issuing from Let's Encrypt** for both hosts, and serve the full chain (leaf and intermediates). A new key at every renewal is fine and wanted.
   The browsers that show the login page, and iOS's own stack, know only X1 and X2, not YR and YE. So the servers must keep sending the copy of Root YR that is
   signed by X1 (for an ECDSA certificate: YE signed by X2, and X2 signed by X1), which is what Let's Encrypt sends by default, until the lists of Apple, Google,
   Microsoft and Mozilla have the newer roots and most devices have those lists. The app's own calls do not need that copy.
   Do not switch the issuer (also not cert-manager's fallback issuer) before an app with that issuer's root is installed nearly everywhere.
2. **Restrict who may issue (CAA).** See the next section. There is no such record today, so any public authority may issue.
3. **Watch Certificate Transparency** for both names (any monitoring service), and treat a certificate nobody requested as an incident: revoke it, and find
   out how the domain was validated. The app itself does not look at the logs.
4. **Protect the DNS zone and the ACME account key.** The app's trust in the two hosts rests on both.
5. **Watch the expiry.** An expired certificate stops every app; there is no way past it on the phone.

## The CAA records

A CAA record in the DNS names the authorities (and the ACME accounts) that may issue for a name. **A mistake here stops the renewal of certificates**, and the
app has no way past an expired one: do it on stage first, and renew once before production.

`oidc.biatec.io` and `stage.oidc.biatec.io` are aliases (CNAME) of `de-4.biatec.io` (2026-12-25). A name with a CNAME can have no other record, so CAA cannot be added
to the two names as they are. An authority follows the alias, uses the CAA of its target, and if there is none looks at the parents of the name it was asked for
([Let's Encrypt on CAA](https://letsencrypt.org/docs/caa/), RFC 8659). Three places work:

| Where | What it touches |
| --- | --- |
| **The two hosts, with address records in place of the CNAMEs (recommended)** | Only the two hosts, and names below them without a nearer record. In return the address of `de-4` has to be kept in three places. |
| `de-4.biatec.io` | Every name that is an alias of it, also those of other products on that machine. Every issuer and ACME account any of them uses must be listed, otherwise their renewals fail. |
| `biatec.io` | Every name of the domain without a nearer record: websites, mail and other products too. The same list is needed for all of them. |

The first is recommended because a mistake stays with the authenticator's hosts. Steps, for `stage.oidc.biatec.io` and only then for `oidc.biatec.io`:

1. Find the ACME account on the cluster that issues the certificate: the ingress names the issuer (`cert-manager.io/cluster-issuer`), then
   `kubectl get clusterissuer <issuer> -o jsonpath='{.status.acme.uri}'`. Its `solvers` say `http01` or `dns01`. Different clusters or issuers usually have
   different accounts: each one that issues for the name needs an `issue` line of its own.
2. Replace the CNAME with an A record (and AAAA, if `de-4` ever has one) of the address of `de-4.biatec.io`, and add:

   ```text
   CAA 0 issue "letsencrypt.org; accounturi=<account URI>"
   CAA 0 issuewild ";"
   ```

   `; validationmethods=dns-01` can be added to the first line when every issuer of the name uses that challenge.
3. Check: `dig +short A <host>` gives the address, `dig +short CAA <host>` the two lines (without `dig`: `https://dns.google/resolve?name=<host>&type=CAA`). Today the
   CAA query for both hosts gives only the alias.
4. Renew the certificate once (`cmctl renew <certificate> -n <namespace>`) and see that it becomes ready with a new date. If it does not, delete the CAA
   records: no CAA means no restriction.

While `stage.oidc.biatec.io` is still an alias, a CAA record on `oidc.biatec.io` counts for it too (its parent), so stage comes first here as well.

## What the user reads

Nothing is sent when a certificate is refused, and there is no button to continue. English and Slovak (`lib/security/pinning/pinning_texts.dart`):

| Case | The text says |
| --- | --- |
| No chain to a bundled authority (foreign, self-signed, missing intermediate), or a key that is not pinned | The connection could not be verified; try another network; if it keeps happening, update the app. |
| The certificate is for another name | Which host it was; try another network; tell the provider. |
| Expired by the device's clock | Check the date and time; if they are right, the server has the problem. |
| Not valid yet by the device's clock | The date or time is probably wrong; turn on the automatic date and time. |

A phone whose clock is wrong cannot be told from a certificate that really expired, so the text names both. The check itself always uses the device's clock and is
not relaxed for it. On iOS the Dart client is only told that the check failed: the dates of the certificate then tell the time cases apart, and a wrong name reads as "could not be
verified".

## Installed builds with the old pin

Builds before T-284 accept exactly one key for stage, which the server stopped using on 2026-11-25. They say "The connection to stage.oidc.biatec.io could not be
verified, so nothing was sent. If this keeps happening, update the app." and cannot connect. Their users must install a build with this rule, over the
old one: the enrollment and the two-factor accounts stay (uninstalling first would delete them). Two-factor codes work in the old build without a connection.
There was no production build with a default pin. A build made with `OIDC_PINS` keeps its pins and its behaviour; for Biatec OIDC's own hosts leave the setting
out, or the next new key locks that build out.

## Explicit pins for another provider

A pin is `sha256/` and the Base64 of the SHA-256 of the certificate's SubjectPublicKeyInfo. A release build on iOS or Android needs at least two (the current
key and a backup) and does not start with one. From a server:

```sh
HOST=id.bank.example
openssl s_client -connect $HOST:443 -servername $HOST </dev/null 2>/dev/null \
  | openssl x509 -pubkey -noout \
  | openssl pkey -pubin -outform DER \
  | openssl dgst -sha256 -binary | openssl enc -base64
```

From a certificate file: `openssl x509 -in cert.pem -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256 -binary | openssl enc -base64`.
From a private key (the way to make a backup pin before the key is used): `openssl pkey -in key.pem -pubout -outform DER | openssl dgst -sha256 -binary | openssl enc -base64`.

The provider must keep the key across renewals, or announce a new one in time.

### Rotating a pinned key

1. Generate the new key and compute its pin. If the backup key is the new key, skip to step 3.
2. Release an app version whose pins are `current, backup, new` (three). Wait until almost every installed app has it.
3. Move the server to the new key.
4. Release an app version whose pins are `new, next backup`, and drop the old pin.

If the key must change at once (a compromise), apps without the backup pin stop working until updated: that is the price of pinning a key, and the reason the backup
key is stored somewhere safe.

## Tests

`test/pinning/` holds: real TLS servers on this machine with an authority made by `openssl` at test time (a renewed certificate with a new key connects; a foreign
authority, a self-signed certificate, a missing intermediate, another host name, an expired and a not yet valid certificate are refused before a request is sent,
over HTTPS, the WebSocket and a proxy, and in the phone's sign-in in `test/enrollment/phone_login_test.dart`); the fingerprints of the bundled roots and that Android's and iOS's files carry the same; the chains both hosts sent on
2026-12-25, checked at a fixed time so they do not expire; the pin rule and the build rules; and source checks that no other HTTP client exists in `lib/`.
