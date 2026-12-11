#!/usr/bin/env bash
# Soak test of the provider PACKAGE (pod in a kind cluster) against the real Confluent API, namespaced scope.
# THIS COSTS MONEY: one Basic Kafka cluster is billed per hour for the whole run (plus a short tail).
#
#   CLUSTER_PRICE_PER_HOUR=<usd>  required: hourly price of a Basic cluster (0 only for the mock)
#   MAX_COST=<usd>                default 5: refuses to start if the estimate is higher
#   HOURS                         default 12
#   CHURN_MIN                     default 20: minutes between two churn actions
#   SAMPLE_S                      default 60: seconds between two samples
#   HOST_REST_ENDPOINT=<url>      rehearsal against the mock only: how THIS host reaches the Kafka REST endpoint of the cluster
#                                 (the mock runs in the cluster; use a kubectl port-forward). CONFLUENT_ENDPOINT does the same for the Cloud API.
#   CLOUD / REGION                default AWS / us-east-2
#
# Base population: Environment, 4 ServiceAccounts, Basic cluster, RoleBinding, Kafka APIKey, KafkaTopic, KafkaACL.
# Churn, one action every CHURN_MIN minutes, in this order (then again from the start):
#   update all ServiceAccounts | delete and recreate a ServiceAccount | update topic config | graceful pod delete (SIGTERM, drain)
#   | delete and recreate the ACL | kill the pod (--grace-period=0 --force)
# After each action every MR must be Ready and Synced again, and Confluent must hold exactly the expected objects.
# Every SAMPLE_S one JSON line goes to results/soak-real-<ts>.jsonl: the provider's own metrics (goroutines, heap, RSS, fds),
# the pod name and restarts, Ready counts. Every 10th quiet sample the object counts in Confluent are checked. At the end a
# summary with the growth per hour for every pod incarnation is written to results/soak-real-<ts>.md and cleanup.sh runs.
#
# Prepare: kind cluster with the package (KUBECONFIG=$HOME/.kube/soak.yaml KIND_CLUSTER_NAME=soak make local-deploy), then
# setup-credentials.sh with the same KUBECONFIG. Usage: soak.sh   (credentials in the environment, like block2.sh)
set -uo pipefail
trap '' PIPE
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
: "${CLUSTER_PRICE_PER_HOUR:?set CLUSTER_PRICE_PER_HOUR to the hourly price of a Basic cluster; 0 only for the mock}"
HOURS=${HOURS:-12}; CHURN_MIN=${CHURN_MIN:-20}; SAMPLE_S=${SAMPLE_S:-60}
CLOUD=${CLOUD:-AWS}; REGION=${REGION:-us-east-2}; MAX_COST=${MAX_COST:-5}
EST=$(awk -v p="$CLUSTER_PRICE_PER_HOUR" -v h="$HOURS" 'BEGIN{printf "%.2f", p*(h+1)}')
log "estimated cluster cost: $EST USD ($CLUSTER_PRICE_PER_HOUR USD/h x ($HOURS h + 1 h for create and delete))"
awk -v e="$EST" -v m="$MAX_COST" 'BEGIN{exit !(e>m)}' && { echo "estimate above MAX_COST ($MAX_COST USD), refusing" >&2; exit 2; }
TS=$(date +%Y%m%d-%H%M%S); mkdir -p "$HERE/results"
SAMPLES=$HERE/results/soak-real-$TS.jsonl; OUT=$HERE/results/soak-real-$TS.md; FINDINGS=$(mktemp); ACTIONS=$(mktemp)
NS=crossplane-system; FAILED=0; CLEANED=0
find_() { printf '%s\n' "$*" >> "$FINDINGS"; log "FINDING: $*"; FAILED=1; }
nm() { echo "$PREFIX-soak-$1"; }

# --- manifests (namespaced scope) ---------------------------------------------------------------------------
head_of() { printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  namespace: campaign\n  labels: {pc-campaign: "true"}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: campaign}\n' "$1" "$2"; }
mf() { # mf WHAT [ARG...]   (sa INDEX UPDATE | rb CRN | topic REST [RETENTION] | acl REST)
  case $1 in
    env) head_of Environment "$(nm env)"; printf '  forProvider:\n    displayName: %s\n' "$(nm env)" ;;
    sa) head_of ServiceAccount "$(nm sa$2)"; printf '  forProvider:\n    displayName: %s\n    description: soak update %s\n' "$(nm sa$2)" "${3:-0}" ;;
    cluster) head_of Cluster "$(nm cluster)"
      printf '  forProvider:\n    displayName: %s\n    availability: SINGLE_ZONE\n    cloud: %s\n    region: %s\n    basic:\n      - {}\n    environment:\n      - idRef: {name: %s}\n' "$(nm cluster)" "$CLOUD" "$REGION" "$(nm env)" ;;
    rb) head_of RoleBinding "$(nm rb)"; printf '  forProvider:\n    roleName: CloudClusterAdmin\n    crnPattern: %s\n    principalRef: {name: %s}\n' "$2" "$(nm sa0)" ;;
    key) head_of APIKey "$(nm key)"
      printf '  forProvider:\n    displayName: %s\n    owner:\n      - {apiVersion: iam/v2, kind: ServiceAccount, idRef: {name: %s}}\n    managedResource:\n      - apiVersion: cmk/v2\n        kind: Cluster\n        idRef: {name: %s}\n        environment:\n          - idRef: {name: %s}\n' "$(nm key)" "$(nm sa0)" "$(nm cluster)" "$(nm env)"
      printf '  writeConnectionSecretToRef: {name: %s}\n' "$(nm key)" ;;
    topic) head_of KafkaTopic "$(nm topic)"
      printf '  forProvider:\n    topicName: %s\n    partitionsCount: 1\n    config:\n      retention.ms: "%s"\n    kafkaCluster:\n      - idRef: {name: %s}\n    restEndpoint: %s\n    credentials:\n      - keySecretRef: {name: %s, key: api_key_id}\n        secretSecretRef: {name: %s, key: api_key_secret}\n' "$(nm topic)" "${3:-86400000}" "$(nm cluster)" "$2" "$(nm key)" "$(nm key)" ;;
    acl) head_of KafkaACL "$(nm acl)"
      printf '  forProvider:\n    kafkaCluster:\n      - idRef: {name: %s}\n    restEndpoint: %s\n    resourceType: TOPIC\n    resourceName: %s\n    patternType: LITERAL\n    operation: READ\n    permission: ALLOW\n    host: "*"\n    principalRef: {name: %s}\n    credentials:\n      - keySecretRef: {name: %s, key: api_key_id}\n        secretSecretRef: {name: %s, key: api_key_secret}\n' "$(nm cluster)" "$2" "$(nm topic)" "$(nm sa0)" "$(nm key)" "$(nm key)" ;;
  esac; }
kindof() { case $1 in env) echo Environment;; sa*) echo ServiceAccount;; cluster) echo Cluster;; rb) echo RoleBinding;; key) echo APIKey;; topic) echo KafkaTopic;; acl) echo KafkaACL;; esac; }
mrname() { echo "-n campaign $(crds_of "$(kindof "$1")" | grep '\.m\.crossplane\.io$' | head -1)/$(nm "$1")"; }
kget() { $KCTL get $(mrname "$1") -o jsonpath="$2" 2>/dev/null; }
ready() { [ "$(kget "$1" '{.status.conditions[?(@.type=="Ready")].status}')" = True ] && [ "$(kget "$1" '{.status.conditions[?(@.type=="Synced")].status}')" = True ]; }
apply() { local w; for w in "$@"; do mf $w | $KCTL apply -f - >/dev/null; done; }   # word splitting on purpose: "sa 1", "topic REST"
gone() { ! $KCTL get $(mrname "$1") >/dev/null 2>&1; }
ALL="env sa0 sa1 sa2 sa3 cluster rb key topic acl"
all_ready() { local w; for w in $ALL; do ready "$w" || return 1; done; }
not_ready() { local w r=; for w in $ALL; do ready "$w" || r="$r $w"; done; echo "${r# }"; }

# --- Kafka REST and Confluent counts --------------------------------------------------------------------------------
KKEY= KSEC=; REST= CID= ENV_ID=
kapi() { local out code url=${2/$REST/${HOST_REST_ENDPOINT:-$REST}}; out=$(printf 'user = "%s:%s"\n' "$KKEY" "$KSEC" | curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "$url") || return 1
  code=${out##*$'\n'}; out=${out%$'\n'*}; case $code in 2*) printf '%s' "$out";; 404) return 44;; *) return 1;; esac; }
counts() { # "service-accounts topics acls clusters environments" of the soak in Confluent
  local sa tp ac cl ev
  sa=$(list_all /iam/v2/service-accounts | jq -s --arg p "$(nm sa)" 'map(select(.display_name|startswith($p)))|length')
  ev=$(list_all /org/v2/environments | jq -s --arg p "$(nm env)" 'map(select(.display_name|startswith($p)))|length')
  cl=$(list_all "/cmk/v2/clusters?environment=$ENV_ID" | jq -s --arg p "$(nm cluster)" 'map(select(.spec.display_name|startswith($p)))|length')
  tp=$(kapi GET "$REST/kafka/v3/clusters/$CID/topics" | jq --arg p "$(nm topic)" '[.data[]|select(.topic_name==$p)]|length')
  ac=$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$(nm topic)" | jq '.data|length')
  echo "${sa:-?} ${tp:-?} ${ac:-?} ${cl:-?} ${ev:-?}"; }
EXPECT="4 1 1 1 1"
check_counts() { local c; c=$(counts); [ "$c" = "$EXPECT" ] && return 0
  [ "$1" = quiet ] || find_ "$2: counts in Confluent (service accounts, topics, ACLs, clusters, environments) are '$c', expected '$EXPECT'"; return 1; }

# --- provider pod and metrics ---------------------------------------------------------------------------------------
ppod() { $KCTL -n $NS get pods -l pkg.crossplane.io/provider=provider-confluent --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
sample() { # sample TAG: metrics through the API server pod proxy (no port-forward process to babysit)
  local p m rs g h r f total=0 ok=0 w; p=$(ppod)
  [ -n "$p" ] || { printf '{"t":%s,"tag":"%s","pod":null}\n' "$(date +%s)" "$1" >> "$SAMPLES"; return; }
  m=$($KCTL get --raw "/api/v1/namespaces/$NS/pods/$p:8080/proxy/metrics" 2>/dev/null)
  rs=$($KCTL -n $NS get pod "$p" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null)
  g=$(awk '$1=="go_goroutines"{print $2}' <<<"$m"); h=$(awk '$1=="go_memstats_heap_alloc_bytes"{printf "%d",$2}' <<<"$m")
  r=$(awk '$1=="process_resident_memory_bytes"{printf "%d",$2}' <<<"$m"); f=$(awk '$1=="process_open_fds"{printf "%d",$2}' <<<"$m")
  for w in $ALL; do total=$((total+1)); ready "$w" && ok=$((ok+1)); done
  printf '{"t":%s,"tag":"%s","pod":"%s","restarts":%s,"goroutines":%s,"heap":%s,"rss":%s,"fds":%s,"ready":%s,"total":%s}\n' \
    "$(date +%s)" "$1" "$p" "${rs:-0}" "${g:-null}" "${h:-null}" "${r:-null}" "${f:-null}" "$ok" "$total" >> "$SAMPLES"; }

# --- end: summary and cleanup ----------------------------------------------------------------------------------------
summary() {
  { echo "# Soak test against the real API, namespaced scope, $(date -d "@$START" '+%F %T') to $(date '+%F %T')"; echo
    echo "Provider pod in kind, ${HOURS} h planned, churn every ${CHURN_MIN} min, sample every ${SAMPLE_S} s. Samples: \`$(basename "$SAMPLES")\`."; echo
    echo "## Growth per pod incarnation (least squares, first 10% of the samples skipped)"; echo
    python3 -I - "$SAMPLES" <<'PY'
import json, sys, collections
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
by = collections.OrderedDict()
for r in rows:
    if r.get("pod"): by.setdefault(r["pod"], []).append(r)
def slope(xs, ys):
    n = len(xs); mx = sum(xs)/n; my = sum(ys)/n
    d = sum((x-mx)**2 for x in xs)
    return sum((x-mx)*(y-my) for x, y in zip(xs, ys))/d if d else 0.0
print("| pod | samples | hours | goroutines/h | heap MiB/h | RSS MiB/h | fds/h | RSS first-last MiB |\n|---|---|---|---|---|---|---|---|")
for p, rs in by.items():
    rs = [r for r in rs if None not in (r["goroutines"], r["rss"], r["heap"], r["fds"])]
    if len(rs) < 10: print(f"| {p} | {len(rs)} | short | too few samples | | | | |"); continue
    rs = rs[len(rs)//10:]; t = [(r["t"]-rs[0]["t"])/3600 for r in rs]
    f = lambda k, s=1: slope(t, [r[k]/s for r in rs])
    print(f"| {p} | {len(rs)} | {t[-1]:.1f} | {f('goroutines'):.1f} | {f('heap',2**20):.2f} | {f('rss',2**20):.2f} | {f('fds'):.2f} | {rs[0]['rss']/2**20:.0f} -> {rs[-1]['rss']/2**20:.0f} |")
bad = [r for r in rows if r.get("pod") and r["ready"] != r["total"]]
print(f"\nSamples with a resource not Ready: {len(bad)} of {len(rows)} (churn actions cause some).")
PY
    echo; echo "## Findings"; echo; if [ -s "$FINDINGS" ]; then sed 's/^/- /' "$FINDINGS"; else echo "none"; fi
    echo; echo "## Actions"; echo; sed 's/^/- /' "$ACTIONS"; } > "$OUT"
  log "summary: $OUT"; }
finish() { [ $CLEANED = 1 ] && return; CLEANED=1; log "=== cleanup ==="
  "$HERE/cleanup.sh" || find_ "cleanup.sh found orphans or leftovers: DELETE THE CLUSTER IN THE CONSOLE IF IT IS STILL THERE"
  summary; [ $FAILED = 0 ] && log "SOAK: NO FINDINGS" || log "SOAK: FINDINGS, see $OUT"; }
trap 'finish; exit $FAILED' EXIT; trap 'exit 130' INT TERM
START=$(date +%s)

# --- base population ------------------------------------------------------------------------------------------------
$KCTL get ns campaign >/dev/null 2>&1 || { echo "run setup-credentials.sh first" >&2; exit 1; }
[ -n "$(ppod)" ] || { echo "no running provider pod in $NS" >&2; exit 1; }
log "creating the base population"
apply env "sa 0" "sa 1" "sa 2" "sa 3" cluster
wait_for 600 eval 'ready env && ready sa0' || find_ "environment or service account not Ready after 600 s"
wait_for 1800 ready cluster || { find_ "cluster not Ready after 1800 s"; exit 1; }
ENV_ID=$(kget env '{.metadata.annotations.crossplane\.io/external-name}'); CID=$(kget cluster '{.metadata.annotations.crossplane\.io/external-name}')
REST=$(kget cluster '{.status.atProvider.restEndpoint}'); CRN=$(kget cluster '{.status.atProvider.rbacCrn}')
[ -n "$ENV_ID" ] && [ -n "$CID" ] && [ -n "$REST" ] && [ -n "$CRN" ] || { find_ "id, restEndpoint or rbacCrn missing"; exit 1; }
apply "rb $CRN" key
wait_for 600 eval 'ready rb && ready key' || { find_ "role binding or API key not Ready"; exit 1; }
KKEY=$($KCTL -n campaign get secret "$(nm key)" -o jsonpath='{.data.api_key_id}' | base64 -d); KSEC=$($KCTL -n campaign get secret "$(nm key)" -o jsonpath='{.data.api_key_secret}' | base64 -d)
apply "topic $REST" "acl $REST"
wait_for 600 all_ready || { find_ "not Ready after the base population: $(not_ready)"; exit 1; }
sleep 20; check_counts base base
log "base population is up (cluster $CID); soak runs for $HOURS h"; echo "base population Ready at $(date +%T)" >> "$ACTIONS"

# --- main loop ------------------------------------------------------------------------------------------------------
END=$((START + $(awk -v h="$HOURS" 'BEGIN{printf "%d", h*3600}')))
NEXT=$((SECONDS + CHURN_MIN*60)); ROUND=0; N=0; BADRUN=0
churn() { # churn ROUND
  local a=$(( $1 % 6 )) tag t0=$SECONDS i want
  case $a in
    0) tag="update all service accounts"; for i in 0 1 2 3; do mf sa $i "$1" | $KCTL apply -f - >/dev/null; done ;;
    1) tag="delete and recreate a service account"; $KCTL delete $(mrname sa3) --wait=false >/dev/null 2>&1
       wait_for 600 gone sa3 || find_ "round $1: sa3 still there 600 s after delete"; apply "sa 3" ;;
    2) tag="update topic config"; want=$((86400000 + $1)); $KCTL patch $(mrname topic) --type=merge -p "{\"spec\":{\"forProvider\":{\"config\":{\"retention.ms\":\"$want\"}}}}" >/dev/null
       applied() { [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$(nm topic)/configs/retention.ms" | jq -r .value)" = "$want" ]; }
       wait_for 300 applied || find_ "round $1: topic config not applied in Kafka" ;;
    3) tag="graceful pod delete (SIGTERM, drain)"; $KCTL -n $NS delete pod "$(ppod)" --wait=false >/dev/null 2>&1 ;;
    4) tag="delete and recreate the ACL"; $KCTL delete $(mrname acl) --wait=false >/dev/null 2>&1
       wait_for 600 gone acl || find_ "round $1: ACL still there 600 s after delete"; apply "acl $REST" ;;
    5) tag="kill the pod (--grace-period=0 --force)"; $KCTL -n $NS delete pod "$(ppod)" --grace-period=0 --force >/dev/null 2>&1 ;;
  esac
  echo "$(date +%T) round $1: $tag" >> "$ACTIONS"; log "round $1: $tag"
  sleep 20
  if wait_for 900 all_ready; then log "round $1: all Ready again after $((SECONDS - t0)) s"; else find_ "round $1 ($tag): not Ready 900 s later: $(not_ready)"; fi
  sleep 20; check_counts quiet x || { sleep 60; check_counts loud "round $1 ($tag)"; }
}
while [ "$(date +%s)" -lt $END ]; do
  N=$((N+1)); sample tick
  if [ "$SECONDS" -ge "$NEXT" ]; then churn $ROUND; ROUND=$((ROUND+1)); NEXT=$((SECONDS + CHURN_MIN*60)); sample after-churn
  else # quiet time: everything must stay Ready
    if all_ready; then BADRUN=0; else BADRUN=$((BADRUN+1)); [ $BADRUN = 5 ] && find_ "quiet period: not Ready for 5 samples in a row: $(not_ready)"; fi
    [ $((N % 10)) = 0 ] && check_counts loud periodic
  fi
  sleep "$SAMPLE_S"
done
log "time is up after $ROUND churn rounds"; sample end
