#!/usr/bin/env bash
# TEST-069 (BCHAT-086) Setup-key and backup-passphrase fields must switch off keyboard learning. Static.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
bad=0
for f in lib/codes/add/add_account_screen.dart lib/codes/backup_screen.dart; do
  need "apps/biatec_authenticator/$f" 'enableSuggestions: false'
  a=$(grep -c "enableSuggestions: false" "$ROOT/apps/biatec_authenticator/$f"); b=$(grep -c "enableIMEPersonalizedLearning: false" "$ROOT/apps/biatec_authenticator/$f")
  echo "$f: $a secret fields, $b without keyboard learning"; [ "$b" -ge "$a" ] || bad=1
done
[ $bad = 0 ] || fail TEST-069 "secret fields allow keyboard learning (BCHAT-086 open)"
pass TEST-069 "every secret field switches keyboard learning off"
