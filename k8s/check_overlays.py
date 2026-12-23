#!/usr/bin/env python3
"""Checks the rendered overlays (every directory of k8s/ with a Kustomization, except base): network policies against the connections that
the configuration needs, service account tokens, and two settings that an overlay must not forget.

    python k8s/check_overlays.py              # needs `kubectl kustomize` and PyYAML; run by ci.yml
    python k8s/check_overlays.py --self-test  # proves that the checks notice a list of deliberately bad overlays

It fails when
  * a pod has a service account token, or no egress policy selects it (BCHAT-021, BCHAT-016),
  * what the policies let a pod connect to, or who may connect to the databases and the sidecar, is not exactly the list EGRESS or INGRESS
    below: a changed rule needs a changed list, whether it allows more or less,
  * an address in the configuration needs a connection that a policy refuses, on either side,
  * Evidence__PublicBaseUrl is not the https address of a host that the overlay routes to the backend (BCHAT-015), or no trusted proxy
    network is set (BCHAT-005).
It does not see addresses in commands, arguments, files, secrets or the code's defaults, nor where a public name points. A Service of
another namespace (name.namespace.svc) is assumed to have the same port as its pods. Who may reach the
backend and the demo is tried with a few peers, not compared with a list.
The optional component k8s/components/ingress-from-controller is added to a copy of each overlay and checked the same way.
It evaluates policies as the Kubernetes documentation describes them; what a network plugin makes of them is tried by networkpolicy-test/run.sh.
"""
import copy
import ipaddress
import json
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
INTERNET = {"ip": "203.0.113.10"}
ANY = "any"
BACKEND, SIDECAR, DATABASES = "biatec-chat-backend", "biatec-chat-builders", {"biatec-chat-postgres": 5432, "biatec-chat-redis": 6379}
PUBLIC = ({"ipBlock": {"cidr": "0.0.0.0/0", "except": ["10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]}},
          {"ipBlock": {"cidr": "::/0", "except": ["fc00::/7", "fe80::/10"]}})
own_pod = lambda name: {"podSelector": {"matchLabels": {NAME: name}}}
DNS = [(ANY, "UDP", 53), (ANY, "TCP", 53)]
# workload: every (peer, protocol, port) that it may connect to. Nothing else may be allowed, and all of it must be.
EGRESS = {
    BACKEND: DNS + [(ANY, "TCP", 443), (own_pod(SIDECAR), "TCP", 3100)] + [(own_pod(n), "TCP", p) for n, p in DATABASES.items()],
    SIDECAR: DNS + [(block, "TCP", 443) for block in PUBLIC],
    "biatec-chat-postgres": [], "biatec-chat-redis": [], "biatec-chat-demo": [],
}
# workload: every (peer, protocol, port) that may connect to it.
INGRESS = {n: [(own_pod(BACKEND), "TCP", p)] for n, p in {SIDECAR: 3100, **DATABASES}.items()}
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
    return in_ns and (peer["pod"] is ANY or matches(rule.get("podSelector") or {}, peer["pod"]))


def selecting(docs, labels, direction):
    return [d["spec"] for d in docs if d["kind"] == "NetworkPolicy" and direction in d["spec"]["policyTypes"] and matches(d["spec"]["podSelector"], labels)]


def rules_of(docs, labels, direction):
    """Everything the policies of this pod allow, as a set of (peer, protocol, port) in one spelling."""
    key, side = ("egress", "to") if direction == "Egress" else ("ingress", "from")
    return {spelled(peer, port.get("protocol", "TCP") if port else ANY, port.get("port", ANY) if port else ANY)
            for spec in selecting(docs, labels, direction) for rule in spec.get(key) or []
            for peer in rule.get(side) or [ANY] for port in rule.get("ports") or [None]}


def spelled(peer, protocol, port):
    if peer is not ANY and "ipBlock" in peer:
        peer = {"ipBlock": {**peer["ipBlock"], "except": sorted(peer["ipBlock"].get("except") or [])}}
    return json.dumps(peer, sort_keys=True), protocol, port


def allowed(docs, labels, direction, peer, port, protocol="TCP"):
    """Whether the policies let the pod with these labels connect to `peer` (Egress) or be reached by it (Ingress) on this port."""
    key, side = ("egress", "to") if direction == "Egress" else ("ingress", "from")
    own_ns = {"kubernetes.io/metadata.name": "own"}
    selected = selecting(docs, labels, direction)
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
    """{name: pod template} of everything that runs pods: Deployment, StatefulSet, DaemonSet, Job, CronJob and a bare Pod."""
    found = {}
    for d in docs:
        spec = d.get("spec") or {}
        template = d if d["kind"] == "Pod" else spec.get("template") or ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template")
        if template:
            name = d["metadata"]["name"]
            found[name if name not in found else f"{d['kind']}/{name}"] = template
    return found


def labels_of(template):
    return (template.get("metadata") or {}).get("labels") or {}


def containers(template):
    return (template["spec"].get("initContainers") or []) + template["spec"]["containers"]


def settings(docs, container):
    """The environment of the container as {name: value}; values from secrets are not known here."""
    config = {d["metadata"]["name"]: d.get("data") or {} for d in docs if d["kind"] == "ConfigMap"}
    found = {}
    for source in container.get("envFrom") or []:
        found.update(config.get(source.get("configMapRef", {}).get("name"), {}))
    for e in container.get("env") or []:
        ref = (e.get("valueFrom") or {}).get("configMapKeyRef")
        value = config.get(ref["name"], {}).get(ref["key"]) if ref else e.get("value")
        found.pop(e["name"], None)  # env wins over envFrom
        if value is not None:
            found[e["name"]] = value
    return found


def destinations(values):
    """(setting, host, port) of every address in the environment."""
    for name, value in values.items():
        if name in NOT_A_PEER:
            continue
        pairs = dict(re.findall(r"(?:^|;)\s*(host|server|port)\s*=\s*([^;]+)", value.lower()))
        if m := re.match(r"(https?)://([A-Za-z0-9.-]+)(?::(\d+))?(?:/|$)", value):
            yield name, m[2].lower(), int(m[3] or (443 if m[1] == "https" else 80))
        elif "://" in value:
            raise ValueError(f"{name}: cannot read the address in '{value}'")
        elif host := pairs.get("host") or pairs.get("server"):
            yield name, host, int(pairs.get("port", 5432))
        else:  # host:port, or the first parts of a Redis connection string; port 0 is the version of a model id
            for part in value.split(","):
                m = re.fullmatch(r"\s*([A-Za-z0-9.-]*[A-Za-z][A-Za-z0-9.-]*|\d+(?:\.\d+){3}):(\d{1,5})\s*", part)
                if m and int(m[2]):
                    yield name, m[1].lower(), int(m[2])


def outside(host):
    """The peer behind an address that is not a Service of the overlay: an IP address, a Service of another namespace, or a public host."""
    try:
        return {"ip": str(ipaddress.ip_address(host))}
    except ValueError:
        pass
    if m := re.fullmatch(r"[a-z0-9-]+\.([a-z0-9-]+)\.svc(?:\.cluster\.local)?", host):
        return {"ns": {"kubernetes.io/metadata.name": m[1]}, "pod": ANY, "ip": ELSEWHERE["ip"]}
    return INTERNET


def target(docs, service_name, port):
    """The pod labels and the container port behind a Service port (number or name), or None."""
    service = next((d for d in docs if d["kind"] == "Service" and d["metadata"]["name"] == service_name), None)
    entry = service and next((p for p in service["spec"]["ports"] if port in (p["port"], p.get("name"))), None)
    if not entry:
        return None
    for template in workloads(docs).values():
        if matches({"matchLabels": service["spec"]["selector"]}, labels_of(template)):
            want = entry.get("targetPort", entry["port"])
            for c in template["spec"]["containers"]:
                for p in c.get("ports") or []:
                    if want in (p["containerPort"], p.get("name")):
                        return labels_of(template), p["containerPort"]
    return None


def routes(docs):
    """(ingress, host, path, service name, service port) of every rule."""
    for d in docs:
        if d["kind"] == "Ingress":
            for rule in d["spec"].get("rules") or []:
                for path in rule["http"]["paths"]:
                    s = path["backend"]["service"]
                    yield d["metadata"]["name"], rule.get("host"), path.get("path"), s["name"], s["port"].get("number", s["port"].get("name"))


def check(docs, label, controller_only, egress=EGRESS):
    errors = []
    err = lambda text: errors.append(f"{label}: {text}")
    pods = workloads(docs)
    labels = {n: labels_of(t) for n, t in pods.items()}
    namespace = next(d["metadata"].get("namespace") for d in docs if d["kind"] == "Deployment")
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
        if template["spec"].get("hostNetwork"):
            err(f"{name} uses hostNetwork, where network policies do not apply")
        if any("serviceAccountToken" in s for v in template["spec"].get("volumes") or [] for s in (v.get("projected") or {}).get("sources") or []):
            err(f"{name} mounts a service account token through a projected volume")
        if not selecting(docs, labels[name], "Egress"):
            err(f"no egress policy selects {name}: add what it needs to base/egress-networkpolicies.yaml")
        for direction, lists, verb in (("Egress", egress, "connect to"), ("Ingress", INGRESS, "be reached by")):
            if name not in lists:
                if direction == "Egress":
                    err(f"{name} has no entry in EGRESS of check_overlays.py")
                continue
            allows, wanted = rules_of(docs, labels[name], direction), {spelled(*w) for w in lists[name]}
            if direction == "Ingress" and not selecting(docs, labels[name], direction):
                allows = {spelled(ANY, ANY, ANY)}
            for peer, protocol, port in sorted(allows - wanted, key=str):
                err(f"{name} may {verb} {peer} on {protocol} {port}, which is not in {direction.upper()} of check_overlays.py")
            for peer, protocol, port in sorted(wanted - allows, key=str):
                err(f"{name} may not {verb} {peer} on {protocol} {port}, which is in {direction.upper()} of check_overlays.py")
        # Every address in its configuration must be reachable, on both sides of the connection.
        needs_dns = False
        reached = set()
        try:
            wanted = [w for c in containers(template) for w in destinations(settings(docs, c))]
        except ValueError as e:
            err(f"{name}: {e}")
            continue
        for setting, host, port in wanted:
            peer = outside(host)
            needs_dns = needs_dns or "pod" in peer or peer is INTERNET
            if m := re.fullmatch(rf"([a-z0-9-]+)\.{namespace}(?:\.svc(?:\.cluster\.local)?)?", host):
                host = m[1]
            if "." in host:
                if refused(name, "Egress", peer, port):
                    err(f"{name} needs {host}:{port} ({setting}), which its egress policy refuses")
                continue
            behind = target(docs, host, port)
            if behind is None:
                err(f"{name} needs {host}:{port} ({setting}), but no Service with a pod behind it has that name and port")
                continue
            pod_labels, pod_port = behind
            reached.add(pod_labels.get(NAME))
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

    config = settings(docs, pods["biatec-chat-backend"]["spec"]["containers"][0])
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
    def cron_job(docs):
        docs.append({"kind": "CronJob", "metadata": {"name": "job"}, "spec": {"jobTemplate": {"spec": {"template": {
            "metadata": {"labels": {NAME: "job"}}, "spec": {"containers": [{"name": "c"}]}}}}}})
    def allow(name, *rules):
        return lambda docs: policy(docs, name)["egress"].extend(copy.deepcopy(rules))
    env = lambda name, value: lambda docs: pod(SIDECAR)(docs)["spec"]["containers"][0]["env"].append({"name": name, "value": value})
    ports = lambda port, protocol="TCP": {"ports": [{"protocol": protocol, "port": port}]}
    cases = [
        ("a mounted token", "service account token", lambda d: pod("biatec-chat-redis", "StatefulSet")(d)["spec"].pop("automountServiceAccountToken")),
        ("a pod on the host network", "uses hostNetwork", lambda d: pod(SIDECAR)(d)["spec"].update(hostNetwork=True)),
        ("a projected token", "through a projected volume",
         lambda d: pod("biatec-chat-backend")(d)["spec"]["volumes"].append({"name": "t", "projected": {"sources": [{"serviceAccountToken": {"path": "t"}}]}})),
        ("a workload without egress policy", "no egress policy selects new", new_workload),
        ("a workload that is not in the list", "new has no entry in EGRESS", new_workload),
        ("a CronJob with a token", "job mounts a service account token", cron_job),
        ("a CronJob without egress policy", "no egress policy selects job", cron_job),
        ("a bare Pod with a token", "single mounts a service account token",
         lambda d: d.append({"kind": "Pod", "metadata": {"name": "single"}, "spec": {"containers": [{"name": "c"}]}})),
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
        ("the sidecar open to private addresses", 'biatec-chat-builders may connect to "any" on TCP 443', lambda d: policy(d, "biatec-chat-builders-egress")["egress"][-1].pop("to")),
        ("the sidecar open to one more private range", "biatec-chat-builders may connect to",
         lambda d: policy(d, "biatec-chat-builders-egress")["egress"][-1]["to"][0]["ipBlock"]["except"].remove("172.16.0.0/12")),
        ("the sidecar on 6443", "on TCP 6443", allow("biatec-chat-builders-egress", ports(6443))),
        ("the sidecar on 8443", "on TCP 8443", allow("biatec-chat-builders-egress", ports(8443))),
        ("the backend open to every port", "on any any", allow("biatec-chat-backend-egress", {})),
        ("the backend on 22", "on TCP 22", allow("biatec-chat-backend-egress", ports(22))),
        ("the backend to every Postgres", 'biatec-chat-backend may connect to "any" on TCP 5432', lambda d: policy(d, "biatec-chat-backend-egress")["egress"][0].pop("to")),
        ("another policy that allows more", "on TCP 22", lambda d: d.append({"kind": "NetworkPolicy", "metadata": {"name": "more"}, "spec": {
            "podSelector": {}, "policyTypes": ["Egress"], "egress": [ports(22)]}})),
        ("databases and demo on 443", "biatec-chat-postgres may connect", allow("biatec-chat-no-egress", ports(443))),
        ("databases and demo on 80", "biatec-chat-redis may connect", allow("biatec-chat-no-egress", ports(80))),
        ("databases and demo with DNS", "biatec-chat-postgres may connect", allow("biatec-chat-no-egress", ports(53, "UDP"))),
        ("databases and demo to the pods of the namespace", "biatec-chat-redis may connect", allow("biatec-chat-no-egress", {"to": [{"podSelector": {}}], **ports(8080)})),
        ("an address in an init container", "needs algod.example:4001",
         lambda d: pod(SIDECAR)(d)["spec"].update(initContainers=[{"name": "i", "env": [{"name": "A", "value": "http://algod.example:4001"}]}])),
        ("an address without a scheme", "needs collector.example:4317", env("A", "collector.example:4317")),
        ("a private IP address for the sidecar", "needs 10.1.2.3:443", env("A", "https://10.1.2.3")),
        ("a second Redis endpoint", "needs redis.example:6380", env("A", "biatec-chat-redis:6379,redis.example:6380,password=x")),
        ("a Service of another namespace", "needs otel.monitoring.svc:4317", lambda d: config(d).update(Telemetry__OtlpEndpoint="http://otel.monitoring.svc:4317")),
        ("Postgres open to all", 'biatec-chat-postgres may be reached by "any"', drop("biatec-chat-postgres")),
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
    # And a good change is accepted: a collector in another namespace, with its rule and its entry in the list.
    good, collector = copy.deepcopy(plain["main"]), {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "monitoring"}}, "podSelector": {"matchLabels": {"app": "otel"}}}
    config(good).update(Telemetry__OtlpEndpoint="http://otel.monitoring.svc:4317")
    allow("biatec-chat-backend-egress", {"to": [collector], **ports(4317)})(good)
    if errors := check(good, "x", False, {**EGRESS, BACKEND: EGRESS[BACKEND] + [(collector, "TCP", 4317)]}):
        missed.append(f"a collector with its rule was refused: {errors}")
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
        print(f"self-test passed: {len(cases) + len(closed_cases)} bad overlays are all rejected, a good change is accepted")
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
        print(f"overlays {', '.join(plain)}: the egress rules are exactly the intended ones and allow the addresses in the environment; no pod has a service account token")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
