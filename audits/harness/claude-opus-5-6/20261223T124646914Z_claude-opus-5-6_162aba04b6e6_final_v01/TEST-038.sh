#!/usr/bin/env bash
# TEST-038 (BCHAT-055) On Android 9 and 10 the vault key must need a strong biometric for every use (duration -1), or those versions must not be supported. Static; the effect needs a device.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
v=apps/biatec_authenticator/android/app/src/main/kotlin/io/biatec/authenticator/VaultPlugin.kt; g=apps/biatec_authenticator/android/app/build.gradle.kts
need "$v" setUserAuthentication; need "$g" minSdk
sdk=$(grep -oE "minSdk = [^/]*" "$ROOT/$g" | grep -oE "[0-9]+" | sort -n | tail -1)
[ "${sdk:-0}" -ge 30 ] && pass TEST-038 "minSdk is $sdk"
grep -qE "setUserAuthenticationValidityDurationSeconds\((VAULT_AUTH_SECONDS|[1-9])" "$ROOT/$v" && fail TEST-038 "minSdk $sdk and a positive validity duration: the phone PIN unlocks the key and a new fingerprint does not invalidate it (BCHAT-055 open)"
pass TEST-038 "no positive validity duration below API 30; confirm on a device"
