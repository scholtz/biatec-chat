#!/usr/bin/env bash
# TEST-063 (BCHAT-080) A biometric change must be noticed at unlock, also when no two-factor secret is stored. Static: looks for a second caller.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need apps/biatec_authenticator/lib/lock/lock_controller.dart 'markBiometricsChanged\('
hits=$(ggrep -lE "markBiometricsChanged\(" -- apps/biatec_authenticator/lib | grep -vE "codes/codes_controller.dart|lock/lock_controller.dart" || true)
[ -n "$hits" ] || fail TEST-063 "only reading a two-factor secret reports a biometric change (BCHAT-080 open)"
echo "$hits"; pass TEST-063 "another caller reports biometric changes; confirm with a widget test"
