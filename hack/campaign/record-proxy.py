#!/usr/bin/env python3
"""Recording proxy between the provider (and the campaign scripts) and the Confluent Cloud API.

  record-proxy.py [PORT]            default 18990, upstream https://api.confluent.cloud
  UPSTREAM=http://127.0.0.1:18999   forward somewhere else (testing against the mock)

Everything is forwarded unchanged. Every exchange is appended to
~/.local/state/pc-campaign/recordings/<start time>.jsonl (mode 600) with method, path, status and the
JSON bodies. Not stored: any header (so no Authorization), and every JSON value whose key looks like a
secret (secret, password, token, private, credential) is replaced by "<redacted>".
The bodies still contain ids and names of YOUR organization: look at them before anything
leaves the machine, and scrub them (organization, user, environment ids) before they become mock fixtures.

Use it by pointing everything at the proxy: CONFLUENT_ENDPOINT=http://127.0.0.1:18990 for
setup-credentials.sh, block1.sh and cleanup.sh, and REHEARSAL=1 for run-provider.sh (the provider
only accepts an endpoint override with that switch). Listens on 127.0.0.1 only.
"""
import gzip, json, os, re, sys, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18990
UPSTREAM = os.environ.get("UPSTREAM", "https://api.confluent.cloud").rstrip("/")
DIR = os.path.join(os.environ.get("XDG_STATE_HOME", os.path.expanduser("~/.local/state")), "pc-campaign", "recordings")
os.makedirs(DIR, mode=0o700, exist_ok=True)
FILE = os.path.join(DIR, time.strftime("%Y%m%d-%H%M%S") + ".jsonl")
LOCK = threading.Lock()
SECRETISH = re.compile(r"secret|password|token|private|credential", re.I)
HOP = {"connection", "keep-alive", "transfer-encoding", "proxy-connection", "upgrade", "te", "trailers", "host", "content-length"}


def redact(v):
    if isinstance(v, dict):
        return {k: ("<redacted>" if SECRETISH.search(k) and isinstance(x, str) else redact(x)) for k, x in v.items()}
    if isinstance(v, list):
        return [redact(x) for x in v]
    return v


def as_json(raw):
    if not raw:
        return None
    try:
        return redact(json.loads(raw))
    except ValueError:
        return "<not json, %d bytes>" % len(raw)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        req = urllib.request.Request(UPSTREAM + self.path, data=body or None, method=self.command)
        for k, v in self.headers.items():
            if k.lower() not in HOP:
                req.add_header(k, v)
        t0 = time.time()
        try:
            r = urllib.request.urlopen(req, timeout=120)
        except urllib.error.HTTPError as e:
            r = e
        except Exception as e:  # upstream unreachable
            self.send_response(502); self.send_header("Content-Length", "0"); self.end_headers()
            sys.stderr.write("upstream error: %s\n" % e)
            return
        data = r.read()
        self.send_response(r.status if hasattr(r, "status") else r.code)
        for k, v in r.headers.items():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        plain = data
        if r.headers.get("Content-Encoding", "").lower() == "gzip":  # the provider asks for gzip; record what it says in clear
            try:
                plain = gzip.decompress(data)
            except OSError:
                pass
        rec = {"t": round(t0, 3), "ms": round((time.time() - t0) * 1000), "method": self.command, "path": self.path,
               "status": getattr(r, "status", None) or r.code, "request": as_json(body), "response": as_json(plain)}
        with LOCK, open(os.open(FILE, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600), "a") as f:
            f.write(json.dumps(rec) + "\n")

    do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = handle_any


if __name__ == "__main__":
    print("recording %s -> %s into %s" % ("127.0.0.1:%d" % PORT, UPSTREAM, FILE), flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
