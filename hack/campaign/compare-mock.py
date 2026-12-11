#!/usr/bin/env python3
"""Compares a recording of the real API (record-proxy.py) with hack/bench/mock.py.

  compare-mock.py [recording.jsonl]     default: the newest file in ~/.local/state/pc-campaign/recordings/

For every resource of Block 1 the recorded POST body is replayed against a fresh mock, then GET, PATCH
(if recorded), DELETE and GET again. Printed are only differences: status codes, and field names
(never values) present in only one of the two answers. Field names that exist only in the mock are
listed too, since they are untested assumptions. Runs its own mock on a free port.
"""
import base64, glob, json, os, re, subprocess, sys, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
MOCK = os.path.join(HERE, "..", "bench", "mock.py")
PORT = 18997
REC = sys.argv[1] if len(sys.argv) > 1 else sorted(glob.glob(os.path.expanduser("~/.local/state/pc-campaign/recordings/*.jsonl")))[-1]

ID = re.compile(r"/(env|sa|op|pool|rb|lkc)-[A-Za-z0-9]+|/[A-Z0-9]{16}(?=$|/)")
norm = lambda p: ID.sub("/<id>", p.split("?")[0])


def shape(v, pre=""):
    out = {}
    if isinstance(v, dict):
        for k, x in v.items():
            out.update(shape(x, pre + "." + k))
    elif isinstance(v, list):
        out[pre + "[]"] = "list"
        for x in v[:1]:
            out.update(shape(x, pre + "[]"))
    else:
        out[pre] = type(v).__name__
    return out


def call(method, path, body=None):
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (PORT, path), method=method,
                                 data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Authorization", "Basic " + base64.b64encode(b"K:S").decode())
    req.add_header("Content-Type", "application/json")
    try:
        r = urllib.request.urlopen(req, timeout=30)
        code, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, raw = e.code, e.read()
    try:
        return code, json.loads(raw) if raw else None
    except ValueError:
        return code, None


# --- what the real API did ----------------------------------------------------------------
real = {}  # (method, normalized path) -> list of records
for line in open(REC):
    r = json.loads(line)
    real.setdefault((r["method"], norm(r["path"])), []).append(r)


def first(method, path, status=None):
    """The first record of that call; one whose bodies could be read (JSON) is preferred."""
    hits = [r for r in real.get((method, path), []) if status is None or r["status"] == status]
    readable = [r for r in hits if isinstance(r["response"], dict)]
    return (readable or hits or [None])[0]


RES = [  # name, collection path, parent needed
    ("environment", "/org/v2/environments", None),
    ("service-account", "/iam/v2/service-accounts", None),
    ("identity-provider", "/iam/v2/identity-providers", None),
    ("identity-pool", "/iam/v2/identity-providers/<id>/identity-pools", "identity-provider"),
    ("api-key", "/iam/v2/api-keys", None),
    ("role-binding", "/iam/v2/role-bindings", None),
]

mock = subprocess.Popen([sys.executable, "-I", MOCK, str(PORT)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1)
ids = {}
diffs = 0


def say(*a):
    global diffs
    diffs += 1
    print(*a)


try:
    for name, coll, parent in RES:
        post = first("POST", coll)
        if not post or not isinstance(post["request"], dict):
            print("-- %s: no recorded POST, skipped" % name); continue
        path = coll.replace("<id>", ids[parent]) if parent else coll
        code, body = call("POST", path, post["request"])
        if code != post["status"]:
            say("%-18s POST status: real %s, mock %s" % (name, post["status"], code))
        if not isinstance(body, dict) or "id" not in body:
            say("%-18s mock POST returned no object (status %s)" % (name, code)); continue
        ids[name] = body["id"]
        item = "%s/%s" % (path, body["id"])
        gpath = coll + "/<id>"
        realget = first("GET", gpath, 200)
        code, got = call("GET", item)
        if code != 200:
            say("%-18s GET status: real 200, mock %s" % (name, code))
        if realget and isinstance(realget["response"], dict) and isinstance(got, dict):
            a, b = shape(realget["response"]), shape(got)
            only_real, only_mock = sorted(set(a) - set(b)), sorted(set(b) - set(a))
            wrong = sorted(k for k in set(a) & set(b) if a[k] != b[k] and "NoneType" not in (a[k], b[k]))
            if only_real: say("%-18s GET fields only in REAL: %s" % (name, ", ".join(only_real)))
            if only_mock: say("%-18s GET fields only in MOCK: %s" % (name, ", ".join(only_mock)))
            if wrong: say("%-18s GET field types differ: %s" % (name, ", ".join("%s real %s mock %s" % (k, a[k], b[k]) for k in wrong)))
        patch = first("PATCH", gpath)
        if patch and isinstance(patch["request"], dict):
            code, _ = call("PATCH", item, patch["request"])
            if code != patch["status"]:
                say("%-18s PATCH status: real %s, mock %s" % (name, patch["status"], code))
        rd = first("DELETE", gpath)
        code, _ = call("DELETE", item)
        if rd and code != rd["status"]:
            say("%-18s DELETE status: real %s, mock %s" % (name, rd["status"], code))
        after = [r for r in real.get(("GET", gpath), []) if r["status"] != 200]
        code, _ = call("GET", item)
        if after and code != after[0]["status"]:
            say("%-18s GET after delete: real %s, mock %s" % (name, after[0]["status"], code))
    print("\n%d difference(s) between the recording %s and the mock" % (diffs, os.path.basename(REC)))
finally:
    mock.terminate()
