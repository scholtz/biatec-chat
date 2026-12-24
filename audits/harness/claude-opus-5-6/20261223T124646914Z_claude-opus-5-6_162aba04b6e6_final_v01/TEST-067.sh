#!/usr/bin/env bash
# TEST-067 (BCHAT-084) "Erase everything" must remove the encrypted backup copies the app left in its temporary folders. Static.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
need apps/biatec_authenticator/lib/privacy/phone_eraser.dart 'Future<EraseResult'
hits=$(ggrep -nE "getTemporaryDirectory|biatecbackup|deleteCopies|BackupFiles" -- apps/biatec_authenticator/lib/privacy apps/biatec_authenticator/lib/shell/app_shell.dart | grep -v '^$' || true)
[ -n "$hits" ] || fail TEST-067 "the eraser never touches the backup copies (BCHAT-084 open)"
echo "$hits"; pass TEST-067 "the eraser refers to backup copies; confirm with a unit test"
