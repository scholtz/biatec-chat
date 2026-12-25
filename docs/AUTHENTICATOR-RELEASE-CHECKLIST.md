# Biatec Authenticator: signed release checklist

Work through this for every build that leaves the team. Tick each line in the release pull request or ticket. The automated parts run
in CI ([ci.yml](../.github/workflows/ci.yml), job `authenticator` and `authenticator-security`); the rest is by hand. Context:
[AUTHENTICATOR-SECURITY.md](AUTHENTICATOR-SECURITY.md).

## Before the build

- [ ] `main` is green: `flutter analyze`, `flutter test`, the hardening and pinning tests, the OSV scan, the lockfile check, the
      gates and the matrix check.
- [ ] `docs/AUTHENTICATOR-SECURITY.md`: no row got worse since the last release; every open item still has an owner or a task.
- [ ] Dependencies reviewed: the SBOM of the commit is attached to the release; nothing new was added without a reason.
- [ ] The bundled authorities are still the ones Let's Encrypt issues from ([its page](https://letsencrypt.org/certificates/) against the table in
      [AUTHENTICATOR-PINNING.md](AUTHENTICATOR-PINNING.md)), and `OIDC_PINS` is not set for Biatec OIDC's hosts. A build for another provider: its pins
      are valid and the backup pin is not the one in use.
- [ ] `version` in `pubspec.yaml` is the release version, and `appVersion` in `lib/settings/app_info.dart` equals it (a test checks).
- [ ] The Biatec OIDC the build points at is the production one and its settings API is on (`CONSENT_SETTINGS_API`).

## The build

- [ ] Built in CI or on a clean machine from the release tag, never from a working copy, with `--dart-define=APP_BUILD=<the number after the plus sign of the version>`
      and, until Biatec OIDC sends a minimum build, `--dart-define=BUILD_EXPIRES=<a date about a year ahead>` (UTC).
- [ ] Android: `flutter build appbundle --release --obfuscate --split-debug-info=<folder> --dart-define=OIDC_BASE_URL=<production>
      --dart-define=RELEASE_CERT_SHA256=<digest of the release certificate>`. Without the digest the release build refuses to open.
- [ ] Android: `-PplayIntegrityProject=<the release's Google Cloud project number>` is set (Play Integrity needs it; the app is linked to that project in Play
      Console). Without it the app enrolls without an attestation.
- [ ] iOS: archived with the release provisioning profile; the App Attest capability is on the App ID and `Runner.entitlements` says
      `production`.
- [ ] Signed with the **release** key (Play App Signing upload key or the iOS distribution certificate), which exists only in the
      release secret store. Never the debug key, never a key in the repository, never in a CI log.
- [ ] The release certificate's SHA-256 was computed from the signed artifact (`apksigner verify --print-certs`) and is the value in
      `RELEASE_CERT_SHA256`.
- [ ] The debug symbols (`--split-debug-info` folder) are stored encrypted and kept for the life of the release.
- [ ] The build is not debuggable (`android:debuggable` absent in the merged manifest) and logs nothing (the hardening test, run with
      `REQUIRE_MERGED_MANIFEST=1`, passes on this build's merged manifest).

## Checks on the signed build, on devices (open item O-1)

- [ ] Fresh install on an Android phone with StrongBox, one without, and an iPhone: enroll, approve, add a two-factor account by QR,
      link and key, copy a code, lock and unlock, lose and re-enroll a biometric (the changed-biometrics screen shows, before any prompt).
- [ ] On a phone with Android 9 or 10 that has the previous release and two-factor accounts: update, unlock with a finger, and the codes are
      there; add a second finger in the phone's settings, and the app says that the biometrics changed. On an emulator the second finger is not
      noticed on Android 10 (its fingerprint hardware keeps its identifier), so this needs a phone.
- [ ] On a phone with Android 12, 13 or 14 that also unlocks with a weaker face check: unlock the phone with the face, open the app with a finger. Codes
      either open or the app says to lock the phone and unlock it with its PIN; after that they open. It never says that the biometrics changed.
- [ ] On an iPhone (the Swift code was never run): add a second finger or an alternate face while the app is in the background, come back within
      the lock delay, and the app says that the biometrics changed; open a dialog, lock the phone, and only the lock screen is there.
- [ ] The camera permission is asked only when the scanner opens; no other permission prompt appears.
- [ ] Screenshots and screen recording show a blank screen on the secure area; the app switcher shows no data.
- [ ] A rooted or jailbroken phone, a debugger and Frida each close the app (and the same build opens on a healthy phone).
- [ ] The proxy test: a user-installed CA cannot intercept; the connection to Biatec OIDC fails closed on a certificate from an authority that is not bundled.
- [ ] Backup and restore, on a device: create a backup (fingerprint first, then the share sheet), restore it on a second phone or after erasing, the codes match; a wrong passphrase and a file with one changed byte give the same message; after adding a fingerprint in the phone's settings the restore action on the "fingerprints changed" screen brings the accounts back.
- [ ] No backup contains app data: `adb backup` yields nothing, and a device backup restored elsewhere has no vault or keys.
- [ ] The clipboard is cleared 30 seconds after a copy, and a clipboard preview shows the code hidden (Android 13 and later).

## Release

- [ ] The independent penetration test report has no open critical or high finding (open item O-2), or each is accepted in writing
      with an owner.
- [ ] Staged rollout started at a small percentage; crash and support channels watched. The authenticator has no analytics, so the
      stores' own crash reports and the support mailbox are the signal.
- [ ] The store privacy forms match [AUTHENTICATOR-STORE-PRIVACY.md](AUTHENTICATOR-STORE-PRIVACY.md) and the app's Privacy screen.
- [ ] The security contact for reports is published in the store listing and in the pen-test brief. (No contact is named yet:
      owner: user.)
- [ ] A way to withdraw: the previous version is kept, and Biatec OIDC can refuse a build that is too old (`X-Biatec-Min-App-Build`, required-changes row 24).

## After the release

- [ ] Tag the release; attach the SBOM and the signed artifact's digest.
- [ ] Rotate nothing by accident: if a signing or pinning key was touched, record why and when.
