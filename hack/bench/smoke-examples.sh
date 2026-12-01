#!/usr/bin/env bash
# Smoke test of the examples against the API mock, in both scopes.
#
# Applies examples/{cluster,namespaced}/getting-started/kafka.yaml and
# examples/{cluster,namespaced}/confluent/v1alpha1/schema.yaml, runs the
# provider against mock.py, waits until all of them are Ready, changes a topic
# and a schema, then deletes everything in dependency order and checks that
# the mock is empty again.
#
# Usage: KUBECONFIG=<kind cluster with the CRDs from package/crds> \
#          hack/bench/smoke-examples.sh [path/to/provider]
#
# The provider binary defaults to _output/bin/<os>_<arch>/provider (make build).
# Only objects created here are touched: the cluster-scoped ProviderConfig is
# renamed to "smoke-default", and the namespaces crossplane-system and team-a
# are deleted at the end only if this script created them. Never point this
# at a cluster with real workloads: the credentials are fake and every API
# call goes to the mock on 127.0.0.1.
set -euo pipefail

: "${KUBECONFIG:?set KUBECONFIG to a test cluster}"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PROVIDER=${1:-$ROOT/_output/bin/$(go env GOOS)_$(go env GOARCH)/provider}
PORT=${SMOKE_MOCK_PORT:-18999}
METRICS_PORT=${SMOKE_METRICS_PORT:-18183}
TIMEOUT=${SMOKE_TIMEOUT:-600}
K=${KUBECTL:-kubectl}
B=http://127.0.0.1:$PORT
WORK=$(mktemp -d)
PC=smoke-default
MOCK_PID= PROVIDER_PID= CREATED_NS=() FAILED=0

log() { printf '%s %s\n' "$(date +%T)" "$*"; }
fail() { log "FAIL: $*"; FAILED=1; }

[ -x "$PROVIDER" ] || { echo "provider binary not found: $PROVIDER (run make build)" >&2; exit 1; }
if (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null; then
  echo "port $PORT is in use, a mock from an earlier run may still be running" >&2; exit 1
fi
log "context: $($K config current-context), provider: $PROVIDER, mock: $B, work dir: $WORK"

stop() {
  local pid
  for pid in $PROVIDER_PID $MOCK_PID; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
  PROVIDER_PID= MOCK_PID=
  return 0
}
trap 'stop; log "logs in $WORK"' EXIT

# --- render the examples -----------------------------------------------------
# pick FILE KIND...: the documents of FILE whose top-level kind is one of KIND.
pick() {
  local f=$1; shift
  local kinds; kinds=$(IFS='|'; echo "$*")
  awk -v re="(^|\n)kind: ($kinds)\n" 'BEGIN{RS="---\n";ORS="---\n"} $0 ~ re' "$f"
}
fill() {
  sed -e "s#CLUSTER_REST_ENDPOINT#$B#" \
      -e "s#CLUSTER_RBAC_CRN#crn://confluent.cloud/organization=o/environment=e/cloud-cluster=c#" \
      -e "s#\${data.confluent_schema_registry_cluster_id}#lsrc-mock01#" \
      -e "s#\${data.confluent_schema_registry_rest_endpoint}#$B#" \
      -e "s#\${data.confluent_schema_registry_api_key_secret}#smoke-sr-key#" \
      -e "s#^\(  *name:\) default\$#\1 $PC#" "$@"
}
LAYERS=("KafkaACL KafkaTopic Schema" "APIKey RoleBinding" "Cluster ServiceAccount" "Environment")
for scope in cluster namespaced; do
  cat "$ROOT/examples/$scope/getting-started/kafka.yaml" <(echo ---) \
      "$ROOT/examples/$scope/confluent/v1alpha1/schema.yaml" | fill > "$WORK/$scope.yaml"
  for i in "${!LAYERS[@]}"; do
    # shellcheck disable=SC2086
    pick "$WORK/$scope.yaml" ${LAYERS[$i]} > "$WORK/$scope-layer$i.yaml"
  done
done
cat "$WORK/cluster.yaml" <(echo ---) "$WORK/namespaced.yaml" > "$WORK/all.yaml"
EXPECTED=$(grep -c '^kind: ' "$WORK/all.yaml")

# --- set up ------------------------------------------------------------------
python3 -I "$ROOT/hack/bench/mock.py" "$PORT" > "$WORK/mock.log" 2>&1 &
MOCK_PID=$!
for ns in crossplane-system team-a; do
  if ! $K get ns "$ns" >/dev/null 2>&1; then $K create ns "$ns" >/dev/null; CREATED_NS+=("$ns"); fi
done
CREDS='{"cloud_api_key":"SMOKEKEY","cloud_api_secret":"SMOKESECRET","endpoint":"'$B'"}'
secret() { $K -n "$1" create secret generic "$2" "${@:3}" --dry-run=client -o yaml | $K apply -f - >/dev/null; }
secret crossplane-system smoke-creds --from-literal=credentials="$CREDS"
secret team-a confluent-credentials --from-literal=credentials="$CREDS"
for ns in crossplane-system team-a; do
  secret "$ns" smoke-sr-key --from-literal=api_key_id=SRKEY --from-literal=api_key_secret=SRSECRET
done
pick "$ROOT/examples/cluster/providerconfig/providerconfig.yaml" ProviderConfig \
  | sed -e "s/name: default/name: $PC/" -e 's/name: confluent-provider-config/name: smoke-creds/' \
  | $K apply -f - >/dev/null
pick "$ROOT/examples/namespaced/providerconfig/providerconfig.yaml" ProviderConfig | $K apply -f - >/dev/null
$K apply -f "$WORK/all.yaml" >/dev/null

ENABLE_ENDPOINT_OVERRIDE=true "$PROVIDER" --debug --poll 10s --max-reconcile-rate 50 \
  --metrics-bind-address "127.0.0.1:$METRICS_PORT" > "$WORK/provider.log" 2>&1 &
PROVIDER_PID=$!

# --- create ------------------------------------------------------------------
ready() { $K get -f "$WORK/all.yaml" -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True || true; }
wait_for() {  # wait_for SECONDS CMD...: until CMD succeeds
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 5; done
}
t0=$SECONDS
if wait_for "$TIMEOUT" eval '[ "$(ready)" -ge "$EXPECTED" ]'; then
  log "create: $EXPECTED/$EXPECTED Ready after $((SECONDS - t0)) s"
else
  fail "create: only $(ready)/$EXPECTED Ready after $TIMEOUT s"
  $K get -f "$WORK/all.yaml" -o custom-columns=KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name,READY:'.status.conditions[?(@.type=="Ready")].status',SYNCED:'.status.conditions[?(@.type=="Synced")].message' | cut -c1-200
fi
for ns in crossplane-system team-a; do
  keys=$($K -n "$ns" get secret getting-started-admin-kafka-key -o jsonpath='{.data}' 2>/dev/null | grep -o 'api_key_[a-z]*' | sort -u | tr '\n' ' ' || true)
  [ "$keys" = "api_key_id api_key_secret " ] || fail "connection secret in $ns has keys: '$keys'"
done

# --- update ------------------------------------------------------------------
if [ $FAILED = 0 ]; then
  T="$K -n team-a get kafkatopic.confluent.m.crossplane.io orders"
  $K -n team-a patch kafkatopic.confluent.m.crossplane.io orders --type=merge \
    -p '{"spec":{"forProvider":{"partitionsCount":3,"config":{"cleanup.policy":"compact"}}}}' >/dev/null
  topic_updated() { [ "$($T -o jsonpath='{.status.atProvider.partitionsCount}/{.status.atProvider.config.cleanup\.policy}')" = 3/compact ]; }
  t0=$SECONDS
  if wait_for 120 topic_updated; then log "update: topic has 3 partitions and cleanup.policy=compact after $((SECONDS - t0)) s"
  else fail "update: topic is $($T -o jsonpath='{.status.atProvider.partitionsCount}/{.status.atProvider.config.cleanup\.policy}')"; fi

  S="$K -n team-a get schema.confluent.m.crossplane.io orders-value"
  $K -n team-a patch schema.confluent.m.crossplane.io orders-value --type=merge -p '{"spec":{"forProvider":{"schema":"{\"type\": \"record\", \"name\": \"Order\", \"fields\": [{\"name\": \"id\", \"type\": \"string\"}, {\"name\": \"amount\", \"type\": \"double\"}, {\"name\": \"note\", \"type\": [\"null\", \"string\"], \"default\": null}]}"}}}' >/dev/null
  schema_updated() { [ "$($S -o jsonpath='{.status.atProvider.version}')" = 2 ]; }
  t0=$SECONDS
  if wait_for 120 schema_updated; then log "update: schema registered as version 2 after $((SECONDS - t0)) s"
  else fail "update: schema version is $($S -o jsonpath='{.status.atProvider.version}')"; fi
fi

# --- delete ------------------------------------------------------------------
t0=$SECONDS
for i in "${!LAYERS[@]}"; do
  for scope in cluster namespaced; do $K delete -f "$WORK/$scope-layer$i.yaml" --wait=false >/dev/null 2>&1 || true; done
  for scope in cluster namespaced; do
    $K wait --for=delete -f "$WORK/$scope-layer$i.yaml" --timeout=180s >/dev/null 2>&1 || fail "delete: ${LAYERS[$i]} in $scope scope still there"
  done
done
log "delete: done after $((SECONDS - t0)) s"
$K delete providerconfig.confluent.crossplane.io "$PC" --ignore-not-found --wait=false >/dev/null
$K -n team-a delete providerconfig.confluent.m.crossplane.io team-a --ignore-not-found --wait=false >/dev/null
sleep 10

left=$(curl -s "$B/_stats" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["objects"])')
subjects=$(curl -s -u SRKEY:SRSECRET "$B/schemas" | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))')
[ "$left" = 0 ] && [ "$subjects" = 0 ] || fail "mock not empty: objects=$left subjects=$subjects"
other=$(grep -oE 'https?://[A-Za-z0-9.-]+' "$WORK/provider.log" | grep -v '127\.0\.0\.1' | sort -u | tr '\n' ' ' || true)
# A resource that updates on every reconcile is an update loop (a few dozen
# updates per resource is normal for this run, a loop gives thousands).
loops=$(grep 'Updating the external resource' "$WORK/provider.log" \
  | grep -oE '"name": "[^"]*", "namespace": "[^"]*", "gvk": "[^"]*' | sort | uniq -c | awk '$1 > 100' || true)
[ -z "$loops" ] || fail "update loop: $loops"
[ -z "$other" ] || log "note: hosts other than 127.0.0.1 in the provider log: $other"
stop

# --- tear down ---------------------------------------------------------------
$K -n crossplane-system delete secret smoke-creds smoke-sr-key --ignore-not-found >/dev/null
$K -n team-a delete secret confluent-credentials smoke-sr-key --ignore-not-found >/dev/null
for ns in "${CREATED_NS[@]}"; do $K delete ns "$ns" --wait=false >/dev/null; done

if [ $FAILED = 0 ]; then log "PASS"; if [ -n "${SMOKE_KEEP:-}" ]; then log "logs in $WORK"; else rm -rf "$WORK"; fi; trap - EXIT; else log "FAILED, logs in $WORK"; exit 1; fi
