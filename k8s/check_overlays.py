#!/usr/bin/env python3
"""Checks the rendered overlays (every directory of k8s/ with a Kustomization, except base): network policies against the connections that
the configuration needs, service account tokens, and two settings that an overlay must not forget.

    python k8s/check_overlays.py              # needs `kubectl kustomize` and PyYAML; run by ci.yml
    python k8s/check_overlays.py --self-test  # proves that the checks notice a list of deliberately bad overlays

It fails when
  * a pod mounts a service account token, or no egress policy selects it (BCHAT-021, BCHAT-016),
  * an address in the configuration (ConfigMap or environment) needs a connection that a policy refuses, on either side,
  * a pod may connect to more than intended: the sidecar to a private address, a database or the demo to anything, another pod to a database,
  * Evidence__PublicBaseUrl is not the https address of a host that the overlay routes to the backend (BCHAT-015), or no trusted proxy
    network is set (BCHAT-005).
The optional component k8s/components/ingress-from-controller is added to a copy of each overlay and checked the same way.
It evaluates policies as the Kubernetes documentation describes them; what a network plugin makes of them is tried by networkpolicy-test/run.sh.
"""
import copy
import ipaddress
import os
import re
import shutil
import subprocess
import sys
import tempfile

try:
    import yaml
except ImportError:
    sys.exit("PyYAML is required: pip install pyyaml")

K8S = os.path.dirname(os.path.abspath(__file__))
COMPONENT = "../components/ingress-from-controller"
NAME = "app.kubernetes.io/name"
# Peers that no rendered object describes. CONTROLLER has to be the peer of components/ingress-from-controller. A pod's address is private, so an ipBlock can match it too.
ELSEWHERE = {"ns": {"kubernetes.io/metadata.name": "elsewhere"}, "pod": {NAME: "something"}, "ip": "10.244.9.9"}
CONTROLLER = {"ns": {"kubernetes.io/metadata.name": "ingress-nginx"},
              "pod": {NAME: "ingress-nginx", "app.kubernetes.io/component": "controller"}, "ip": "10.244.9.8"}
NODE = {"ip": "192.168.1.10"}
METADATA = {"ip": "169.254.169.254"}
INTERNET = {"ip": "203.0.113.10"}
# The backend's own public address, which it hands out and never connects to.
NOT_A_PEER = {"Evidence__PublicBaseUrl"}


def overlays(root):
    found = []
    for entry in sorted(os.listdir(root)):
        path = os.path.join(root, entry, "kustomization.yaml")
        if entry != "base" and os.path.isfile(path):
            found.append(entry)
    return found


def render(root, overlay):
    out = subprocess.run(["kubectl", "kustomize", os.path.join(root, overlay)], capture_output=True, encoding="utf-8")
    if out.returncode:
        sys.exit(f"kubectl kustomize {overlay} failed: {out.stderr}")
    return [d for d in yaml.safe_load_all(out.stdout) if d]


def render_all():
    """{overlay: documents}, and the same with the optional component added."""
    names = overlays(K8S)
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "k8s")
        shutil.copytree(K8S, root)
        plain = {n: render(root, n) for n in names}
        for n in names:
            path = os.path.join(root, n, "kustomization.yaml")
            with open(path, encoding="utf-8") as f:
                k = yaml.safe_load(f)
            if COMPONENT not in k.setdefault("components", []):
                k["components"].append(COMPONENT)
            with open(path, "w", encoding="utf-8") as f:
                yaml.safe_dump(k, f)
        return plain, {n: render(root, n) for n in names}


# --- NetworkPolicy, as documented by Kubernetes ---

def matches(selector, labels):
    if any(labels.get(k) != v for k, v in (selector.get("matchLabels") or {}).items()):
        return False
    for e in selector.get("matchExpressions") or []:
        value, op = labels.get(e["key"]), e["operator"]
        if not {"In": value in e.get("values", []), "NotIn": value not in e.get("values", []),
                "Exists": value is not None, "DoesNotExist": value is None}[op]:
            return False
    return True


def peer_matches(rule, peer, own_ns):
    if "ipBlock" in rule:
        address = ipaddress.ip_address(peer["ip"])
        def inside(cidr):
            net = ipaddress.ip_network(cidr)
            return net.version == address.version and address in net
        return inside(rule["ipBlock"]["cidr"]) and not any(inside(c) for c in rule["ipBlock"].get("except") or [])
    if "pod" not in peer:
        return False
    ns = peer.get("ns", own_ns)
    in_ns = matches(rule["namespaceSelector"], ns) if "namespaceSelector" in rule else ns == own_ns
    return in_ns and matches(rule.get("podSelector") or {}, peer["pod"])


def allowed(docs, labels, direction, peer, port, protocol="TCP"):
    """Whether the policies let the pod with these labels connect to `peer` (Egress) or be reached by it (Ingress) on this port."""
    key, side = ("egress", "to") if direction == "Egress" else ("ingress", "from")
    own_ns = {"kubernetes.io/metadata.name": "own"}
    selected = [d["spec"] for d in docs if d["kind"] == "NetworkPolicy" and direction in d["spec"]["policyTypes"] and matches(d["spec"]["podSelector"], labels)]
    if not selected:
        return True
    for spec in selected:
        for rule in spec.get(key) or []:
            if rule.get(side) and not any(peer_matches(p, peer, own_ns) for p in rule[side]):
                continue
            ports = rule.get("ports")
            if not ports or any(p.get("protocol", "TCP") == protocol and p.get("port") in (None, port) for p in ports):
                return True
    return False


# --- what the overlay needs ---

def workloads(docs):
    return {d["metadata"]["name"]: d["spec"]["template"] for d in docs if "template" in d.get("spec", {})}


def settings(docs, template):
    """The configuration of the pod as {name: value}; values from secrets are not known here and hold no address."""
    config = {d["metadata"]["name"]: d.get("data") or {} for d in docs if d["kind"] == "ConfigMap"}
    found = {}
    for c in template["spec"]["containers"]:
        for source in c.get("envFrom") or []:
            found.update(config.get(source.get("configMapRef", {}).get("name"), {}))
        found.update({e["name"]: e["value"] for e in c.get("env") or [] if "value" in e})
    return found


def destinations(values):
    """(setting, host, port) of every address in the configuration."""
    for name, value in values.items():
        if name in NOT_A_PEER:
            continue
        if m := re.match(r"(https?)://([^/:]+)(?::(\d+))?(?:/|$)", value):
            yield name, m[2], int(m[3] or (443 if m[1] == "https" else 80))
        elif m := re.match(r"Host=([^;]+);Port=(\d+);", value):
            yield name, m[1], int(m[2])
        elif m := re.match(r"([a-z0-9.-]+):(\d+),", value):
            yield name, m[1], int(m[2])
        elif "://" in value:
            raise ValueError(f"{name}: cannot read the address in '{value}'")


def target(docs, service_name, port):
    """The pod labels and the container port behind a Service port (number or name), or None."""
    service = next((d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == service_name), None)
    entry = service and next((p for p in service["spec"]["ports"] if port in (p["port"], p.get("name"))), None)
    if not entry:
        return None
    for template in workloads(docs).values():
        if matches({"matchLabels": service["spec"]["selector"]}, template["metadata"]["labels"]):
            want = entry.get("targetPort", entry["port"])
            for c in template["spec"]["containers"]:
                for p in c.get("ports") or []:
                    if want in (p["containerPort"], p.get("name")):
                        return template["metadata"]["labels"], p["containerPort"]
    return None


def routes(docs):
    """(ingress, host, path, service name, service port) of every rule."""
    for d in docs:
        if d["kind"] == "Ingress":
            for rule in d["spec"].get("rules") or []:
                for path in rule["http"]["paths"]:
                    s = path["backend"]["service"]
                    yield d["metadata"]["name"], rule.get("host"), path.get("path"), s["name"], s["port"].get("number", s["port"].get("name"))


def check(docs, label, controller_only):
    errors = []
    err = lambda text: errors.append(f"{label}: {text}")
    pods = workloads(docs)
    labels = {n: t["metadata"]["labels"] for n, t in pods.items()}
    refused = lambda who, direction, peer, port, protocol="TCP": not allowed(docs, labels[who], direction, peer, port, protocol)

    for d in docs:
        if d["kind"] == "NetworkPolicy":
            rules = (d["spec"].get("egress") or []) + (d["spec"].get("ingress") or [])
            for p in (p for r in rules for p in r.get("ports") or []):
                if not isinstance(p.get("port"), int) or "endPort" in p:
                    err(f"NetworkPolicy {d['metadata']['name']}: use single port numbers, this check reads nothing else ({p})")

    for name, template in pods.items():
        if template["spec"].get("automountServiceAccountToken") is not False:
            err(f"{name} mounts a service account token (automountServiceAccountToken is not false); nothing here calls the Kubernetes API")
        if not any(d["kind"] == "NetworkPolicy" and "Egress" in d["spec"]["policyTypes"] and matches(d["spec"]["podSelector"], labels[name]) for d in docs):
            err(f"no egress policy selects {name}: add what it needs to base/egress-networkpolicies.yaml")
        # Every address in its configuration must be reachable, on both sides of the connection.
        needs_dns = False
        reached = set()
        try:
            wanted = list(destinations(settings(docs, template)))
        except ValueError as e:
            err(f"{name}: {e}")
            continue
        for setting, host, port in wanted:
            needs_dns = True
            if "." in host:
                if refused(name, "Egress", INTERNET, port):
                    err(f"{name} needs {host}:{port} ({setting}), which its egress policy refuses")
                continue
            behind = target(docs, host, port)
            if behind is None:
                err(f"{name} needs {host}:{port} ({setting}), but no Service with a pod behind it has that name and port")
                continue
            pod_labels, pod_port = behind
            reached.add(pod_labels[NAME])
            if refused(name, "Egress", {"pod": pod_labels, "ip": "10.244.0.5"}, pod_port):
                err(f"{name} needs {host}:{port} ({setting}), which its egress policy refuses")
            if not allowed(docs, pod_labels, "Ingress", {"pod": labels[name], "ip": "10.244.0.6"}, pod_port):
                err(f"{name} needs {host}:{port} ({setting}), which the ingress policy of {pod_labels[NAME]} refuses")
        for protocol in ("UDP", "TCP") if needs_dns else ():
            for where, peer in (("a pod", ELSEWHERE), ("a node-local cache", {"ip": "169.254.20.10"})):
                if refused(name, "Egress", peer, 53, protocol):
                    err(f"{name} connects to names, but its egress policy refuses DNS over {protocol} to {where}")
        # Proves that the reader above understood the configuration at all.
        if name == "biatec-chat-backend" and reached != {"biatec-chat-postgres", "biatec-chat-redis", "biatec-chat-builders"}:
            err(f"the configuration of {name} names {sorted(reached)}, expected Postgres, Redis and the sidecar")

    # Biatec OIDC and MCP can be served by this same cluster: then the connection ends at a pod or a node, not at a public address.
    for where, peer in (("a pod", ELSEWHERE), ("a node", NODE)):
        if refused("biatec-chat-backend", "Egress", peer, 443):
            err(f"biatec-chat-backend cannot reach HTTPS at {where} of this cluster, where Biatec OIDC and MCP may be served")

    # Not more than that.
    for where, peer, port in (("a pod", ELSEWHERE, 443), ("a node", NODE, 443), ("cloud metadata", METADATA, 80), ("a public host", INTERNET, 80),
                              ("the backend", {"pod": labels["biatec-chat-backend"], "ip": "10.244.0.7"}, 8080)):
        if not refused("biatec-chat-builders", "Egress", peer, port):
            err(f"biatec-chat-builders may connect to {where} on port {port}; it needs public HTTPS only")
    for where, peer, port in (("cloud metadata", METADATA, 80), ("a public host", INTERNET, 25), ("the Kubernetes API", NODE, 6443)):
        if not refused("biatec-chat-backend", "Egress", peer, port):
            err(f"biatec-chat-backend may connect to {where} on port {port}")
    for name in ("biatec-chat-postgres", "biatec-chat-redis", "biatec-chat-demo"):
        if name in pods and not all(refused(name, "Egress", peer, port) for peer in (ELSEWHERE, NODE, INTERNET) for port in (53, 443)):
            err(f"{name} may open connections; it needs none")
    for name, port in (("biatec-chat-postgres", 5432), ("biatec-chat-redis", 6379), ("biatec-chat-builders", 3100)):
        for other in [ELSEWHERE, INTERNET] + [{"pod": l, "ip": "10.244.0.8"} for n, l in labels.items() if n != "biatec-chat-backend"]:
            if not refused(name, "Ingress", other, port):
                err(f"{name} accepts connections from {other.get('pod', other)}; only the backend may connect")

    # The way in: what the Ingresses route to must accept the controller, and with the component nobody else.
    hosts = set()
    for ingress, host, path, service, port in routes(docs):
        behind = target(docs, service, port)
        if behind is None:
            err(f"Ingress {ingress} routes to {service}:{port}, which has no pod behind it")
            continue
        if service == "biatec-chat-backend" and path == "/":
            hosts.add(host)
        if not allowed(docs, behind[0], "Ingress", CONTROLLER, behind[1]):
            err(f"{service} refuses the ingress controller, so {host} would not answer")
        if controller_only:
            for other in (ELSEWHERE, {"pod": labels["biatec-chat-builders"], "ip": "10.244.0.8"}, INTERNET):
                if allowed(docs, behind[0], "Ingress", other, behind[1]):
                    err(f"{service} accepts connections from {other.get('pod', other)}, not only from the ingress controller")

    config = settings(docs, pods["biatec-chat-backend"])
    base = config.get("Evidence__PublicBaseUrl", "")
    if not (base.startswith("https://") and base[len("https://"):] in hosts):
        err(f"Evidence__PublicBaseUrl is '{base}', not https:// and one of the hosts routed to the backend {sorted(map(str, hosts))}: "
            "evidence bundles would send verifiers to an address built from the request, which is http behind the ingress (BCHAT-015)")
    networks = [v for k, v in config.items() if k.startswith("ForwardedHeaders__KnownNetworks__")]
    try:
        bad = [n for n in networks if ipaddress.ip_network(n).prefixlen < 8]
    except ValueError as e:
        bad = [str(e)]
    if not networks or bad:
        err(f"ForwardedHeaders__KnownNetworks must name the networks of the ingress controller (BCHAT-005), got {bad or networks}")
    return errors


def self_test(plain, closed):
    def find(docs, kind, name):
        return next(d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name)
    config = lambda docs: find(docs, "ConfigMap", "biatec-chat-backend")["data"]
    policy = lambda docs, name: find(docs, "NetworkPolicy", name)["spec"]
    def drop(name):
        return lambda docs: docs.remove(find(docs, "NetworkPolicy", name))
    def pod(name, kind="Deployment"):
        return lambda docs: find(docs, kind, name)["spec"]["template"]
    def public_only(docs):
        policy(docs, "biatec-chat-backend-egress")["egress"][-1]["to"] = copy.deepcopy(policy(docs, "biatec-chat-builders-egress")["egress"][-1]["to"])
    def new_workload(docs):
        w = copy.deepcopy(find(docs, "Deployment", "biatec-chat-builders"))
        w["metadata"]["name"] = "new"
        w["spec"]["template"]["metadata"]["labels"][NAME] = "new"
        docs.append(w)
    cases = [
        ("a mounted token", "service account token", lambda d: pod("biatec-chat-redis", "StatefulSet")(d)["spec"].pop("automountServiceAccountToken")),
        ("a workload without egress policy", "no egress policy selects new", new_workload),
        ("the backend's egress policy removed", "no egress policy selects biatec-chat-backend", drop("biatec-chat-backend-egress")),
        ("algod on another port", "needs algod.example:4001", lambda d: config(d).update(Algod__Networks__testnet__Url="http://algod.example:4001")),
        ("a telemetry collector on its own port", "needs otel.example:4317", lambda d: config(d).update(Telemetry__OtlpEndpoint="http://otel.example:4317")),
        ("an unreadable address", "cannot read the address", lambda d: config(d).update(X="grpc://a:1")),
        ("the sidecar's algod over plain http", "needs algod.example:80",
         lambda d: pod("biatec-chat-builders")(d)["spec"]["containers"][0]["env"].append({"name": "ALGOD_URL_X", "value": "http://algod.example"})),
        ("Redis not allowed", "needs biatec-chat-redis:6379", lambda d: policy(d, "biatec-chat-backend-egress")["egress"].pop(1)),
        ("the sidecar's port changed in the policy only", "ingress policy of biatec-chat-builders refuses",
         lambda d: policy(d, "biatec-chat-builders-from-backend")["ingress"][0]["ports"][0].update(port=3101)),
        ("no DNS over TCP", "refuses DNS over TCP", lambda d: policy(d, "biatec-chat-builders-egress")["egress"][0]["ports"].pop(1)),
        ("the backend limited to public addresses", "HTTPS at a pod of this cluster", public_only),
        ("the sidecar open to private addresses", "biatec-chat-builders may connect to a node", lambda d: policy(d, "biatec-chat-builders-egress")["egress"][-1].pop("to")),
        ("the backend open to every port", "cloud metadata on port 80", lambda d: policy(d, "biatec-chat-backend-egress")["egress"].append({})),
        ("a database that may connect", "biatec-chat-postgres may open connections", lambda d: policy(d, "biatec-chat-no-egress")["egress"].append({"ports": [{"port": 443}]})),
        ("Postgres open to all", "biatec-chat-postgres accepts connections", drop("biatec-chat-postgres")),
        ("no public evidence address", "Evidence__PublicBaseUrl is ''", lambda d: config(d).pop("Evidence__PublicBaseUrl")),
        ("a plain http evidence address", "Evidence__PublicBaseUrl is 'http:", lambda d: config(d).update(Evidence__PublicBaseUrl="http://chat.biatec.io")),
        ("another host as evidence address", "Evidence__PublicBaseUrl is 'https://other", lambda d: config(d).update(Evidence__PublicBaseUrl="https://other.example")),
        ("no trusted proxies", "KnownNetworks must name", lambda d: [config(d).pop(k) for k in list(config(d)) if k.startswith("ForwardedHeaders")]),
        ("every address a trusted proxy", "KnownNetworks must name", lambda d: config(d).update(ForwardedHeaders__KnownNetworks__0="0.0.0.0/0")),
    ]
    closed_cases = [
        ("a controller that is not admitted", "refuses the ingress controller",
         lambda d: policy(d, "biatec-chat-from-ingress-controller")["ingress"][0]["from"][0]["namespaceSelector"]["matchLabels"].update({"kubernetes.io/metadata.name": "other"})),
        ("the component without effect", "not only from the ingress controller", drop("biatec-chat-from-ingress-controller")),
    ]
    missed = []
    for docs, only, group in ((plain["main"], False, cases), (closed["main"], True, closed_cases)):
        for what, expected, change in group:
            bad = copy.deepcopy(docs)
            change(bad)
            errors = check(bad, "x", only)
            if not any(expected in e for e in errors):
                missed.append(f"{what}: {errors}")
    for m in missed:
        print("SELF-TEST FAILED, not noticed:", m)
    if not missed:
        print(f"self-test passed: {len(cases) + len(closed_cases)} bad overlays are all rejected")
    return 1 if missed else 0


def main():
    plain, closed = render_all()
    if not {"stage", "main"} <= set(plain):
        sys.exit(f"expected the overlays stage and main, found {sorted(plain)}")
    if "--self-test" in sys.argv:
        return self_test(plain, closed)
    errors = [e for n, d in plain.items() for e in check(d, f"k8s/{n}", False)]
    errors += [e for n, d in closed.items() for e in check(d, f"k8s/{n} with {COMPONENT[3:]}", True)]
    for e in errors:
        print("ERROR:", e)
    if not errors:
        print(f"overlays {', '.join(plain)}: the policies allow what the configuration needs and nothing wider; no service account token is mounted")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
