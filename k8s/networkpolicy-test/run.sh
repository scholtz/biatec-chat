#!/usr/bin/env bash
# Tries the network policies of the rendered overlays in a throwaway kind cluster whose network plugin enforces them (BCHAT-016, BCHAT-005).
#
#   k8s/networkpolicy-test/run.sh                 # kindnet, kind's own plugin
#   CNI=calico k8s/networkpolicy-test/run.sh      # the same checks with Calico
#   KEEP=1 k8s/networkpolicy-test/run.sh          # keeps the cluster; prints how to reach it and how to delete it
#
# Needs: docker, kind, kubectl (with kustomize), python3 with PyYAML. Three to six minutes (images are pulled the first time). It uses a
# kubeconfig of its own, never the current one, contacts no Biatec service, and refuses to run if its cluster or network already exists.
#
# Both overlays are applied as rendered, in their own namespaces, with the real Postgres and Redis. Replaced: the images of the backend, the
# sidecar and the demo (a stand-in that listens on the same port, so the committed probes run) and, on stage, the volumes of the real node.
# Every connection is tried first without policies, where each one must work: a refusal afterwards is then the policy's doing.
# It shows what these policies do on this plugin; which plugin the real cluster has, and whether it enforces policies at all, it cannot show.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K8S="$(cd "$DIR/.." && pwd)"
CLUSTER="${CLUSTER:-biatec-chat-netpol}"
CNI="${CNI:-kindnet}"
CALICO_VERSION="${CALICO_VERSION:-v3.30.3}"
AGNHOST="registry.k8s.io/e2e-test-images/agnhost:2.53"
OUTSIDE="$CLUSTER-outside"   # a docker network and a container on it: the internet
PUBLIC_NET=203.0.113.0/24 PUBLIC_IP=203.0.113.200   # documentation addresses, not private ones
CLUSTER_PUBLIC_IP=198.51.100.10                     # the "public" address of the cluster's own ingress
WORK="$(mktemp -d)"
# Git Bash on Windows runs native kind/kubectl/python: they need Windows paths, and must not have /paths in arguments rewritten.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
export MSYS_NO_PATHCONV=1 KUBECONFIG
KUBECONFIG="$(native "$WORK/kubeconfig")"
k() { kubectl --context "kind-$CLUSTER" "$@"; }

# Only what this run created is deleted.
CREATED_CLUSTER=0 CREATED_NETWORK=0 CREATED_CONTAINERS=()
cleanup() {
  if [ "${KEEP:-0}" = 1 ]; then
    echo "Kept: export KUBECONFIG=$KUBECONFIG; delete with: kind delete cluster --name $CLUSTER; docker rm -f ${CREATED_CONTAINERS[*]:-}; docker network rm $OUTSIDE"
    return
  fi
  [ "$CREATED_CLUSTER" = 0 ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  [ "${#CREATED_CONTAINERS[@]}" = 0 ] || docker rm -f "${CREATED_CONTAINERS[@]}" >/dev/null 2>&1 || true
  [ "$CREATED_NETWORK" = 0 ] || docker network rm "$OUTSIDE" >/dev/null 2>&1 || true
  rm -rf "${WORK:?}"
}
trap cleanup EXIT

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || docker network inspect "$OUTSIDE" >/dev/null 2>&1; then
  echo "The kind cluster $CLUSTER or the docker network $OUTSIDE already exists; delete it or set another CLUSTER." >&2; exit 1
fi

echo "== cluster ($CNI)"
{
  echo "kind: Cluster"
  echo "apiVersion: kind.x-k8s.io/v1alpha4"
  [ "$CNI" = kindnet ] || printf 'networking: {disableDefaultCNI: true, podSubnet: 192.168.0.0/16}\n'
  echo "nodes: [{role: control-plane}, {role: worker}]"
} > "$WORK/kind.yaml"
CREATED_CLUSTER=1 # before the attempt: a create that fails halfway must not leave its cluster behind
kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --config "$(native "$WORK/kind.yaml")" >/dev/null
case "$CNI" in
  kindnet) ;;
  calico) k apply -f "https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml" >/dev/null ;;
  *) echo "CNI must be kindnet or calico" >&2; exit 1 ;;
esac
k wait node --all --for=condition=Ready --timeout=300s >/dev/null
k -n kube-system rollout status deployment/coredns --timeout=300s >/dev/null

# Two servers outside the cluster: one with a public address, one with a private one (on kind's own network), each on 443 and 8080.
serve=(-e SERVE_PORT_443=443 -e SERVE_PORT_8080=8080 "$AGNHOST" porter)
CREATED_NETWORK=1; docker network create --subnet "$PUBLIC_NET" "$OUTSIDE" >/dev/null
CREATED_CONTAINERS+=("$CLUSTER-public"); docker run -d --name "$CLUSTER-public" --network "$OUTSIDE" --ip "$PUBLIC_IP" "${serve[@]}" >/dev/null
CREATED_CONTAINERS+=("$CLUSTER-private"); docker run -d --name "$CLUSTER-private" --network kind "${serve[@]}" >/dev/null
for n in $(kind get nodes --name "$CLUSTER"); do docker network connect "$OUTSIDE" "$n"; done
PRIVATE_IP="$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$CLUSTER-private")"
NODE_IP="$(k get node "$CLUSTER-control-plane" -o 'jsonpath={.status.addresses[?(@.type=="InternalIP")].address}')"
NODE_IP="${NODE_IP%% *}"

echo "== the overlays as rendered, without their policies"
# <overlay>.yaml: everything but the policies; <overlay>-policies.yaml: the policies, unchanged; <overlay>-component.yaml: the policy of the
# optional component, kept apart by its name, so that the steps below are the same whether or not the overlay already uses the component.
python3 - "$(native "$K8S")" "$(native "$WORK")" "$AGNHOST" <<'PY'
import os, shutil, subprocess, sys, yaml
k8s, work, agnhost = sys.argv[1:]
COMPONENT, COMPONENT_POLICY = "../components/ingress-from-controller", "biatec-chat-from-ingress-controller"
def render(path):
    out = subprocess.run(["kubectl", "kustomize", path], check=True, capture_output=True, encoding="utf-8").stdout
    return [d for d in yaml.safe_load_all(out) if d]
def dump(docs, name):
    with open(f"{work}/{name}.yaml", "w", encoding="utf-8", newline="\n") as f:
        yaml.safe_dump_all(docs, f)
shutil.copytree(k8s, f"{work}/k8s")
for overlay, ns in ("stage", "biatec-chat-stage"), ("main", "biatec-chat-main"):
    docs = render(f"{k8s}/{overlay}")
    policies = [d for d in docs if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] != COMPONENT_POLICY]
    assert len(policies) >= 6, f"{overlay} renders only {len(policies)} policies"
    rest = [d for d in docs if d["kind"] not in ("NetworkPolicy", "Ingress", "PersistentVolume")]
    for d in rest:
        for c in d.get("spec", {}).get("template", {}).get("spec", {}).get("containers", []):
            if c["image"].startswith("scholtz2/"):  # same port, probes, user and read-only file system
                port = c["ports"][0]["containerPort"]
                c.update(image=agnhost, imagePullPolicy="IfNotPresent", args=["netexec", f"--http-port={port}"])
    secret = lambda name, *keys: {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": name, "namespace": ns}, "stringData": {key: "test" for key in keys}}
    dump([{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns}},
          secret("biatec-chat-generated", "postgres-password", "redis-password", "builders-internal-secret", "vault-master-key", "evidence-master-key"),
          secret("biatec-chat-secrets", "oidc-client-secret"), secret("biatec-chat-aws", "config")] + rest, overlay)
    dump(policies, f"{overlay}-policies")
    path = f"{work}/k8s/{overlay}/kustomization.yaml"
    with open(path, encoding="utf-8") as f:
        kustomization = yaml.safe_load(f)
    components = kustomization.setdefault("components", [])
    if COMPONENT not in components:
        components.append(COMPONENT)
        with open(path, "w", encoding="utf-8") as f:
            yaml.safe_dump(kustomization, f)
    component = [d for d in render(f"{work}/k8s/{overlay}") if d["kind"] == "NetworkPolicy" and d["metadata"]["name"] == COMPONENT_POLICY]
    assert len(component) == 1, f"{overlay} with the component renders {len(component)} policies named {COMPONENT_POLICY}"
    dump(component, f"{overlay}-component")
PY
# A controller where ingress-nginx's manifests put it, serving HTTPS at a public address of the cluster itself (as Biatec OIDC and MCP
# would if they are on the same cluster), one with hostNetwork, and a pod of somebody else.
cat > "$WORK/others.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata: {name: ingress-nginx}
---
apiVersion: v1
kind: Namespace
metadata: {name: elsewhere}
---
apiVersion: v1
kind: Pod
metadata: {name: controller, namespace: ingress-nginx, labels: {app.kubernetes.io/name: ingress-nginx, app.kubernetes.io/component: controller}}
spec: {containers: [{name: c, image: "$AGNHOST", args: [porter], env: [{name: SERVE_PORT_443, value: "ok"}]}]}
---
apiVersion: v1
kind: Service
metadata: {name: controller, namespace: ingress-nginx}
spec:
  selector: {app.kubernetes.io/name: ingress-nginx}
  externalIPs: [$CLUSTER_PUBLIC_IP]
  ports: [{port: 443}]
---
apiVersion: v1
kind: Pod
metadata: {name: node, namespace: elsewhere}
spec:
  hostNetwork: true
  nodeName: $CLUSTER-control-plane
  containers: [{name: c, image: "$AGNHOST", args: [porter], env: [{name: SERVE_PORT_443, value: "ok"}]}]
---
apiVersion: v1
kind: Pod
metadata: {name: pod, namespace: elsewhere}
spec: {containers: [{name: c, image: "$AGNHOST", args: [porter], env: [{name: SERVE_PORT_443, value: "ok"}]}]}
EOF
k apply -f "$(native "$WORK/others.yaml")" -f "$(native "$WORK/stage.yaml")" -f "$(native "$WORK/main.yaml")" >/dev/null
ready() {
  local ns w
  for ns in biatec-chat-stage biatec-chat-main; do
    for w in $(k -n "$ns" get deployments,statefulsets -o name); do
      k -n "$ns" rollout status "$w" --timeout="${1:-300s}" >/dev/null || { k -n "$ns" get pods >&2; k -n "$ns" get events --sort-by=.lastTimestamp | tail -5 >&2; return 1; }
    done
  done
}
k -n ingress-nginx wait pod --all --for=condition=Ready --timeout=300s >/dev/null
k -n elsewhere wait pod --all --for=condition=Ready --timeout=300s >/dev/null
ready
POD_IP="$(k -n elsewhere get pod pod -o 'jsonpath={.status.podIP}')"

fail=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fail=1; }
# can <namespace> <pod or type/name> <host> <port>: whether a TCP connection opens. The databases have bash, the stand-ins agnhost.
can() {
  case "$2" in
    statefulset/*) k -n "$1" exec "$2" -- timeout 3 bash -c "exec 3<>/dev/tcp/$3/$4" >/dev/null 2>&1 ;;
    *) k -n "$1" exec "$2" -- /agnhost connect "$3:$4" --timeout=3s >/dev/null 2>&1 ;;
  esac
}
# One row per connection: from (namespace|workload), to (host|port), what the policies should make of it, why it is there.
rows() {
  local ns
  for ns in biatec-chat-stage biatec-chat-main; do
    local backend="$ns|deployment/biatec-chat-backend" builders="$ns|deployment/biatec-chat-builders"
    cat <<EOF
$backend|biatec-chat-postgres|5432|yes|Postgres, by name
$backend|biatec-chat-redis|6379|yes|Redis, by name
$backend|biatec-chat-builders|3100|yes|the sidecar, by name
$backend|$PUBLIC_IP|443|yes|a public host on 443 (OIDC, MCP, algod, indexer, AWS, market data)
$backend|$CLUSTER_PUBLIC_IP|443|yes|a public address that ends at this cluster's own ingress controller
$backend|$NODE_IP|443|yes|an ingress controller on a node's own address
$backend|$PRIVATE_IP|443|yes|a private address on 443 (documented as open)
$backend|$PUBLIC_IP|8080|no|a public host on another port
$backend|$NODE_IP|6443|no|the Kubernetes API
$builders|$PUBLIC_IP|443|yes|algod: a public host on 443
$builders|$PUBLIC_IP|8080|no|a public host on another port
$builders|$PRIVATE_IP|443|no|a private address outside the cluster
$builders|$NODE_IP|443|no|a node
$builders|$NODE_IP|6443|no|the Kubernetes API
$builders|$POD_IP|443|no|a pod of another namespace
$builders|$CLUSTER_PUBLIC_IP|443|no|the cluster's own ingress controller
$builders|biatec-chat-backend|80|no|the backend
$builders|biatec-chat-postgres|5432|no|Postgres
$builders|biatec-chat-redis|6379|no|Redis
$ns|statefulset/biatec-chat-postgres|$PUBLIC_IP|443|no|a public host
$ns|statefulset/biatec-chat-postgres|biatec-chat-backend|80|no|the backend
$ns|statefulset/biatec-chat-redis|$PUBLIC_IP|443|no|a public host
$ns|statefulset/biatec-chat-redis|biatec-chat-postgres|5432|no|Postgres
elsewhere|pod|biatec-chat-postgres.$ns|5432|no|Postgres of $ns
elsewhere|pod|biatec-chat-redis.$ns|6379|no|Redis of $ns
elsewhere|pod|biatec-chat-builders.$ns|3100|no|the sidecar of $ns
ingress-nginx|controller|biatec-chat-backend.$ns|80|yes|the backend of $ns, as the ingress controller
elsewhere|pod|biatec-chat-backend.$ns|80|$1|the backend of $ns
EOF
  done
  cat <<EOF
biatec-chat-stage|deployment/biatec-chat-demo|$PUBLIC_IP|443|no|a public host
biatec-chat-stage|deployment/biatec-chat-demo|biatec-chat-backend|80|no|the backend
ingress-nginx|controller|biatec-chat-demo.biatec-chat-stage|80|yes|the demo site, as the ingress controller
elsewhere|pod|biatec-chat-demo.biatec-chat-stage|80|$1|the demo site
EOF
}
# try_all <expected for a pod of another namespace that calls the backend> <all: every connection must work, policies: as the rows say>
try_all() {
  rows "$1" > "$WORK/rows"
  mkdir -p "$WORK/results"; rm -f "$WORK/results/"*
  local n=0 ns from host port want why
  while IFS='|' read -r ns from host port want why; do
    n=$((n + 1)); (if can "$ns" "$from" "$host" "$port"; then echo yes; else echo no; fi > "$WORK/results/$n") </dev/null &
    [ $((n % 8)) -ne 0 ] || wait
  done < "$WORK/rows"
  wait
  n=0
  while IFS='|' read -r ns from host port want why; do
    n=$((n + 1)); [ "$2" = policies ] || want=yes
    local got; got="$(cat "$WORK/results/$n")"
    local text="$ns ${from##*/} -> $why ($host:$port): $([ "$got" = yes ] && echo connects || echo refused)"
    if [ "$got" = "$want" ]; then [ "$2" = all ] || ok "$text"; else bad "$text"; fi
  done < "$WORK/rows"
  [ "$2" != all ] || [ "$fail" = 1 ] || ok "all $n connections of the list below work while there is no policy"
}

try_all yes all
[ "$fail" = 0 ] || { echo "The test cluster itself does not connect; the policies were not tried." >&2; exit 1; }

echo "== with the policies of the overlays"
k apply -f "$(native "$WORK/stage-policies.yaml")" -f "$(native "$WORK/main-policies.yaml")" >/dev/null
sleep 5 # the plugin programs them asynchronously
try_all yes policies

echo "== every pod starts and passes its probes under the policies"
for ns in biatec-chat-stage biatec-chat-main; do k -n "$ns" rollout restart deployment,statefulset >/dev/null; done
if ready 180s; then ok "all workloads were replaced and are ready"; else bad "a workload is not ready"; fi
for ns in biatec-chat-stage biatec-chat-main; do
  tokens="$(k -n "$ns" get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.containers[*].volumeMounts[*].mountPath}{"\n"}{end}' | grep serviceaccount || true)"
  if [ -z "$tokens" ]; then ok "no pod of $ns has a service account token"; else bad "$ns: $tokens"; fi
  if [ "$(k -n "$ns" exec statefulset/biatec-chat-postgres -- psql -qtA -U biatec -d biatec_chat -c 'SELECT 1')" = 1 ]; then
    ok "psql through kubectl exec works (the deploy's migrations)"; else bad "psql through kubectl exec in $ns"; fi
done

echo "== with the optional component: only the ingress controller reaches the backend and the demo"
k apply -f "$(native "$WORK/stage-component.yaml")" -f "$(native "$WORK/main-component.yaml")" >/dev/null
sleep 5
try_all no policies > "$WORK/component.out"
grep -E 'FAIL|elsewhere pod|ingress-nginx controller' "$WORK/component.out" || true
if grep -q FAIL "$WORK/component.out"; then fail=1; fi
for ns in biatec-chat-stage biatec-chat-main; do k -n "$ns" rollout restart deployment >/dev/null; done
if ready 180s; then ok "the probes of the kubelet still pass"; else bad "a probe fails with the component"; fi

echo "== undo"
k -n biatec-chat-stage delete networkpolicy -l biatec.io/network-policy=egress >/dev/null
sleep 5
if can biatec-chat-stage deployment/biatec-chat-builders "$PRIVATE_IP" 443; then ok "deleting the egress policies by label opens the connections again"; else bad "still refused after the delete"; fi
if can elsewhere pod biatec-chat-postgres.biatec-chat-stage 5432; then bad "the delete also opened Postgres"; else ok "and leaves the databases closed"; fi

[ "$fail" = 0 ] && echo "ALL CHECKS PASSED ($CNI)" || { echo "SOME CHECKS FAILED ($CNI)"; exit 1; }
