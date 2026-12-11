#!/usr/bin/env python3
"""Stateful mock of the Confluent Cloud REST API for provider benchmarks.

It only has to be good enough for the Terraform provider to accept the
answers: resources are stored by their full path, POST creates an object from a
fixture (or echoes the body), GET returns it, PATCH deep-merges, DELETE removes
it. The fixtures come from the Terraform provider's test data (Apache-2.0).

Usage: mock.py [port]
Environment: MOCK_LATENCY_MS adds a fixed delay to every request, MOCK_FAULT_RATE
(0..1) answers that share of requests with 429/5xx, MOCK_RATE_LIMIT (requests/s per API key, token bucket) answers
the excess with 429 and, unless MOCK_RETRY_AFTER=0, a Retry-After header; MOCK_PROVISION_S keeps clusters in
PROVISIONING for that long.
Besides the Cloud API it serves the Kafka REST API v3 (topics with configs, ACLs),
the Schema Registry API (register, look up, read, list, compatibility, delete)
and API keys, so that the whole getting-started chain can run. Every
*.confluent.cloud URL in an answer, for example a cluster's http_endpoint, is
rewritten to this mock, so the provider never gets a real Confluent host.
GET /_stats returns request counts per method and the object count per API key (tenant).
"""
import base64, copy, json, os, random, re, string, sys, threading, time
from urllib.parse import parse_qs, urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18080
# MOCK_BIND/MOCK_BASE let the mock run as a pod: bind to all interfaces and
# hand out the Service URL instead of 127.0.0.1.
BIND = os.environ.get("MOCK_BIND", "127.0.0.1")
BASE = os.environ.get("MOCK_BASE", "http://127.0.0.1:%d" % PORT)
# any Confluent Cloud URL in a fixture or answer; rewritten to BASE
CONFLUENT_URL = re.compile(r"https?://[A-Za-z0-9.-]+\.confluent\.cloud(:443)?")
LATENCY = float(os.environ.get("MOCK_LATENCY_MS", "0")) / 1000
FIX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
# last collection name -> (fixture file, id prefix)
TEMPLATES = {
    "environments": ("environment.json", "env"),
    "service-accounts": ("service_account.json", "sa"),
    "clusters": ("kafka_cluster.json", "lkc"),
    "role-bindings": ("role_binding.json", "rb"),
    "api-keys": ("api_key.json", "KEY"),
    "identity-providers": ("identity_provider.json", "op"),
    "identity-pools": ("identity_pool.json", "pool"),
}
# Status codes the real API answers (recorded 2026-12-07, hack/campaign/record-proxy.py), where they are not 201 / 204
POST_STATUS = {"identity-providers": 200, "identity-pools": 200, "api-keys": 202, "clusters": 202}
DELETE_STATUS = {"identity-providers": 200, "identity-pools": 200, "role-bindings": 200}
# The real API answers 403, not 404, for API keys and role bindings that do not exist (any more)
FORBIDDEN_WHEN_MISSING = ("api-keys", "role-bindings")
# clusters report PROVISIONING for this long after creation, like the real API
PROVISION_S = float(os.environ.get("MOCK_PROVISION_S", "0"))
RATE_LIMIT = float(os.environ.get("MOCK_RATE_LIMIT", "0"))  # requests per second and API key, 0 = off
RETRY_AFTER = os.environ.get("MOCK_RETRY_AFTER", "1") == "1"  # send a Retry-After header with 429
BUCKETS = {}  # API key -> (tokens, last refill)
FAULT_RATE = float(os.environ.get("MOCK_FAULT_RATE", "0"))
OUTAGE_UNTIL = [0.0]  # GET /_admin/outage?s=60 makes every request fail with 503 for 60 s
STORE = {}
TOPICS = {}  # (cluster id, topic name) -> {"partitions_count": n, "configs": {name: value}}
ACLS = {}  # cluster id -> list of ACL dicts
BROKER_CONFIGS = {}  # cluster id -> {name: value}, the settings of a Dedicated cluster
SUBJECTS = {}  # subject -> list of versions {"version", "id", "schema", "schemaType", "references", "deleted"}
SCHEMA_IDS = [100000]
ACL_FIELDS = ("resource_type", "resource_name", "pattern_type", "principal", "host", "operation", "permission")
STATS = {"GET": 0, "POST": 0, "PATCH": 0, "DELETE": 0}
LOCK = threading.Lock()


def deep_merge(a, b):
    for k, v in b.items():
        if isinstance(v, dict) and isinstance(a.get(k), dict):
            deep_merge(a[k], v)
        else:
            a[k] = v
    return a


def rid(prefix):
    return prefix + "-" + "".join(random.choice(string.ascii_lowercase + string.digits) for _ in range(6))


def api_key_id():
    return "".join(random.choice(string.ascii_uppercase + string.digits) for _ in range(16))


def topic_json(cid, name, t):
    self_url = "%s/kafka/v3/clusters/%s/topics/%s" % (BASE, cid, name)
    return {"kind": "KafkaTopic", "metadata": {"self": self_url, "resource_name": "crn:///kafka=%s/topic=%s" % (cid, name)},
            "cluster_id": cid, "topic_name": name, "is_internal": False, "replication_factor": 3,
            "partitions_count": t["partitions_count"], "partitions": {"related": self_url + "/partitions"},
            "configs": {"related": self_url + "/configs"},
            "partition_reassignments": {"related": self_url + "/partitions/-/reassignment"}, "authorized_operations": []}


def config_json(cid, name, key, value):
    self_url = "%s/kafka/v3/clusters/%s/topics/%s/configs/%s" % (BASE, cid, name, key)
    return {"kind": "KafkaTopicConfig", "metadata": {"self": self_url, "resource_name": "crn:///kafka=%s/topic=%s/config=%s" % (cid, name, key)},
            "cluster_id": cid, "topic_name": name, "name": key, "value": value, "is_default": False, "is_read_only": False,
            "is_sensitive": False, "source": "DYNAMIC_TOPIC_CONFIG", "synonyms": []}


def acl_json(cid, a):
    return dict(a, kind="KafkaAcl", cluster_id=cid, metadata={"self": "%s/kafka/v3/clusters/%s/acls" % (BASE, cid)})


def acl_matches(a, q):
    """Kafka REST ACL filter: a missing parameter, ANY or an empty name/host matches everything."""
    for f in ACL_FIELDS:
        v = q.get(f, [""])[0]
        if v in ("", "ANY") or (f == "pattern_type" and v == "MATCH"):
            continue
        if a.get(f) != v:
            return False
    return True


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _send(self, code, obj=None, headers=None):
        data = b"" if obj is None else CONFLUENT_URL.sub(BASE, json.dumps(obj)).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _start(self):
        """Counts the request and injects faults; returns True if it already answered."""
        with LOCK:
            STATS[self.command] += 1
        if LATENCY:
            time.sleep(LATENCY)
        if self._tenant().startswith("WRONGKEY"):  # the campaign tests a wrong key against the mock with this prefix
            self._send(401, {"errors": [{"id": "x", "status": "401", "code": "invalid_token", "detail": "Unauthorized"}]})
            return True
        if time.time() < OUTAGE_UNTIL[0]:
            self._send(503, {"errors": [{"status": "503", "detail": "outage"}]})
            return True
        if RATE_LIMIT:
            key, now = self._tenant(), time.time()
            with LOCK:
                tokens, last = BUCKETS.get(key, (RATE_LIMIT, now))
                tokens = min(RATE_LIMIT, tokens + (now - last) * RATE_LIMIT)
                limited = tokens < 1
                BUCKETS[key] = (tokens if limited else tokens - 1, now)
                if limited:
                    STATS["limited"] = STATS.get("limited", 0) + 1
            if limited:
                self._send(429, {"errors": [{"status": "429", "detail": "rate limit exceeded"}]},
                           {"Retry-After": "1"} if RETRY_AFTER else None)
                return True
        if FAULT_RATE and random.random() < FAULT_RATE:
            code = random.choice([429, 500, 502, 503])
            with LOCK:
                STATS["faults"] = STATS.get("faults", 0) + 1
            self._send(code, {"errors": [{"status": str(code), "detail": "injected fault"}]})
            return True
        return False

    def _tenant(self):
        """The API key of the Basic auth header: every key sees its own objects."""
        try:
            return base64.b64decode(self.headers.get("Authorization", "").split()[-1]).decode().split(":")[0]
        except Exception:
            return "anon"

    def _path(self):
        return (self._tenant(),) + tuple(x for x in self.path.split("?")[0].strip("/").split("/") if x)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def _notfound(self):
        self._send(404, {"errors": [{"id": "x", "status": "404", "code": "resource_not_found", "detail": "Resource Not Found", "source": {}}]})

    def _kafka(self, body=None):
        """Kafka REST API v3 for topics and ACLs; returns False for other paths."""
        parts = [x for x in urlsplit(self.path).path.strip("/").split("/") if x]
        if parts[:3] != ["kafka", "v3", "clusters"] or len(parts) < 5:
            return False
        cid, rest, q, m = parts[3], parts[4:], parse_qs(urlsplit(self.path).query, keep_blank_values=True), self.command
        with LOCK:
            if rest[0] == "acls":
                acls = ACLS.setdefault(cid, [])
                if m == "POST":
                    a = {f: body.get(f) for f in ACL_FIELDS}
                    if a not in acls:
                        acls.append(a)
                    return self._send(201) or True
                found = [a for a in acls if acl_matches(a, q)]
                if m == "DELETE":
                    ACLS[cid] = [a for a in acls if a not in found]
                    return self._send(200, {"data": [acl_json(cid, a) for a in found]}) or True
                return self._send(200, {"kind": "KafkaAclList", "metadata": {"self": BASE + self.path, "next": None},
                                        "data": [acl_json(cid, a) for a in found]}) or True
            if rest[0] == "broker-configs:alter" and m == "POST":
                for c in body.get("data") or []:
                    BROKER_CONFIGS.setdefault(cid, {})[c["name"]] = c.get("value")
                return self._send(204) or True
            if rest[0] == "broker-configs" and len(rest) == 1 and m == "GET":
                return self._send(200, {"kind": "KafkaClusterConfigList", "metadata": {"self": BASE + self.path, "next": None},
                                        "data": [{"kind": "KafkaClusterConfig", "cluster_id": cid, "name": k, "value": v, "is_default": False,
                                                  "is_read_only": False, "is_sensitive": False, "source": "DYNAMIC_BROKER_CONFIG"}
                                                 for k, v in BROKER_CONFIGS.get(cid, {}).items()]}) or True
            if rest[0] == "broker-configs" and len(rest) == 2 and m == "GET":
                v = BROKER_CONFIGS.get(cid, {}).get(rest[1])
                if v is None:
                    return self._send(404, {"error_code": 40400, "message": "Config %s not found." % rest[1]}) or True
                return self._send(200, {"kind": "KafkaClusterConfig", "cluster_id": cid, "name": rest[1], "value": v, "is_default": False,
                                        "is_read_only": False, "is_sensitive": False, "source": "DYNAMIC_BROKER_CONFIG"}) or True
            if rest[0] != "topics":
                return self._notfound() or True
            if len(rest) == 1:
                if m == "POST":
                    name = body.get("topic_name", "")
                    if (cid, name) in TOPICS:
                        return self._send(400, {"error_code": 40002, "message": "Topic '%s' already exists." % name}) or True
                    t = TOPICS[(cid, name)] = {"partitions_count": body.get("partitions_count") or 6,
                                              "configs": {c["name"]: c["value"] for c in body.get("configs") or []}}
                    return self._send(201, topic_json(cid, name, t)) or True
                return self._send(200, {"kind": "KafkaTopicList", "metadata": {"self": BASE + self.path, "next": None},
                                        "data": [topic_json(c, n, t) for (c, n), t in TOPICS.items() if c == cid]}) or True
            name = rest[1]
            t = TOPICS.get((cid, name))
            if t is None:
                return self._send(404, {"error_code": 40403, "message": "This server does not host this topic-partition."}) or True
            if len(rest) == 2:
                if m == "DELETE":
                    del TOPICS[(cid, name)]
                    return self._send(204) or True
                if m == "PATCH":
                    t["partitions_count"] = body.get("partitions_count", t["partitions_count"])
                return self._send(200, topic_json(cid, name, t)) or True
            if rest[2] == "configs:alter" and m == "POST":
                for c in body.get("data") or []:
                    if c.get("operation") == "DELETE":
                        t["configs"].pop(c["name"], None)
                    else:
                        t["configs"][c["name"]] = c.get("value")
                return self._send(204) or True
            if rest[2] == "configs" and len(rest) == 4:
                if rest[3] not in t["configs"]:
                    return self._send(404, {"error_code": 40400, "message": "Config %s not found." % rest[3]}) or True
                return self._send(200, config_json(cid, name, rest[3], t["configs"][rest[3]])) or True
            if rest[2] == "configs":
                return self._send(200, {"kind": "KafkaTopicConfigList", "metadata": {"self": BASE + self.path, "next": None},
                                        "data": [config_json(cid, name, k, v) for k, v in t["configs"].items()]}) or True
        return self._notfound() or True

    def _sr(self, body=None):
        """Schema Registry API; returns False for other paths."""
        u = urlsplit(self.path)
        parts = [x for x in u.path.strip("/").split("/") if x]
        q, m = parse_qs(u.query, keep_blank_values=True), self.command
        if not parts or parts[0] not in ("subjects", "schemas", "compatibility"):
            return False

        def out(subject, v):
            o = {"subject": subject, "version": v["version"], "id": v["id"], "schema": v["schema"]}
            if v.get("schemaType") and v["schemaType"] != "AVRO":
                o["schemaType"] = v["schemaType"]
            if v.get("references"):
                o["references"] = v["references"]
            return o

        def live(subject):
            return [v for v in SUBJECTS.get(subject, []) if not v["deleted"]]

        def err(code, ec, msg):
            return self._send(code, {"error_code": ec, "message": msg}) or True

        with LOCK:
            if parts[0] == "compatibility":
                return self._send(200, {"is_compatible": True}) or True
            if parts[0] == "schemas" and len(parts) == 1:
                prefix, latest = q.get("subjectPrefix", [""])[0], q.get("latestOnly", ["false"])[0] == "true"
                res = []
                for subject in sorted(SUBJECTS):
                    if subject.startswith(prefix):
                        vs = live(subject)
                        res += [out(subject, v) for v in (vs[-1:] if latest else vs)]
                return self._send(200, res) or True
            if parts[0] != "subjects" or len(parts) < 2:
                return self._notfound() or True
            subject = parts[1]
            same = lambda v: v["schema"] == body.get("schema") and (v.get("schemaType") or "AVRO") == (body.get("schemaType") or "AVRO")
            if len(parts) == 2 and m == "POST":  # look up a schema under the subject
                for v in live(subject):
                    if same(v):
                        return self._send(200, out(subject, v)) or True
                return err(404, 40403, "Schema not found")
            if len(parts) == 3 and parts[2] == "versions" and m == "POST":  # register
                for v in live(subject):
                    if same(v):
                        return self._send(200, {"id": v["id"]}) or True
                SCHEMA_IDS[0] += 1
                vs = SUBJECTS.setdefault(subject, [])
                vs.append({"version": len(vs) + 1, "id": SCHEMA_IDS[0], "schema": body.get("schema", ""),
                           "schemaType": body.get("schemaType") or "AVRO", "references": body.get("references") or [], "deleted": False})
                return self._send(200, {"id": SCHEMA_IDS[0]}) or True
            if len(parts) == 4 and parts[2] == "versions":
                vs = live(subject)
                v = vs[-1] if parts[3] == "latest" and vs else next((x for x in SUBJECTS.get(subject, []) if str(x["version"]) == parts[3]), None)
                if v is None:
                    return err(404, 40402, "Version not found.")
                if m == "DELETE":
                    if q.get("permanent", ["false"])[0] == "true":
                        SUBJECTS[subject].remove(v)
                        if not SUBJECTS[subject]:
                            del SUBJECTS[subject]
                    else:
                        v["deleted"] = True
                    return self._send(200, v["version"]) or True
                if v["deleted"]:
                    return err(404, 40402, "Version not found.")
                return self._send(200, out(subject, v)) or True
        return self._notfound() or True

    def do_POST(self):
        if self._start():
            self.rfile.read(int(self.headers.get('Content-Length') or 0))
            return
        body = self._body()
        if self._kafka(body) or self._sr(body):
            return
        p = self._path()
        tpl, pre = TEMPLATES.get(p[-1], (None, p[-1][:3]))
        oid = api_key_id() if p[-1] == "api-keys" else rid(pre)
        if tpl:
            raw = open(os.path.join(FIX, tpl)).read()
            obj = json.loads(raw.replace(json.loads(raw)["id"], oid))
            deep_merge(obj, body)
            obj["id"] = oid
            obj.setdefault("metadata", {})["created_at"] = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + ".000000Z"
            if p[-1] == "clusters":
                obj["_born"] = time.time()
            if p[-1] == "api-keys":
                # the provider sends only id and kind of the resource; the API fills in the rest from the id
                rid_ = (body.get("spec", {}).get("resource") or {}).get("id", "")
                if rid_.startswith("lsrc-"):
                    obj["spec"]["resource"].update({"api_version": "srcm/v2", "related": "%s/srcm/v2/clusters/%s" % (BASE, rid_)})
                obj["spec"]["secret"] = "".join(random.choice(string.ascii_letters + string.digits) for _ in range(64))
        else:
            obj = dict(body)
            obj["id"] = oid
        with LOCK:
            if p[-1] == "environments" and any(k[:-1] == p and v.get("display_name") == obj.get("display_name") for k, v in STORE.items()):
                # the real API: 409 "Environment name is already in use"
                self._send(409, {"errors": [{"id": "x", "status": "409", "code": "resource_already_exists", "detail": "account service: could not create account: Environment name is already in use"}]})
                return
            STORE[p + (oid,)] = obj
            # Like the real API, the first Kafka cluster in an environment with
            # Stream Governance gets a Schema Registry cluster. The Terraform
            # provider waits up to 10 minutes for it after creating the cluster.
            if p[1:] == ("cmk", "v2", "clusters"):
                env = (body.get("spec", {}).get("environment") or {}).get("id", "")
                sr = (p[0], "srcm", "v3", "clusters")
                if not any(k[:-1] == sr and v.get("spec", {}).get("environment", {}).get("id") == env for k, v in STORE.items()):
                    sid = rid("lsrc")
                    STORE[sr + (sid,)] = {"api_version": "srcm/v3", "kind": "Cluster", "id": sid,
                                          "metadata": {"resource_name": "crn://confluent.cloud/organization=mock/environment=%s/schema-registry=%s" % (env, sid)},
                                          "spec": {"environment": {"id": env}, "package": "ESSENTIALS", "http_endpoint": BASE, "cloud": "AWS", "region": "us-east-2", "display_name": "Default"},
                                          "status": {"phase": "PROVISIONED"}}
        if p[-1] in ("environments", "service-accounts", "api-keys", "clusters") and os.environ.get("MOCK_CREATE_DELAY"):
            time.sleep(float(os.environ["MOCK_CREATE_DELAY"]))   # the object exists, the answer is late: a kill in between loses the answer
        self._send(POST_STATUS.get(p[-1], 201), {k: v for k, v in obj.items() if k != "_born"})

    def do_GET(self):
        if self.path == "/_stats":
            with LOCK:
                # objects/tenants count what managed resources own; the Schema
                # Registry clusters the mock creates on its own are reported
                # as implicit, since no managed resource owns them.
                tenants, implicit = {}, 0
                for k in STORE:
                    if k[1:4] == ("srcm", "v3", "clusters"):
                        implicit += 1
                        continue
                    tenants[k[0]] = tenants.get(k[0], 0) + 1
                return self._send(200, dict(STATS, objects=sum(tenants.values()), tenants=tenants, implicit=implicit))
        if self.path.startswith("/_admin/outage"):
            OUTAGE_UNTIL[0] = time.time() + float(self.path.split("s=")[-1])
            return self._send(200, {})
        if self._start():
            return
        if self._kafka() or self._sr():
            return
        p = self._path()
        with LOCK:
            if p in STORE:
                obj = copy.deepcopy(STORE[p])
                if p[-2] == "api-keys":
                    obj["spec"].pop("secret", None)
                if p[-2] == "clusters" and time.time() - obj.get("_born", 0) >= PROVISION_S:
                    obj["status"] = {"phase": "PROVISIONED"}
                    cfg = obj.get("spec", {}).get("config", {})
                    if cfg.get("kind") == "Dedicated":
                        obj["status"]["cku"] = cfg.get("cku", 1)
                return self._send(200, {k: v for k, v in obj.items() if k != "_born"})
            items = [{k2: v2 for k2, v2 in v.items() if k2 != "_born"} for k, v in STORE.items() if k[:-1] == p]
        if items or p[-1] in TEMPLATES:
            return self._send(200, {"api_version": "v2", "kind": "list", "data": items})
        if len(p) > 1 and p[-2] in FORBIDDEN_WHEN_MISSING:
            return self._send(403, {"errors": [{"id": "x", "status": "403", "code": "access_denied", "detail": "access denied"}]})
        self._notfound()

    def do_PATCH(self):
        if self._start():
            self.rfile.read(int(self.headers.get('Content-Length') or 0))
            return
        body = self._body()
        if self._kafka(body):
            return
        p = self._path()
        with LOCK:
            obj = STORE.get(p)
            if obj is None:
                return self._notfound()
            deep_merge(obj, body)
            out = copy.deepcopy(obj)
        self._send(200, out)

    def do_DELETE(self):
        if self._start():
            self.rfile.read(int(self.headers.get('Content-Length') or 0))
            return
        if self._kafka() or self._sr():
            return
        p = self._path()
        with LOCK:
            existed = STORE.pop(p, None)
            if existed is not None and p[1:-1] == ("org", "v2", "environments"):
                # the Schema Registry cluster goes with its environment
                for k in [k for k, v in STORE.items() if k[1:4] == ("srcm", "v3", "clusters") and k[0] == p[0]
                          and v.get("spec", {}).get("environment", {}).get("id") == p[-1]]:
                    del STORE[k]
        self._send(DELETE_STATUS.get(p[-2], 204)) if existed is not None else self._notfound()


ThreadingHTTPServer((BIND, PORT), H).serve_forever()
