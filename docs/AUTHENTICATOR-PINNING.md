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
| The Dart client: every HTTPS call, the sign-in, and the WebSocket of the device channel | The bundled roots | `lib/security/pinning/` |
| Android's own network stack (second line) | The same roots as the only trust anchors | `android/app/src/main/res/xml/network_security_config.xml`, `res/raw/biatec_oidc_authorities.pem`; the debug build has the same block |
| iOS's own network stack (second line) | The keys of the same roots; iOS also asks its own list of authorities | `NSPinnedDomains` in `ios/Runner/Info.plist` |

`dart:io` ignores Android's and iOS's files, which is why the Dart client carries the list itself. The Android file has no `pin-set` on purpose:
Android silently stops enforcing one after its expiration date.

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
- YR and YE are not yet in the lists of Apple, Google, Microsoft and Mozilla (CCADB, 2026-12-25). The Dart client and Android's file do not need
  that. iOS's own stack still needs the chain to X1.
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
   Do not switch the issuer (also not cert-manager's fallback issuer) before an app with that issuer's root is installed nearly everywhere.
2. **Add CAA records.** On 2026-12-25 neither host nor `biatec.io` has one, so any public authority may issue. With them only Let's Encrypt may, and only
   to Biatec's own ACME account by the challenge it uses. Take the account from `kubectl get clusterissuer <issuer> -o jsonpath='{.status.acme.uri}'` on the
   cluster that issues these certificates (`<issuer>` is the one the ingress of the host names; its `solvers` say `http01` or `dns01`), and set for
   `oidc.biatec.io` and for `stage.oidc.biatec.io`:

   ```text
   CAA 0 issue "letsencrypt.org; accounturi=<account URI>; validationmethods=<http-01 or dns-01>"
   CAA 0 issuewild ";"
   ```

   A wrong account or method stops the renewal: check that the next one succeeds. `dns-01` is the stronger choice (an `http-01` challenge can also be
   answered by whoever controls the web server or the route to it). The records on
   the two hosts do not touch other names under `biatec.io`.
3. **Watch Certificate Transparency** for both names (any monitoring service), and treat a certificate nobody requested as an incident: revoke it, and find
   out how the domain was validated. The app itself does not look at the logs.
4. **Protect the DNS zone and the ACME account key.** Whoever controls either can get a certificate the app accepts.
5. **Watch the expiry.** An expired certificate stops every app; there is no way past it on the phone.

## What the user reads

Nothing is sent when a certificate is refused, and there is no button to continue. English and Slovak (`lib/security/pinning/pinning_texts.dart`):

| Case | The text says |
| --- | --- |
| No chain to a bundled authority (foreign, self-signed, missing intermediate), or a key that is not pinned | The connection could not be verified; try another network; if it keeps happening, update the app. |
| The certificate is for another name | Which host it was; try another network; tell the provider. |
| Expired by the device's clock | Check the date and time; if they are right, the server has the problem. |
| Not valid yet by the device's clock | The date or time is probably wrong; turn on the automatic date and time. |

A phone whose clock is wrong cannot be told from a certificate that really expired, so the text names both. The check itself always uses the device's clock and is
not relaxed for it. iOS only reports that the check failed: the dates of the certificate then tell the time cases apart, and a wrong name reads as "could not be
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
over HTTPS, the WebSocket and a proxy); the fingerprints of the bundled roots and that Android's and iOS's files carry the same; the chains both hosts sent on
2026-12-25, checked at a fixed time so they do not expire; the pin rule and the build rules; and source checks that no other HTTP client exists in `lib/`.
