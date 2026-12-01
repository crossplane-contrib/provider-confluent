#!/usr/bin/env python3
"""Long-running soak test of a provider variant against the API mock.

Unlike bench.py (short phases, absolute cost) this looks for things that only show up
over time: memory or goroutine growth, file descriptor leaks, resources that never get
Ready again after errors or an API outage, and objects that are left behind in (or
missing from) the external system.

One run = fresh mock + fresh provider in its own cgroup + a kind cluster for the API
server and the CRDs. It creates a base population (Environment, ServiceAccount,
Cluster, RoleBinding, Schema in equal shares) and then keeps changing it:

  every --churn-s   rotating action: update 20% of the resources, or delete and
                    recreate 10%, or (every 3rd round) an API outage of --outage-s
  always            the mock answers --fault-rate of all requests with 429/5xx

With --provider-configs 2 (default) the resources are spread over two ProviderConfigs with different
API keys; the mock keeps objects per API key, so a resource served with the wrong
credentials shows up as Not Ready and as a wrong per-key count.

Every --sample-s one JSON line goes to results/soak-<label>-<ts>.jsonl: cgroup CPU and
memory, process count, the provider's own metrics (goroutines, heap, RSS, open fds),
Ready/not-Ready counts and the mock's object count against the expected count. At the end a
summary with the growth per hour (least squares, first 10% of the samples skipped as
warm-up) and a list of findings is written next to it.

Usage (smoke test, 10 minutes):
  soak.py --label C --cmd variants/nofork.sh -n 40 --hours 0.17 --churn-s 120 --sample-s 15
Usage (24 h): soak.py --label C --cmd variants/nofork.sh -n 100 --hours 24
Needs the same environment as bench.py (KUBECONFIG, BENCH_PROVIDER_BIN, ...).
"""
import argparse, json, os, random, re, signal, subprocess, sys, tempfile, time, urllib.request

import bench
from bench import HERE, sh, Cgroup, api_stats

KINDS = [  # (kind, plural resource, name prefix)
    ("Environment", "environments.confluent.crossplane.io", "env"),
    ("ServiceAccount", "serviceaccounts.confluent.crossplane.io", "sa"),
    ("Cluster", "clusters.confluent.crossplane.io", "cl"),
    ("RoleBinding", "rolebindings.confluent.crossplane.io", "rb"),
    ("Schema", "schemas.confluent.crossplane.io", "sch"),
]
# Schemas live in the mock's Schema Registry, which is shared by all API keys, so
# they are checked by subject count instead of by objects per API key.
SR_KINDS = {"Schema"}
SR_SECRET = "soak-sr-key"
SPEC = {
    "Environment": "displayName: {dn}",
    "ServiceAccount": "displayName: {dn}\n    description: soak",
    "Cluster": ("displayName: {dn}\n    availability: SINGLE_ZONE\n    standard:\n      - {{}}\n    cloud: GCP\n"
                "    region: us-central1\n    environment:\n      - id: env-1jrymj"),
    "RoleBinding": ("crnPattern: crn://confluent.cloud/organization=1111aaaa-11aa-11aa-11aa-111111aaaaaa/"
                    "environment=env-1jrymj\n    principal: User:sa-{i}\n    roleName: CloudClusterAdmin"),
    # An update changes the doc string, so the provider registers a new version.
    "Schema": ("subjectName: {nm}-value\n    format: AVRO\n"
               "    schema: '{{\"type\": \"record\", \"name\": \"S{i}\", \"doc\": \"{dn}\", "
               "\"fields\": [{{\"name\": \"id\", \"type\": \"string\"}}]}}'\n"
               "    schemaRegistryCluster:\n      - id: lsrc-mock01\n    restEndpoint: http://127.0.0.1:{port}\n"
               "    credentials:\n      - keySecretRef: {{name: " + SR_SECRET + ", key: api_key_id{sns}}}\n"
               "        secretSecretRef: {{name: " + SR_SECRET + ", key: api_key_secret{sns}}}"),
}


def name(i):
    k, _, pre = KINDS[i % len(KINDS)]
    return k, f"soak-{pre}-{i}"


PCS = 1  # number of ProviderConfigs, set from --provider-configs
NAMESPACED = False  # --namespaced: every other block of resources uses the namespaced API
NS = "soak"  # namespace of the namespaced resources and their ProviderConfigs
PORT = 18080  # mock port, set from --port


def is_ns(i):
    """Whether resource i is namespaced. Blocks of len(KINDS)*PCS resources alternate,
    so every kind and every ProviderConfig shows up in both scopes."""
    return NAMESPACED and (i // (len(KINDS) * PCS)) % 2 == 1


def plural(res, ns):
    return res.replace(".confluent.crossplane.io", ".confluent.m.crossplane.io") if ns else res


def scopes():
    """(plural resource, kubectl namespace args) of every kind in every scope in use."""
    for _, res, _ in KINDS:
        yield res, []
        if NAMESPACED:
            yield plural(res, True), ["-n", NS]


def pc_of(i):
    """Index of the ProviderConfig of resource i: each kind is spread over all of them."""
    return (i // len(KINDS)) % PCS


def pc_name(j):
    return "default" if j == 0 else f"pc{j}"


def manifest(i, rev):
    k, nm = name(i)
    # secret references of cluster-scoped resources name the namespace, namespaced ones use their own
    spec = SPEC[k].format(dn=f"{nm}-r{rev}", i=i, nm=nm, port=PORT, sns="" if is_ns(i) else ", namespace: default")
    if is_ns(i):
        return (f"apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: {k}\nmetadata:\n  name: {nm}\n  namespace: {NS}\n"
                f"spec:\n  providerConfigRef:\n    kind: ProviderConfig\n    name: {pc_name(pc_of(i))}\n"
                f"  forProvider:\n    {spec}")
    return (f"apiVersion: confluent.crossplane.io/v1alpha1\nkind: {k}\nmetadata:\n  name: {nm}\n"
            f"spec:\n  providerConfigRef:\n    name: {pc_name(pc_of(i))}\n  forProvider:\n    {spec}")


def apply(idx, rev):
    if idx:
        sh("kubectl", "apply", "-f", "-", input="\n---\n".join(manifest(i, rev[i]) for i in idx))


def counts():
    """(total, ready, synced) over all kinds."""
    t = r = s = 0
    for res, nsargs in scopes():
        out = sh("kubectl", "get", res, *nsargs, "-o",
                 'jsonpath={range .items[*]}{.status.conditions[?(@.type=="Ready")].status}/'
                 '{.status.conditions[?(@.type=="Synced")].status}{"\\n"}{end}', check=False)
        for l in out.split():
            t += 1
            r += l.startswith("True")
            s += l.endswith("True")
    return t, r, s


def metrics(port=8080):
    try:
        text = urllib.request.urlopen(f"http://127.0.0.1:{port}/metrics", timeout=5).read().decode()
    except OSError:
        return {}
    want = {"go_goroutines": "goroutines", "go_memstats_heap_inuse_bytes": "heap_b",
            "process_resident_memory_bytes": "rss_b", "process_open_fds": "fds"}
    out = {}
    for l in text.splitlines():
        m = re.match(r"(\w+) ([0-9.e+]+)$", l)
        if m and m.group(1) in want:
            out[want[m.group(1)]] = float(m.group(2))
    return out


def sr_subjects(port, tries=5):
    """Number of subjects with a live version in the mock's Schema Registry (None if unreachable)."""
    req = urllib.request.Request(f"http://127.0.0.1:{port}/schemas?latestOnly=true",
                                 headers={"Authorization": "Basic U1JLRVk6U1JTRUNSRVQ="})  # SRKEY:SRSECRET
    for _ in range(tries):  # the mock injects faults into these requests as well
        try:
            return len(json.loads(urllib.request.urlopen(req, timeout=10).read()))
        except (OSError, ValueError):
            time.sleep(1)
    return None


def slope_per_h(ts, ys):
    n = len(ts)
    if n < 4:
        return None
    mt, my = sum(ts) / n, sum(ys) / n
    den = sum((t - mt) ** 2 for t in ts)
    return None if den == 0 else sum((t - mt) * (y - my) for t, y in zip(ts, ys)) / den * 3600


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--cmd", required=True)
    ap.add_argument("-n", type=int, default=100)
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--sample-s", type=int, default=60)
    ap.add_argument("--churn-s", type=int, default=600)
    ap.add_argument("--outage-s", type=int, default=60)
    ap.add_argument("--fault-rate", type=float, default=0.02)
    ap.add_argument("--latency-ms", type=float, default=50)
    ap.add_argument("--provision-s", type=float, default=5)
    ap.add_argument("--provider-configs", type=int, default=2,
                    help="number of ProviderConfigs with different credentials (API keys K0, K1, ...)")
    ap.add_argument("--rate-limit", type=float, default=0, help="mock rate limit in requests/s per API key (0 = off)")
    ap.add_argument("--no-retry-after", action="store_true", help="the mock's 429 answers carry no Retry-After header")
    ap.add_argument("--rotate-s", type=int, default=0,
                    help="every N seconds the secret of the last ProviderConfig gets a new API secret (0 = off)")
    ap.add_argument("--profile-s", type=int, default=0,
                    help="every N seconds save heap and goroutine profiles from the provider's pprof port (0 = off)")
    ap.add_argument("--pprof-port", type=int, default=6060)
    ap.add_argument("--max-reconcile-rate", type=int, default=100,
                    help="provider flag; the default of 10/s would cap short poll intervals")
    ap.add_argument("--poll", default="1m")
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--namespaced", action="store_true",
                    help=f"every other block of resources uses the namespaced API in namespace {NS}")
    a = ap.parse_args()
    random.seed(1)
    global PCS
    PCS = a.provider_configs
    global NAMESPACED
    NAMESPACED = a.namespaced
    global PORT
    PORT = a.port

    for res, nsargs in scopes():
        sh("kubectl", "delete", res, *nsargs, "--all", "--wait=false", check=False)
        for nm in sh("kubectl", "get", res, *nsargs, "-o", "name", check=False).split():
            sh("kubectl", "patch", nm, *nsargs, "--type", "merge", "-p", '{"metadata":{"finalizers":[]}}', check=False)
    docs = []
    if NAMESPACED:
        docs.append(f"apiVersion: v1\nkind: Namespace\nmetadata: {{name: {NS}}}")
    for ns in ["default"] + ([NS] if NAMESPACED else []):
        docs.append(f"apiVersion: v1\nkind: Secret\nmetadata: {{namespace: {ns}, name: {SR_SECRET}}}\n"
                    "stringData: {api_key_id: SRKEY, api_key_secret: SRSECRET}")
        for j in range(PCS):
            docs.append(f"""apiVersion: v1
kind: Secret
metadata: {{namespace: {NS}, name: confluent-provider-config-{j}}}
stringData:
  credentials: '{{"cloud_api_key":"K{j}","cloud_api_secret":"S{j}","endpoint":"http://127.0.0.1:{a.port}"}}'
---
apiVersion: confluent.m.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {{namespace: {NS}, name: {pc_name(j)}}}
spec:
  credentials:
    source: Secret
    secretRef: {{namespace: {NS}, name: confluent-provider-config-{j}, key: credentials}}""")
    for j in range(PCS):
        docs.append(f"""apiVersion: v1
kind: Secret
metadata: {{namespace: default, name: confluent-provider-config-{j}}}
stringData:
  credentials: '{{"cloud_api_key":"K{j}","cloud_api_secret":"S{j}","endpoint":"http://127.0.0.1:{a.port}"}}'
---
apiVersion: confluent.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {{name: {pc_name(j)}}}
spec:
  credentials:
    source: Secret
    secretRef: {{namespace: default, name: confluent-provider-config-{j}, key: credentials}}""")
    sh("kubectl", "apply", "-f", "-", input="\n---\n".join(docs))

    mock = subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), str(a.port)],
                            env=dict(os.environ, MOCK_LATENCY_MS=str(a.latency_ms), MOCK_FAULT_RATE=str(a.fault_rate),
                                     MOCK_PROVISION_S=str(a.provision_s), MOCK_RATE_LIMIT=str(a.rate_limit),
                                     MOCK_RETRY_AFTER="0" if a.no_retry_after else "1"),
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)
    logf = open(os.path.join(tempfile.gettempdir(), f"soak-{a.label}.log"), "w")
    prov = subprocess.Popen(["systemd-run", "--user", "--scope", "--quiet", "--collect",
                             "-p", "CPUAccounting=yes", "-p", "MemoryAccounting=yes", a.cmd, "--poll", a.poll,
                             "--pprof-bind-address", f"127.0.0.1:{a.pprof_port}", "--max-reconcile-rate", str(a.max_reconcile_rate)],
                            stdout=logf, stderr=subprocess.STDOUT, start_new_session=True)
    time.sleep(3)
    cg = Cgroup(prov.pid)
    ts = int(time.time())
    out = os.path.join(HERE, "results", f"soak-{a.label}-{ts}")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    series, events = [], []
    rev = [0] * a.n
    alive = set(range(a.n))
    t0 = time.time()
    deadline = t0 + a.hours * 3600
    last_cpu = [cg.cpu_usec(), t0]
    recovering = []  # (event, started) waiting for everything to be Ready again

    def event(kind, **kw):
        e = dict(t=round(time.time() - t0), kind=kind, **kw)
        events.append(e)
        print("event", e, flush=True)

    def rotate(n):
        j = PCS - 1
        creds = json.dumps({"cloud_api_key": f"K{j}", "cloud_api_secret": f"S{j}-rot{n}",
                            "endpoint": f"http://127.0.0.1:{a.port}"})
        for ns in ["default"] + ([NS] if NAMESPACED else []):
            sh("kubectl", "patch", "secret", f"confluent-provider-config-{j}", "-n", ns, "--type", "merge",
               "-p", json.dumps({"stringData": {"credentials": creds}}))
        event("rotate credentials", providerConfig=pc_name(j))

    def profile(n):
        for kind, q in (("heap", "heap?gc=1"), ("goroutine", "goroutine")):
            try:
                data = urllib.request.urlopen(f"http://127.0.0.1:{a.pprof_port}/debug/pprof/{q}", timeout=60).read()
                with open(f"{out}.{kind}-{n:03d}.pb.gz", "wb") as f:
                    f.write(data)
            except OSError as e:
                event("profile failed", what=kind, error=str(e))

    def sample():
        now = time.time()
        cpu = cg.cpu_usec()
        total, ready, synced = counts()
        st = api_stats(a.port)
        row = dict(t=round(now - t0), cpu_s=round((cpu - last_cpu[0]) / 1e6, 2), interval_s=round(now - last_cpu[1], 1),
                   mem_mb=round(int(open(cg.path + "/memory.current").read()) / 2**20, 1),
                   procs=len(open(cg.path + "/cgroup.procs").read().split()),
                   mrs=total, ready=ready, synced=synced, expected=len(alive), mock_objects=st["objects"],
                   mock_get=st["GET"], mock_post=st["POST"], mock_patch=st["PATCH"], mock_delete=st["DELETE"],
                   mock_faults=st.get("faults", 0), mock_limited=st.get("limited", 0), tenants=st.get("tenants", {}),
                   sr_subjects=sr_subjects(a.port), **metrics())
        last_cpu[:] = [cpu, now]
        series.append(row)
        with open(out + ".jsonl", "a") as f:
            f.write(json.dumps(row) + "\n")
        for ev, started in list(recovering):
            if ready == total == len(alive):
                event("recovered", after=ev, seconds=round(now - started))
                recovering.remove((ev, started))
        print(f"t={row['t']:>6}s cpu={row['cpu_s']:>6}s mem={row['mem_mb']:>6}MB procs={row['procs']:>2} "
              f"gor={row.get('goroutines', '-')} fds={row.get('fds', '-')} ready={ready}/{len(alive)} "
              f"mock_obj={st['objects']}{st.get('tenants')} sr={row['sr_subjects']} faults={st.get('faults', 0)} limited={st.get('limited', 0)}", flush=True)

    rounds = 0
    try:
        apply(sorted(alive), rev)
        bench.wait(lambda: counts()[1], a.n, a.timeout, "ready")
        event("base population ready", n=a.n)
        next_churn = time.time() + a.churn_s
        next_rotate = time.time() + a.rotate_s
        next_profile = time.time()
        nrot = nprof = 0
        while time.time() < deadline:
            time.sleep(max(0, a.sample_s - 1))
            sample()
            if a.profile_s and time.time() >= next_profile:
                next_profile += a.profile_s
                profile(nprof)
                nprof += 1
            if a.rotate_s and time.time() >= next_rotate:
                next_rotate += a.rotate_s
                nrot += 1
                rotate(nrot)
            if time.time() >= next_churn:
                next_churn += a.churn_s
                rounds += 1
                action = ["outage", "update", "recreate"][rounds % 3]
                if action == "update":
                    pick = random.sample(sorted(alive), max(1, len(alive) // 5))
                    for i in pick:
                        rev[i] += 1
                    apply(pick, rev)
                    event("update", count=len(pick))
                elif action == "recreate":
                    pick = random.sample(sorted(alive), max(1, len(alive) // 10))
                    for i in pick:
                        k, nm = name(i)
                        res = plural([r for kk, r, _ in KINDS if kk == k][0], is_ns(i))
                        sh("kubectl", "delete", res, nm, *(["-n", NS] if is_ns(i) else []), "--wait=false", check=False)
                        alive.discard(i)
                    event("delete", count=len(pick))
                    # the next round brings them back, once they are really gone
                    recovering.append(("delete", time.time()))
                    deadline_gone = time.time() + a.timeout
                    while time.time() < deadline_gone and counts()[0] > len(alive):
                        time.sleep(2)
                    for i in pick:
                        rev[i] += 1
                        alive.add(i)
                    apply(pick, rev)
                    event("recreate", count=len(pick))
                else:
                    urllib.request.urlopen(f"http://127.0.0.1:{a.port}/_admin/outage?s={a.outage_s}")
                    event("outage", seconds=a.outage_s)
                    recovering.append(("outage", time.time()))
        # let the last churn settle so that the final sample shows the steady state
        end = time.time() + 300
        while time.time() < end and counts()[1] < len(alive):
            time.sleep(5)
        sample()
        if a.profile_s:
            profile(nprof)  # final profile, taken while the provider is still running
    finally:
        cg.stop()
        os.killpg(prov.pid, signal.SIGTERM)
        mock.terminate()
        time.sleep(2)
        try:
            open(cg.path + "/cgroup.kill", "w").write("1")
        except OSError:
            pass
        for res, nsargs in scopes():
            sh("kubectl", "delete", res, *nsargs, "--all", "--wait=false", check=False)

    # --- summary ---
    skip = max(1, len(series) // 10)
    body = series[skip:]
    ts_ = [r["t"] for r in body]
    summary = dict(label=a.label, n=a.n, hours=a.hours, namespaced=a.namespaced, samples=len(series), events=events,
                   total_cpu_s=round(sum(r["cpu_s"] for r in series), 1), growth_per_hour={}, findings=[])
    for key in ("mem_mb", "rss_b", "heap_b", "goroutines", "fds", "procs"):
        ys = [r[key] for r in body if key in r]
        if len(ys) == len(body):
            s = slope_per_h(ts_, ys)
            if s is not None:
                summary["growth_per_hour"][key] = round(s / (2**20 if key.endswith("_b") else 1), 2) if key.endswith("_b") else round(s, 2)
    last = series[-1]
    g = summary["growth_per_hour"]
    if g.get("goroutines", 0) > 5:
        summary["findings"].append(f"goroutines grow by {g['goroutines']}/h")
    if g.get("fds", 0) > 2:
        summary["findings"].append(f"open fds grow by {g['fds']}/h")
    if g.get("heap_b", 0) > 5:
        summary["findings"].append(f"heap grows by {g['heap_b']} MB/h")
    never = [r for r in body if r["ready"] < r["expected"]]
    summary["samples_not_all_ready"] = f"{len(never)}/{len(body)}"
    if last["ready"] < last["expected"]:
        summary["findings"].append(f"{last['expected'] - last['ready']} resources not Ready at the end")
    # every managed resource owns exactly one object in the mock: a difference at the end
    # means orphans (more objects) or lost resources (fewer)
    want, schemas = {}, 0
    for i in alive:
        if name(i)[0] in SR_KINDS:
            schemas += 1
            continue
        want[f"K{pc_of(i)}"] = want.get(f"K{pc_of(i)}", 0) + 1
    if last["tenants"] != want:
        summary["findings"].append(f"objects per API key {last['tenants']}, expected {want}: "
                                   "resources were served with the wrong credentials")
    if last["mock_objects"] != len(alive) - schemas:
        summary["findings"].append(f"mock has {last['mock_objects']} objects for {len(alive) - schemas} resources")
    if last["sr_subjects"] != schemas:
        summary["findings"].append(f"Schema Registry has {last['sr_subjects']} live subjects for {schemas} schemas")
    summary["sr_subjects_end"] = last["sr_subjects"]
    summary["mock_objects_end"] = last["mock_objects"]
    summary["mrs_end"] = last["mrs"]
    json.dump(summary, open(out + ".summary.json", "w"), indent=1)
    print(json.dumps(summary, indent=1))


if __name__ == "__main__":
    main()
