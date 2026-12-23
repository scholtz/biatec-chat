#!/usr/bin/env bash
# TEST-036 (BCHAT-053) A failed read of the cluster secret must stop the deploy, not generate a new master key. Runs the committed step against a stub kubectl.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
d=$(mktemp -d); K=$(printf '%032d' 0 | base64)
cat >"$d/kubectl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"get secret"*evidence-master-key*) echo "Unable to connect to the server: net/http: TLS handshake timeout" >&2; exit 1;;
  "get secret "*) printf '%s' '$K' | base64 | tr -d '\n';;
  "apply "*) cat >/dev/null; touch "$d/applied";;
  *) cat /dev/null;;
esac
EOF
chmod +x "$d/kubectl"
step deploy.yml "Sync biatec-chat-generated" | sed 's/\${{[^}]*}}/stage/g' >"$d/step.sh"; [ -s "$d/step.sh" ] || fail TEST-036 "the deploy step was renamed; review BCHAT-053 by hand"
out=$(PATH="$d:$PATH" NAMESPACE=ns POSTGRES_PASSWORD= REDIS_PASSWORD= BUILDERS_INTERNAL_SECRET= VAULT_MASTER_KEY= EVIDENCE_MASTER_KEY= bash -e "$d/step.sh" 2>&1); rc=$?
echo "$out" | grep -v "::notice" | grep ": from"
if [ $rc -eq 0 ] && [ -f "$d/applied" ]; then fail TEST-036 "one failed read: a new evidence master key was generated and applied, exit 0 (BCHAT-053 open)"; fi
pass TEST-036 "the step stops on a read error (exit $rc)"
