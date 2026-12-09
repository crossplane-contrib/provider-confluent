#!/usr/bin/env bash
# Pod-level test of the provider package against the MOCK (free, never touches the real API).
# The provider runs as a package in a Crossplane cluster, and the mock runs as a pod next to it.
#
#   noterraform   no terraform process and no terraform binary in the provider pod
#   graceperiod   terminationGracePeriodSeconds of the provider pod is larger than the drain timeout
#   drain         `kubectl delete pod` (SIGTERM) during an Environment create: the pod waits for the running create,
#                 the new pod finds exactly ONE environment in the API and the MR is Ready
#   kill          `delete pod --grace-period=0 --force` right after apply: the new pod adopts the interrupted create,
#                 exactly one environment per MR, MR Ready
#
# Prepare the cluster first (kind cluster "podtest", package built and deployed):
#   KUBECONFIG=$HOME/.kube/podtest.yaml KIND_CLUSTER_NAME=podtest make local-deploy
# Usage: KUBECONFIG=$HOME/.kube/podtest.yaml pod-test.sh        Writes results/pod-<time>.md
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
K=${KCTL:-kubectl}; DELAY=${MOCK_CREATE_DELAY:-12}
OUT=$HERE/results/pod-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"; FAILED=0
printf '| Check | Result | Note |\n|---|---|---|\n' > "$OUT"
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
res() { printf '| %s | %s | %s |\n' "$1" "$2" "${3:-}" >> "$OUT"; log "$2  $1 ${3:-}"; [ "$2" != FAIL ] || FAILED=1; }
wait_for() { local t=$1; shift; local end=$((SECONDS + t)); until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done; }
ns=crossplane-system
ppod() { $K -n $ns get pods -l pkg.crossplane.io/provider=provider-confluent --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
envs() { $K -n confluent-mock exec mock -- wget -qO- --header "Authorization: Basic $(printf 'PODKEY:PODSECRET' | base64)" "http://127.0.0.1:8080/org/v2/environments?page_size=100" 2>/dev/null | python3 -c 'import sys,json; print(len(json.load(sys.stdin)["data"]))' 2>/dev/null; }
mr_ready() { [ "$($K get environment.confluent.crossplane.io "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
mr() { printf 'apiVersion: confluent.crossplane.io/v1alpha1\nkind: Environment\nmetadata:\n  name: %s\nspec:\n  forProvider:\n    displayName: %s\n' "$1" "$1" | $K apply -f - >/dev/null; }

# --- mock pod with a slow create, endpoint override for the provider, credentials -------------------------------
log "deploying the mock pod (MOCK_CREATE_DELAY=$DELAY)"
$K create ns confluent-mock --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n confluent-mock create configmap mock-py --from-file=mock.py="$ROOT/hack/bench/mock.py" --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n confluent-mock create configmap mock-fixtures --from-file="$ROOT/hack/bench/fixtures" --dry-run=client -o yaml | $K apply -f - >/dev/null
$K apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: mock, namespace: confluent-mock, labels: {app: mock}}
spec:
  containers:
    - name: mock
      image: python:3.13-alpine
      command: ["python3", "-I", "/mock/mock.py", "8080"]
      env:
        - {name: MOCK_BIND, value: "0.0.0.0"}
        - {name: MOCK_BASE, value: "http://mock.confluent-mock.svc:8080"}
        - {name: MOCK_CREATE_DELAY, value: "$DELAY"}
      ports: [{containerPort: 8080}]
      readinessProbe: {httpGet: {path: /_stats, port: 8080}}
      volumeMounts:
        - {name: py, mountPath: /mock/mock.py, subPath: mock.py}
        - {name: fixtures, mountPath: /mock/fixtures}
  volumes:
    - {name: py, configMap: {name: mock-py}}
    - {name: fixtures, configMap: {name: mock-fixtures}}
---
apiVersion: v1
kind: Service
metadata: {name: mock, namespace: confluent-mock}
spec: {selector: {app: mock}, ports: [{port: 8080, targetPort: 8080}]}
YAML
$K -n confluent-mock wait pod/mock --for=condition=Ready --timeout=180s >/dev/null || { res "mock pod ready" FAIL; exit 1; }

IMG=$($K get deploymentruntimeconfig runtimeconfig-provider-confluent -o jsonpath='{.spec.deploymentTemplate.spec.template.spec.containers[0].image}')
$K apply -f - >/dev/null <<YAML
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata: {name: runtimeconfig-provider-confluent}
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          containers:
            - name: package-runtime
              image: $IMG
              args: ["--debug"]
              env: [{name: ENABLE_ENDPOINT_OVERRIDE, value: "true"}]
YAML
# the example file holds the ProviderConfig AND an example Secret: apply it first, then overwrite the Secret
$K apply -f "$ROOT/examples/cluster/providerconfig/providerconfig.yaml" >/dev/null
$K -n $ns create secret generic confluent-provider-config --from-literal=credentials='{"cloud_api_key":"PODKEY","cloud_api_secret":"PODSECRET","endpoint":"http://mock.confluent-mock.svc:8080"}' --dry-run=client -o yaml | $K apply -f - >/dev/null
sleep 5
provider_ok() { [ -n "$(ppod)" ] && [ "$($K get provider.pkg provider-confluent -o jsonpath='{.status.conditions[?(@.type=="Healthy")].status}')" = True ]; }
wait_for 240 provider_ok && res "provider package Healthy, pod Running with the endpoint override" PASS "pod $(ppod)" || { res "provider Healthy" FAIL; exit 1; }
# Crossplane rolls the pod when the runtime config changes: wait until the one running pod has the override
has_env() { local p; p=$(ppod); [ -n "$p" ] && $K -n $ns get pod "$p" -o jsonpath='{.spec.containers[0].env[*].name}' | grep -q ENABLE_ENDPOINT_OVERRIDE; }
wait_for 240 has_env || { res "provider pod rolled with the endpoint override" FAIL; exit 1; }
sleep 10; P=$(ppod)

# --- noterraform -----------------------------------------------------------------------------------------------
ps=$($K -n $ns exec "$P" -- sh -c 'ps 2>/dev/null; ls /terraform* /usr/bin/terraform /usr/local/bin/terraform 2>&1' 2>&1)
if echo "$ps" | grep -qi 'terraform' && ! echo "$ps" | grep -qi 'no such file'; then res "noterraform: process or binary in the provider pod" FAIL "$(echo "$ps" | grep -i terraform | head -3 | tr '\n' ' ')"
else res "noterraform: no terraform process, no terraform binary in the provider pod" PASS; fi

# --- graceperiod -----------------------------------------------------------------------------------------------
dt=$($K -n $ns get pod "$P" -o jsonpath='{.spec.terminationGracePeriodSeconds}'); dd=$($K -n $ns logs "$P" 2>/dev/null | grep -o 'drain[^"]*[0-9]\+s' | head -1)
[ "${dt:-0}" -gt 25 ] && res "terminationGracePeriodSeconds ($dt) is larger than the drain timeout (25 s)" PASS "$dd" || res "terminationGracePeriodSeconds larger than drain timeout" FAIL "grace=$dt"

# --- drain: graceful pod delete during an Environment create ------------------------------------------------------
n0=$(envs); nb=$n0; log "environments in the mock before: $n0"
mr pod-test-drain; sleep 3
t0=$SECONDS; $K -n $ns delete pod "$P" --wait=true >/dev/null 2>&1; took=$((SECONDS - t0))
log "old pod gone after ${took}s"
wait_for 240 provider_ok; P2=$(ppod)
wait_for 300 mr_ready pod-test-drain && ok=1 || ok=0
n1=$(envs)
[ "$ok" = 1 ] && [ "$((n1 - n0))" = 1 ] && res "drain: graceful pod delete during create, new pod $P2, MR Ready, exactly one environment" PASS "old pod terminated after ${took}s, environments $n0 -> $n1" \
  || res "drain: graceful pod delete during create" FAIL "Ready=$ok environments $n0 -> $n1, terminated after ${took}s"

# --- kill: force delete right after apply -----------------------------------------------------------------------
P=$(ppod); n0=$(envs)
mr pod-test-kill; sleep 1
$K -n $ns delete pod "$P" --grace-period=0 --force >/dev/null 2>&1
wait_for 240 provider_ok
wait_for 300 mr_ready pod-test-kill && ok=1 || ok=0
n1=$(envs)
[ "$ok" = 1 ] && [ "$((n1 - n0))" = 1 ] && res "kill: force delete 1 s after apply, new pod adopts, MR Ready, exactly one environment" PASS "environments $n0 -> $n1" \
  || res "kill: force delete 1 s after apply" FAIL "Ready=$ok environments $n0 -> $n1; $($K get environment.confluent.crossplane.io pod-test-kill -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-250)"

# --- cleanup ----------------------------------------------------------------------------------------------------
$K delete environment.confluent.crossplane.io pod-test-drain pod-test-kill --wait=true --timeout=300s >/dev/null 2>&1
left=$(envs); [ "$left" = "$nb" ] && res "cleanup: both MRs deleted, the mock is back to $nb environments" PASS || res "cleanup" FAIL "environments: $left, expected $nb"
log "table: $OUT"; exit $FAILED
