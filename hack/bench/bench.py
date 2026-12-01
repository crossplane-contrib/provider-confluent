#!/usr/bin/env python3
"""Benchmark harness for provider-confluent variants against the API mock.

One run = fresh mock + fresh provider process in its own cgroup + a kind
cluster that only hosts the API server and the CRDs. Phases:

  startup  provider process up, nothing to do
  create   apply N managed resources (half Environment, half ServiceAccount)
           and wait until all are Ready
  idle     no changes, the provider re-checks every resource (--poll)
  update   change spec.forProvider.displayName of all, wait until the mock saw all PATCHes
  delete   delete all, wait until they are gone

For every phase it records wall time, CPU seconds and API requests (deltas)
and the peak memory and process count seen while the phase ran. CPU, memory
and process count come from the provider's cgroup, so child processes such as
the Terraform CLI are included.

Usage: bench.py --label A --cmd variants/fork-shared.sh -n 50 [--latency-ms 0]
Needs: KUBECONFIG pointing at a cluster with the CRDs from package/crds, the
ProviderConfig secret is created here. Results go to results/<label>-n<N>-<ts>.json
"""
import argparse, json, os, signal, subprocess, sys, tempfile, threading, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ENV_KIND = "environments.confluent.crossplane.io"
SA_KIND = "serviceaccounts.confluent.crossplane.io"


def sh(*args, input=None, check=True):
    r = subprocess.run(args, input=input, capture_output=True, text=True)
    if check and r.returncode:
        raise RuntimeError(f"{args[:3]}: {r.stderr.strip()}")
    return r.stdout


def manifests(n, suffix):
    docs = []
    for i in range(n):
        kind, grp = ("Environment", "env") if i % 2 == 0 else ("ServiceAccount", "sa")
        extra = "" if kind == "Environment" else "\n    description: bench"
        docs.append(f"""apiVersion: confluent.crossplane.io/v1alpha1
kind: {kind}
metadata:
  name: bench-{grp}-{i}
spec:
  forProvider:
    displayName: bench-{i}{suffix}{extra}""")
    return "\n---\n".join(docs)


def count_ready():
    out = ""
    for k in (ENV_KIND, SA_KIND):
        out += sh("kubectl", "get", k, "-o",
                  'jsonpath={range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\\n"}{end}', check=False)
    return sum(1 for l in out.split() if l == "True")


def count_observed(suffix):
    out = ""
    for k in (ENV_KIND, SA_KIND):
        out += sh("kubectl", "get", k, "-o",
                  'jsonpath={range .items[*]}{.status.atProvider.displayName}{"\\n"}{end}', check=False)
    return sum(1 for l in out.split() if l.endswith(suffix))


def count_existing():
    return sum(len(sh("kubectl", "get", k, "--no-headers", check=False).split("\n")) - 1 for k in (ENV_KIND, SA_KIND))


def wait(pred, target, timeout, what):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if pred() == target:
            return time.time() - t0
        time.sleep(1)
    raise TimeoutError(f"{what}: {pred()}/{target} after {timeout}s")


def api_stats(port):
    return json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/_stats"))


class Cgroup:
    def __init__(self, pid):
        rel = open(f"/proc/{pid}/cgroup").read().strip().split(":")[-1]
        self.path = "/sys/fs/cgroup" + rel
        self.max_mem = 0
        self.max_procs = 0
        self._stop = False
        threading.Thread(target=self._sample, daemon=True).start()

    def cpu_usec(self):
        for l in open(self.path + "/cpu.stat"):
            if l.startswith("usage_usec"):
                return int(l.split()[1])

    def _sample(self):
        while not self._stop:
            try:
                self.max_mem = max(self.max_mem, int(open(self.path + "/memory.current").read()))
                self.max_procs = max(self.max_procs, len(open(self.path + "/cgroup.procs").read().split()))
            except OSError:
                pass
            time.sleep(0.2)

    def reset_peaks(self):
        self.max_mem = self.max_procs = 0

    def stop(self):
        self._stop = True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", required=True)
    ap.add_argument("--cmd", required=True, help="script that execs the provider (must use exec)")
    ap.add_argument("-n", type=int, required=True, help="number of managed resources")
    ap.add_argument("--latency-ms", type=float, default=0)
    ap.add_argument("--idle-s", type=int, default=90)
    ap.add_argument("--poll", default="30s")
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--timeout", type=int, default=900)
    a = ap.parse_args()

    # clean slate: no leftovers from earlier runs
    for k in (ENV_KIND, SA_KIND):
        sh("kubectl", "delete", k, "--all", "--wait=false", check=False)
        for name in sh("kubectl", "get", k, "-o", "name", check=False).split():
            sh("kubectl", "patch", name, "--type", "merge", "-p", '{"metadata":{"finalizers":[]}}', check=False)
    sh("kubectl", "apply", "-f", "-", input=f"""apiVersion: v1
kind: Secret
metadata: {{namespace: default, name: confluent-provider-config}}
stringData:
  credentials: '{{"cloud_api_key":"K","cloud_api_secret":"S","endpoint":"http://127.0.0.1:{a.port}"}}'
---
apiVersion: confluent.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {{name: default}}
spec:
  credentials:
    source: Secret
    secretRef: {{namespace: default, name: confluent-provider-config, key: credentials}}
""")

    mock = subprocess.Popen([sys.executable, os.path.join(HERE, "mock.py"), str(a.port)],
                            env=dict(os.environ, MOCK_LATENCY_MS=str(a.latency_ms)),
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)
    logf = open(os.path.join(tempfile.gettempdir(), f"bench-{a.label}.log"), "w")
    prov = subprocess.Popen(["systemd-run", "--user", "--scope", "--quiet", "--collect",
                             "-p", "CPUAccounting=yes", "-p", "MemoryAccounting=yes",
                             a.cmd, "--poll", a.poll],
                            stdout=logf, stderr=subprocess.STDOUT, start_new_session=True)
    time.sleep(3)
    cg = Cgroup(prov.pid)
    result = {"label": a.label, "n": a.n, "latency_ms": a.latency_ms, "poll": a.poll,
              "cores": os.cpu_count(), "phases": {}}

    def phase(name, fn):
        cg.reset_peaks()
        c0, t0, s0 = cg.cpu_usec(), time.time(), api_stats(a.port)
        extra = fn() or {}
        s1 = api_stats(a.port)
        result["phases"][name] = dict(
            wall_s=round(time.time() - t0, 2), cpu_s=round((cg.cpu_usec() - c0) / 1e6, 2),
            api_get=s1["GET"] - s0["GET"], api_post=s1["POST"] - s0["POST"],
            api_patch=s1["PATCH"] - s0["PATCH"], api_delete=s1["DELETE"] - s0["DELETE"],
            peak_mem_mb=round(cg.max_mem / 2**20), peak_procs=cg.max_procs, **extra)
        p = result["phases"][name]
        print(f"{name:8} wall={p['wall_s']}s cpu={p['cpu_s']}s mem={p['peak_mem_mb']}MB "
              f"procs={p['peak_procs']} api(g/p/u/d)={p['api_get']}/{p['api_post']}/{p['api_patch']}/{p['api_delete']}", flush=True)

    try:
        phase("startup", lambda: time.sleep(10))

        def create():
            sh("kubectl", "apply", "-f", "-", input=manifests(a.n, ""))
            return {"to_ready_s": round(wait(count_ready, a.n, a.timeout, "ready"), 2)}
        phase("create", create)

        phase("idle", lambda: time.sleep(a.idle_s))

        def update():
            # to_patched_s: time until the mock has seen all PATCH calls, i.e. how fast the
            # provider applies the change. to_observed_s additionally waits for the status
            # to catch up, which only happens on the next poll and mostly measures --poll.
            p0 = api_stats(a.port)["PATCH"]
            sh("kubectl", "apply", "-f", "-", input=manifests(a.n, "-v2"))
            patched = wait(lambda: min(api_stats(a.port)["PATCH"] - p0, a.n), a.n, a.timeout, "patched")
            return {"to_patched_s": round(patched, 2),
                    "to_observed_s": round(wait(lambda: count_observed("-v2"), a.n, a.timeout, "observed"), 2)}
        phase("update", update)

        def delete():
            for k in (ENV_KIND, SA_KIND):
                sh("kubectl", "delete", k, "--all", "--wait=false")
            return {"to_gone_s": round(wait(count_existing, 0, a.timeout, "gone"), 2)}
        phase("delete", delete)
        result["total_cpu_s"] = round(cg.cpu_usec() / 1e6, 2)
        result["objects_left_in_mock"] = api_stats(a.port)["objects"]
    finally:
        cg.stop()
        os.killpg(prov.pid, signal.SIGTERM)
        mock.terminate()
        time.sleep(2)
        try:  # the plugin process may outlive the provider: kill the whole cgroup
            open(cg.path + "/cgroup.kill", "w").write("1")
        except OSError:
            pass

    os.makedirs(os.path.join(HERE, "results"), exist_ok=True)
    out = os.path.join(HERE, "results", f"{a.label}-n{a.n}-{int(time.time())}.json")
    json.dump(result, open(out, "w"), indent=1)
    print("saved", out)


if __name__ == "__main__":
    main()
