#!/usr/bin/env bash
# Verifies k8s/stage/dex-beta-ingress.yaml (https://beta.dex.biatec.io/chat) against a REAL ingress-nginx, in a throwaway kind
# cluster: the DEX app and the Biatec Chat backend are replaced by two tiny fakes that echo what they receive, and the DEX
# repo's own Ingresses (catch-all and the old ExternalName route) are present in their namespace, the hardest case for the
# routing. A second ingress-nginx stands for the DEX cluster and forwards /chat over verified HTTPS (dex-side.yaml).
#
#   k8s/stage/dex-beta-ingress-test/run.sh            # creates the cluster, runs the checks, deletes the cluster
#   RENDER_ONLY=1 k8s/stage/dex-beta-ingress-test/run.sh   # only the checks of the rendered overlays (CI; kubectl and python3)
#   KEEP=1 k8s/stage/dex-beta-ingress-test/run.sh     # keeps the cluster for poking at (kind delete cluster --name biatec-chat-dex-beta-ingress)
#
# Needs: docker, kind, kubectl (with kustomize), curl, python3, openssl 3. About four minutes (images are pulled the first time). It
# refuses to run against a cluster that already exists (REUSE=1 to do it anyway: it then installs both controllers and the fakes
# into it and leaves them there).
# What it proves:
#   - /chat and everything below it reaches the chat backend with the FULL path, query, Host and Origin/Cookie (the backend,
#     not the ingress, decides what it answers there), and server-sent events are not buffered;
#   - everything else on the host (including /chatty, /chat-x, /chat1 and the like) still reaches the DEX app;
#   - another host is not routed;
#   - /chat is served over HTTPS only: plain HTTP is redirected and never reaches the backend (BCHAT-043);
#   - the hop from the DEX cluster works with the certificate of stage.chat.biatec.io verified by issuer chain and host name: it
#     survives a renewal with a new key, and a certificate of another issuer or for another name is refused. The certificates are
#     made here, for this run only.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$DIR/../../.." && pwd)"
CLUSTER="${CLUSTER:-biatec-chat-dex-beta-ingress}"
CTX="kind-$CLUSTER"
PORT="${PORT:-8088}"          # the chat cluster's controller, http
TLS_PORT="${TLS_PORT:-8448}"  # the same controller, https
DEX_PORT="${DEX_PORT:-8089}"  # the DEX cluster's controller, http
INGRESS_NGINX="${INGRESS_NGINX:-controller-v1.12.1}"
WORK="$(mktemp -d)"
CREATED=0
# Git Bash on Windows runs native kind/kubectl/python: they need Windows paths. Elsewhere this is a no-op.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
# Only a cluster this run created is deleted: one that already existed (CLUSTER=...) is left alone.
trap 'cd /; rm -rf "$WORK"; if [ "$CREATED" = 1 ] && [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; fi' EXIT

k() { kubectl --context "$CTX" "$@"; }
fail=0
check() { # check <description> <expected substring> <actual>
  if [[ "$3" == *"$2"* ]]; then echo "ok:   $1"; else echo "FAIL: $1 (wanted '$2', got '${3:0:160}')"; fail=1; fi
}
# The paths (/chat/...) are arguments of a native python on Windows: without the switch Git Bash would rewrite them.
CLIENT="$(native "$DIR/client.py")"
client() { MSYS_NO_PATHCONV=1 python3 "$CLIENT" "$@"; }
# As the DEX cluster forwards today: https without a TLS name, the certificate not checked.
get() { local path="$1"; shift; client get "$TLS_PORT" - "$path" "$@"; }

echo "== the rendered overlays"
python3 - "$(native "$REPO")" "$(native "$WORK/under-test.yaml")" <<'PY'
import re, subprocess, sys

def plain_http(ingress):
    """Why ingress-nginx would answer this rendered Ingress over plain http, or None (BCHAT-043)."""
    def flag(name):
        m = re.search(rf"^    nginx\.ingress\.kubernetes\.io/{name}: (.*)$", ingress, re.M)
        return m and m[1].strip("\"'")
    def section(key):  # a list directly under spec, as kustomize prints it
        m = re.search(rf"^  {key}:\n((?:  (?:-| ).*\n?)*)", ingress, re.M)
        return m[1] if m else ""
    if flag("ssl-redirect") not in (None, "true"):
        return "ssl-redirect is switched off"
    if flag("force-ssl-redirect") == "true":
        return None
    # Without the forced redirect only a host with a certificate is redirected, so every rule needs a host that a tls entry names.
    covered = [h.strip("\"'") for h in re.findall(r"^    - (\S+)$", section("tls"), re.M)]
    rules = re.findall(r"^  - (.*)$", section("rules"), re.M)
    if not rules:
        return "it has no rules (a default backend serves every host)"
    for rule in rules:
        host = rule.removeprefix("host: ").strip("\"'") if rule.startswith("host: ") else None
        if host is None or not (host in covered or "*." + host.partition(".")[2] in covered):
            return f"no tls entry names the host {host or '(any)'}"
    return None

def ingresses(overlay):
    rendered = subprocess.run(["kubectl", "kustomize", f"{sys.argv[1]}/k8s/{overlay}"], check=True, capture_output=True, text=True, encoding="utf-8").stdout
    docs = [d for d in re.split(r"\n---\s*\n", rendered) if re.search(r"^kind: Ingress$", d, re.M)]
    found = {re.search(r"^  name: (\S+)\s*$", d, re.M)[1]: d for d in docs}
    assert found and len(found) == len(docs)
    for name, d in found.items():
        assert not plain_http(d), f"k8s/{overlay}: the Ingress {name} answers over plain http: {plain_http(d)}"
    return found

stage, main = ingresses("stage"), ingresses("main")
assert "biatec-chat-dex-beta" in stage and "biatec-chat-dex-beta" not in main, "the DEX beta host is routed on stage only"
dex = stage["biatec-chat-dex-beta"]
assert "namespace: biatec-chat-stage" in dex
assert "tls:" not in dex and "cert-manager.io" not in dex, "the host certificate belongs to the DEX Ingress"

# The check itself: each of these changes to a good Ingress has to be noticed.
own, redirect = stage["biatec-chat-backend"], '    nginx.ingress.kubernetes.io/force-ssl-redirect: "true"\n'
def changed(ingress, old, new):
    assert ingress.count(old) == 1, f"expected one {old!r}"
    return ingress.replace(old, new)
off = '  annotations:\n    nginx.ingress.kubernetes.io/ssl-redirect: "false"\n'
for what, bad, reason in [
    ("no tls block and no forced redirect", changed(dex, redirect, ""), "no tls entry"),
    ("ssl-redirect false with a tls block", changed(own, "  annotations:\n", off), "switched off"),
    ("ssl-redirect false with the forced redirect", changed(dex, "  annotations:\n", off), "switched off"),
    ("a tls block for another host", changed(own, "    - stage.chat.biatec.io\n", "    - other.example\n"), "no tls entry"),
    ("a second rule host that the tls block does not name", changed(own, "  rules:\n", "  rules:\n  - host: other.example\n"), "no tls entry"),
    ("a rule for any host", changed(own, "  - host: stage.chat.biatec.io\n    http:", "  - http:"), "no tls entry"),
]:
    assert reason in (plain_http(bad) or ""), f"the plain http check misses: {what}"
    print(f"ok:   the check refuses {what}")
# The backend's own Ingress comes along: its certificate is the one that the DEX cluster verifies.
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(dex + "\n---\n" + own)
PY
echo "ok:   every Ingress of stage and main is https only; the DEX beta host is on stage only and has no certificate here"
[ "${RENDER_ONLY:-0}" != 1 ] || exit 0

echo "== cluster"
cat > "$WORK/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - {containerPort: 80, hostPort: $PORT, listenAddress: 127.0.0.1, protocol: TCP}
      - {containerPort: 443, hostPort: $TLS_PORT, listenAddress: 127.0.0.1, protocol: TCP}
      - {containerPort: 8080, hostPort: $DEX_PORT, listenAddress: 127.0.0.1, protocol: TCP}
EOF
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  [ "${REUSE:-0}" = 1 ] || { echo "The kind cluster $CLUSTER already exists; delete it (kind delete cluster --name $CLUSTER), pick another CLUSTER, or set REUSE=1." >&2; exit 1; }
else
  CREATED=1 # before the attempt: a create that fails halfway must not leave its cluster behind
  kind create cluster --config "$(native "$WORK/kind.yaml")" --wait 120s >/dev/null
fi
curl -fsSL "https://raw.githubusercontent.com/kubernetes/ingress-nginx/$INGRESS_NGINX/deploy/static/provider/kind/deploy.yaml" > "$WORK/ingress-nginx.yaml"
k apply -f "$(native "$WORK/ingress-nginx.yaml")" >/dev/null
# The DEX cluster's controller: the same manifest with its own namespace, names, class and host ports.
sed -e 's#ingress-nginx#dex-ingress#g' -e 's#registry.k8s.io/dex-ingress/#registry.k8s.io/ingress-nginx/#' \
    -e 's#--ingress-class=nginx$#--ingress-class=nginx-dex#' -e 's#^  name: nginx$#  name: nginx-dex#' \
    -e 's#hostPort: 80$#hostPort: 8080#' -e 's#hostPort: 443$#hostPort: 8443#' "$WORK/ingress-nginx.yaml" > "$WORK/dex-ingress.yaml"
k apply -f "$(native "$WORK/dex-ingress.yaml")" >/dev/null
k -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=240s >/dev/null
k -n dex-ingress rollout status deployment/dex-ingress-controller --timeout=240s >/dev/null
# The existing DEX ingress uses the regex path /(.*) with pathType Prefix, which a STRICT admission webhook (default since
# ingress-nginx 1.8) rejects; the production controller accepts it, so strictness is switched off here for that one object.
k -n ingress-nginx patch cm ingress-nginx-controller --type merge -p '{"data":{"strict-validate-path-type":"false"}}' >/dev/null

echo "== the DEX side (fakes.yaml), then the Ingresses under test: rendered from the stage overlay"
k apply -f "$(native "$DIR/fakes.yaml")" >/dev/null
k -n biatec rollout status deploy/fake-dex --timeout=180s >/dev/null
k -n biatec-chat-stage rollout status deploy/fake-chat --timeout=180s >/dev/null
# The admission webhook may not answer for a moment after the controller became ready, and the config reload takes a few seconds.
# The old route exists first, so it is the older Ingress: the one under test must still win.
for attempt in 1 2 3 4 5 6; do k apply -f "$(native "$WORK/under-test.yaml")" >/dev/null 2>&1 && break || sleep 5; done
k apply -f "$(native "$WORK/under-test.yaml")" >/dev/null
# Wait until both routes answer (the controller reloads nginx after the ingresses appear), at most about a minute.
for attempt in $(seq 1 30); do
  [[ "$(get /)" == DEX-APP* && "$(get /chat/session/probe)" == CHAT-BACKEND* ]] && break
  [ "$attempt" = 30 ] && { echo "NOT READY: the controller did not route both the DEX app and /chat within a minute (not a routing result)" >&2; exit 2; }
  sleep 2
done

echo "== the chat backend (full path kept), over https as the DEX cluster forwards today"
for p in /chat/session/probe /chat/chat/messages "/chat/auth/login?req=1&nonce=a+b" /chat/public/chat \
         /chat/.well-known/evidence-jwks.json "/chat/session/probe?x=%20y" /chat /chat/ /chat/health /chat/contracts; do
  check "$p reaches the chat backend with its full path" "CHAT-BACKEND method=GET path=$p host=beta.dex.biatec.io" "$(get "$p")"
done
check "/CHAT/session/probe (the regex is case-insensitive; the backend answers it with a 404)" "CHAT-BACKEND method=GET path=/CHAT/session/probe" "$(get /CHAT/session/probe)"
check "POST keeps Origin and Cookie" "origin=https://beta.dex.biatec.io cookie=__Host-biatec_session=abc" \
  "$(get /chat/chat/messages POST 'Origin: https://beta.dex.biatec.io' 'Cookie: __Host-biatec_session=abc')"
check "no forwarded prefix is added" "xfp=None" "$(get /chat/session/probe)"

echo "== the DEX app"
for p in / /markets /assets/x.js /chatty /chat-x /chat1 /chatx/chat/session /static/chat/session "/?q=chat"; do
  check "$p stays with the DEX app" "DEX-APP path=$p host=beta.dex.biatec.io" "$(get "$p")"
done

echo "== plain http"
http() { curl -s -m 10 -w '\nstatus=%{http_code} to=%{redirect_url}\n' -H 'Host: beta.dex.biatec.io' "$@"; }
for p in /chat/session/probe "/chat/auth/login?req=1&nonce=a+b" /chat; do
  for m in GET POST; do
    answer="$(http -X "$m" "http://127.0.0.1:$PORT$p")"
    check "$m $p is redirected to https" "status=308 to=https://beta.dex.biatec.io$p" "${answer##*$'\n'}"
    [[ "$answer" != *CHAT-BACKEND* ]] || { echo "FAIL: $m $p reached the chat backend over plain http"; fail=1; }
  done
done
check "the redirect is limited to /chat" "DEX-APP path=/markets" "$(http "http://127.0.0.1:$PORT/markets")"

echo "== server-sent events are not buffered (events about a second apart, not all at the end)"
# The fake backend sends four events one second apart. Buffered, they would all arrive together at the end; streamed, the
# first and the last are about three seconds apart. One process reads the stream and stamps each event as it arrives, so the
# measurement itself adds no delay between events.
stream="$(client sse "$TLS_PORT" - /chat/chat/stream)"
if [[ "$stream" =~ ^([0-9]+)\ ([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" -ge 4 ] && [ "${BASH_REMATCH[2]}" -ge 2000 ]; then
  echo "ok:   ${BASH_REMATCH[1]} events over ${BASH_REMATCH[2]} ms"
else echo "FAIL: the stream was buffered or cut (events and milliseconds: $stream)"; fail=1; fi

echo "== another host"
check "an unknown host is not routed" "404" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: other.example' "http://127.0.0.1:$PORT/chat/session/probe")"

echo "== the hop from the DEX cluster, with the certificate of the chat cluster verified (dex-side.yaml)"
# Intermediates as in Let's Encrypt's longest default chain: three between the certificate and the root.
ca() { # ca <name> [issuer]
  printf '[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=test %s\n[ext]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' "$1" > "$1.cnf"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -config "$1.cnf" -extensions ext -keyout "$1.key" -out "$1.pem" ${2:+-CA "$2.pem" -CAkey "$2.key"} 2>openssl.log || { cat openssl.log >&2; exit 2; }
}
leaf() { # leaf <name> <host name> <issuer> [further intermediates]: a new key every time, as cert-manager makes one at every renewal
  printf '[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=%s\n[ext]\nsubjectAltName=DNS:%s\nbasicConstraints=critical,CA:FALSE\n' "$2" "$2" > "$1.cnf"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -config "$1.cnf" -extensions ext -keyout "$1.key" -out "$1.pem" -CA "$3.pem" -CAkey "$3.key" 2>openssl.log || { cat openssl.log >&2; exit 2; }
  local issuer; for issuer in "${@:3}"; do [ "$issuer" = otherroot ] || cat "$issuer.pem" >> "$1.pem"; done
}
tls_secret() { k -n "$1" create secret tls "$2" --cert="$3.pem" --key="$3.key" --dry-run=client -o yaml | k apply -f - >/dev/null; }
serve() { # serve <certificate>: replaces the certificate as a renewal does and waits until the chat cluster presents it
  tls_secret biatec-chat-stage biatec-chat-stage-tls "$1"
  for attempt in $(seq 1 45); do
    [ "$(client cert "$TLS_PORT" stage.chat.biatec.io "$1.pem")" = same ] && break
    [ "$attempt" = 45 ] && { echo "NOT READY: the chat cluster does not present the certificate '$1'" >&2; exit 2; }
    sleep 2
  done
  # What is tested is a new handshake: a kept-alive connection or a resumed TLS session was verified with the previous certificate.
  k -n dex-ingress exec deploy/dex-ingress-controller -- nginx -s reload >/dev/null 2>&1
  sleep 5
}
cd "$WORK"
ca root; ca cross root; ca generation cross; ca issuer1 generation; ca issuer2 root; ca otherroot
leaf first stage.chat.biatec.io issuer1 generation cross
leaf renewed stage.chat.biatec.io issuer2
leaf otherissuer stage.chat.biatec.io otherroot
leaf othername other.example issuer1 generation cross
# ingress-nginx presents its default certificate for a host whose own one is for another name. The default here is that very
# certificate, of the right issuer, so that only the check of the name can refuse it.
tls_secret ingress-nginx default-cert othername
if ! k -n ingress-nginx get deploy ingress-nginx-controller -o yaml | grep -q default-ssl-certificate; then
  k -n ingress-nginx patch deploy ingress-nginx-controller --type json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--default-ssl-certificate=ingress-nginx/default-cert"}]' >/dev/null
fi
k -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=240s >/dev/null
# dex-side.yaml with this cluster's namespace, class and address of the chat cluster; every other line is used as it is.
python3 - "$(native "$DIR/dex-side.yaml")" "$(native "$WORK/dex-side.yaml")" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
for old, new, times in [("  namespace: biatec\n", "  namespace: dex-cluster\n", 2),
                        ('ingress.class: "nginx"', 'ingress.class: "nginx-dex"', 1),
                        ("externalName: stage.chat.biatec.io", "externalName: ingress-nginx-controller.ingress-nginx.svc.cluster.local", 1),
                        ('"biatec/biatec-chat-upstream-ca"', '"dex-cluster/biatec-chat-upstream-ca"', 1)]:
    assert text.count(old) == times, f"dex-side.yaml: expected {times} x {old!r}"
    text = text.replace(old, new)
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(text)
PY
k create namespace dex-cluster --dry-run=client -o yaml | k apply -f - >/dev/null
k -n dex-cluster create secret generic biatec-chat-upstream-ca --from-file=ca.crt=root.pem --dry-run=client -o yaml | k apply -f - >/dev/null
for attempt in 1 2 3 4 5 6; do k apply -f "$(native "$WORK/dex-side.yaml")" >/dev/null 2>&1 && break || sleep 5; done
k apply -f "$(native "$WORK/dex-side.yaml")" >/dev/null
hop() { http "http://127.0.0.1:$DEX_PORT/chat/session/probe?x=1"; }
served="CHAT-BACKEND method=GET path=/chat/session/probe?x=1 host=beta.dex.biatec.io"
refused() { # refused <description> <the reason in the log of the DEX cluster's controller>
  local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  check "$1" "status=502" "$(hop)"
  sleep 1
  check "  and the log says why" "$2" "$(k -n dex-ingress logs deploy/dex-ingress-controller --since-time="$since" | grep -o 'upstream SSL certificate .*while SSL' | tr '\n' ' ')"
}
serve first
for attempt in $(seq 1 30); do [[ "$(hop)" == CHAT-BACKEND* ]] && break; sleep 2; done
check "a certificate of the trusted root (three intermediates) for stage.chat.biatec.io is accepted" "$served" "$(hop)"
# The check that docs/integration-biatec-dex.md gives to the DEX owner: a 200 alone looks the same without the verification.
in_effect="$(k -n dex-ingress exec deploy/dex-ingress-controller -- nginx -T 2>/dev/null \
  | sed -n '/## start server beta.dex.biatec.io/,/## end server/p' | grep -E 'proxy_ssl_(verify|verify_depth|name|server_name) ' | tr -s ' \t' ' ' || true)"
for line in "proxy_ssl_verify on;" "proxy_ssl_verify_depth 3;" "proxy_ssl_name stage.chat.biatec.io;" "proxy_ssl_server_name on;"; do
  check "nginx.conf of the DEX cluster's controller has '$line'" "$line" "$in_effect"
done
serve renewed
check "so is the renewed one, with a new key and another intermediate, and nothing changed on the DEX side" "$served" "$(hop)"
serve otherissuer
refused "a certificate of another root is refused" "certificate verify error"
serve othername
refused "a certificate of the trusted root for another name is refused" "certificate does not match"
serve first
check "the right certificate is accepted again" "$served" "$(hop)"

[ "$fail" = 0 ] && echo "ALL CHECKS PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
