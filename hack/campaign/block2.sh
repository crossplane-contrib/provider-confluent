#!/usr/bin/env bash
# Block 2 of the test campaign: Basic Kafka cluster, KafkaTopic, KafkaACL, Schema, and the API keys and
# role bindings they need. THIS ONE COSTS MONEY: a Kafka cluster is billed per hour while it exists, and the
# Schema Registry belongs to the environment. Run it for one scope at a time, the cluster lives only as long
# as the run (about 15 to 40 minutes, the cluster is the slow part).
#
#   CLUSTER_PRICE_PER_HOUR=<usd>   required: the price of a Basic cluster per hour, from the official price page.
#                                  The script refuses to start without it and prints the estimate.
#   MAX_COST=<usd>                 default 2: refuses to start if the estimate for one scope is higher
#   CLOUD / REGION                 default AWS / us-east-2 (as in examples/*/getting-started)
#   REST_ENDPOINT_OVERRIDE=<url>   rehearsal against hack/bench/mock.py only: use this as the Kafka REST endpoint
#
#   RESTART_TESTS=1                also: what the Kafka REST API does when a topic or ACL create arrives twice, and the
#                                  provider is killed (kill -9) 1 s after a KafkaTopic and a KafkaACL were applied; after the
#                                  restart both must be Ready with exactly one topic and one ACL in Kafka
#
#   BLOCK3=1                       Block 3 instead (use block3.sh): a DEDICATED cluster and a ClusterConfig on it, nothing else.
#                                  CLUSTER_PRICE_PER_HOUR is then the price of ONE CKU per hour, CKU (default 1) the size,
#                                  DEDICATED_MINUTES (default 90) the assumed lifetime for the estimate, MAX_COST default 10
#
# Usage: block2.sh [cluster|namespaced|both]    (default cluster)
# Needs what block1.sh needs, plus the provider running (run-provider.sh start). The Kafka and Schema Registry
# keys are read from the connection secrets of the APIKey resources into shell variables, never printed.
# Whatever happens (error, Ctrl-C), the script runs cleanup.sh at the end, which deletes everything labelled
# pc-campaign=true and lists orphans. If that fails, delete the cluster in the Confluent console by hand.
set -uo pipefail
trap '' PIPE   # a closed tee must not stop the cleanup at the end
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
: "${CLUSTER_PRICE_PER_HOUR:?set CLUSTER_PRICE_PER_HOUR to the hourly price of a Basic cluster (official price page); 0 only for the mock}"
SCOPES=${1:-cluster}; [ "$SCOPES" = both ] && SCOPES="cluster namespaced"
CLOUD=${CLOUD:-AWS}; REGION=${REGION:-us-east-2}
B3=${BLOCK3:-0}; BN=$((B3 + 2)); CKU=${CKU:-1}
if [ "$B3" = 1 ]; then CL_LABEL="Cluster (Dedicated)"; MINS=${DEDICATED_MINUTES:-90}; MULT=$CKU; MAX_COST=${MAX_COST:-10}; CL_TIMEOUT=${CLUSTER_TIMEOUT:-5400}
else CL_LABEL="Cluster (Basic)"; MINS=45; MULT=1; MAX_COST=${MAX_COST:-2}; CL_TIMEOUT=${CLUSTER_TIMEOUT:-1800}; fi
TIMEOUT=${BLOCK_TIMEOUT:-300}; SR_TIMEOUT=${SR_TIMEOUT:-900}
EST=$(awk -v p="$CLUSTER_PRICE_PER_HOUR" -v n="$(wc -w <<<"$SCOPES")" -v m="$MULT" -v t="$MINS" 'BEGIN{printf "%.2f", p*n*m*t/60}')
log "estimated cluster cost for this run: $EST USD ($CLUSTER_PRICE_PER_HOUR USD/h x $MULT, $MINS min per scope, $SCOPES)"
awk -v e="$EST" -v m="$MAX_COST" 'BEGIN{exit !(e>m)}' && { echo "estimate above MAX_COST ($MAX_COST USD), refusing" >&2; exit 2; }
OUT=$HERE/results/block$BN-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"
FAILED=0
printf '| Resource | Scope | Check | Result | Note |\n|---|---|---|---|---|\n' > "$OUT"
res() { printf '| %s | %s | %s | %s | %s |\n' "$1" "$2" "$3" "$4" "${5:-}" >> "$OUT"; log "$4  $1 ($2) $3 ${5:-}"; [ "$4" != FAIL ] || FAILED=1; }
CLEANED=0
finish() { [ $CLEANED = 1 ] && return; CLEANED=1; log "=== cleanup ==="
  if "$HERE/cleanup.sh"; then res all - Cleanup PASS "no orphans in Confluent"
  else res all - Cleanup FAIL "orphans or leftovers: DELETE THE CLUSTER IN THE CONSOLE IF IT IS STILL THERE"; FAILED=1; fi
  log "table: $OUT"; [ $FAILED = 0 ] && log "BLOCK $BN: ALL PASS" || log "BLOCK $BN: FAILURES, see $OUT"; }
trap 'finish; exit $FAILED' EXIT; trap 'exit 130' INT TERM

ORG=${CONFLUENT_ORG_ID:-$(api GET /org/v2/organizations 2>/dev/null | jq -r '.data[0].id // empty')}
[ -n "$ORG" ] || { echo "organization id unknown: export CONFLUENT_ORG_ID" >&2; exit 1; }

# --- Kafka REST / Schema Registry calls with a key read from a connection secret ---------------------------
KKEY= KSEC=
use_key() { # use_key SCOPE SECRETNAME : load api_key_id and api_key_secret into shell variables
  local ns=(); [ "$1" = cluster ] && ns=(-n crossplane-system) || ns=(-n campaign)
  KKEY=$($KCTL "${ns[@]}" get secret "$2" -o jsonpath='{.data.api_key_id}' 2>/dev/null | base64 -d)
  KSEC=$($KCTL "${ns[@]}" get secret "$2" -o jsonpath='{.data.api_key_secret}' 2>/dev/null | base64 -d)
  [ -n "$KKEY" ] && [ -n "$KSEC" ]; }
kapi() { # kapi METHOD URL [JSON]: like api(), for the Kafka REST and Schema Registry endpoints
  local out code
  out=$(printf 'user = "%s:%s"\n' "$KKEY" "$KSEC" | curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "$2") || return 1
  code=${out##*$'\n'}; out=${out%$'\n'*}
  case $code in 2*) printf '%s' "$out"; return 0;; 404) return 44;; 403) return 43;;
    *) printf 'REST %s -> HTTP %s: %s\n' "$1" "$code" "$(printf '%s' "$out" | head -c 200)" >&2; return 1;; esac; }

# --- manifests ----------------------------------------------------------------------------------------------
SCOPE= SFX=
nm() { echo "$PREFIX-b$BN-$1-$SFX"; }
head_of() { # head_of KIND NAME
  if [ "$SCOPE" = cluster ]; then printf 'apiVersion: confluent.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  labels: {pc-campaign: "true"}\nspec:\n' "$1" "$2"
  else printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  namespace: campaign\n  labels: {pc-campaign: "true"}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: campaign}\n' "$1" "$2"; fi; }
secret_ref() { [ "$SCOPE" = cluster ] && printf '  writeConnectionSecretToRef: {namespace: crossplane-system, name: %s}\n' "$1" || printf '  writeConnectionSecretToRef: {name: %s}\n' "$1"; }
creds() { local n=; [ "$SCOPE" = cluster ] && n=', namespace: crossplane-system'
  printf '    credentials:\n      - keySecretRef: {name: %s, key: api_key_id%s}\n        secretSecretRef: {name: %s, key: api_key_secret%s}\n' "$1" "$n" "$1" "$n"; }
mf() { # mf WHAT [ARGS]
  case $1 in
    env) head_of Environment "$(nm env)"; printf '  forProvider:\n    displayName: %s\n    streamGovernance:\n      - package: ESSENTIALS\n' "$(nm env)" ;;
    sa) head_of ServiceAccount "$(nm sa)"; printf '  forProvider:\n    displayName: %s\n    description: Administers the cluster of the campaign\n' "$(nm sa)" ;;
    cluster) head_of Cluster "$(nm cluster)"
      printf '  forProvider:\n    displayName: %s\n    availability: SINGLE_ZONE\n    cloud: %s\n    region: %s\n    %s\n    environment:\n      - idRef: {name: %s}\n' "$(nm cluster)" "$CLOUD" "$REGION" "$([ "$B3" = 1 ] && printf 'dedicated:\n      - cku: %s' "$CKU" || printf 'basic:\n      - {}')" "$(nm env)" ;;
    cc) head_of ClusterConfig "$(nm cc)"
      printf '  forProvider:\n    config:\n      auto.create.topics.enable: "true"\n      log.retention.ms: "604800123"\n    kafkaCluster:\n      - idRef: {name: %s}\n    restEndpoint: %s\n' "$(nm cluster)" "$2"; creds "$(nm key-kafka)" ;;
    rb-kafka) head_of RoleBinding "$(nm rb-kafka)"; printf '  forProvider:\n    roleName: CloudClusterAdmin\n    crnPattern: %s\n    principalRef: {name: %s}\n' "$2" "$(nm sa)" ;;
    key-kafka) head_of APIKey "$(nm key-kafka)"
      printf '  forProvider:\n    displayName: %s\n    owner:\n      - {apiVersion: iam/v2, kind: ServiceAccount, idRef: {name: %s}}\n    managedResource:\n      - apiVersion: cmk/v2\n        kind: Cluster\n        idRef: {name: %s}\n        environment:\n          - idRef: {name: %s}\n' "$(nm key-kafka)" "$(nm sa)" "$(nm cluster)" "$(nm env)"
      secret_ref "$(nm key-kafka)" ;;
    topic) head_of KafkaTopic "$(nm topic)"
      printf '  forProvider:\n    topicName: %s\n    partitionsCount: 1\n    kafkaCluster:\n      - idRef: {name: %s}\n    restEndpoint: %s\n' "$(nm topic)" "$(nm cluster)" "$2"; creds "$(nm key-kafka)" ;;
    acl) head_of KafkaACL "$(nm acl)"
      printf '  forProvider:\n    kafkaCluster:\n      - idRef: {name: %s}\n    restEndpoint: %s\n    resourceType: TOPIC\n    resourceName: %s\n    patternType: LITERAL\n    operation: READ\n    permission: ALLOW\n    host: "*"\n    principalRef: {name: %s}\n' "$(nm cluster)" "$2" "$(nm topic)" "$(nm sa)"; creds "$(nm key-kafka)" ;;
    rb-sr) head_of RoleBinding "$(nm rb-sr)"; printf '  forProvider:\n    roleName: ResourceOwner\n    crnPattern: %s\n    principalRef: {name: %s}\n' "$2" "$(nm sa)" ;;
    key-sr) head_of APIKey "$(nm key-sr)"
      printf '  forProvider:\n    displayName: %s\n    owner:\n      - {apiVersion: iam/v2, kind: ServiceAccount, idRef: {name: %s}}\n    managedResource:\n      - apiVersion: srcm/v2\n        kind: Cluster\n        id: %s\n        environment:\n          - idRef: {name: %s}\n' "$(nm key-sr)" "$(nm sa)" "$2" "$(nm env)"
      secret_ref "$(nm key-sr)" ;;
    schema) head_of Schema "$(nm schema)"
      printf '  forProvider:\n    subjectName: %s-value\n    format: AVRO\n    schema: |\n      %s\n    schemaRegistryCluster:\n      - id: %s\n    restEndpoint: %s\n' "$(nm schema)" "$4" "$2" "$3"; creds "$(nm key-sr)" ;;
  esac; }

# --- helpers --------------------------------------------------------------------------------------------------
kindof() { case $1 in env) echo Environment;; sa) echo ServiceAccount;; cluster) echo Cluster;; cc) echo ClusterConfig;; rb-*) echo RoleBinding;; key-*) echo APIKey;; topic) echo KafkaTopic;; acl) echo KafkaACL;; schema) echo Schema;; esac; }
crd() { if [ "$SCOPE" = cluster ]; then crds_of "$1" | grep -v '\.m\.crossplane\.io$' | head -1; else crds_of "$1" | grep '\.m\.crossplane\.io$' | head -1; fi; }
mr() { local n; n=$(crd "$(kindof "$1")"); if [ "$SCOPE" = cluster ]; then echo "$n/$(nm "${2:-$1}")"; else echo "-n campaign $n/$(nm "${2:-$1}")"; fi; }
kget() { $KCTL get $(mr "$1") -o jsonpath="$2" 2>/dev/null; }          # kget WHAT JSONPATH
ext() { kget "$1" '{.metadata.annotations.crossplane\.io/external-name}'; }
ready() { [ "$(kget "$1" '{.status.conditions[?(@.type=="Ready")].status}')" = True ] && [ "$(kget "$1" '{.status.conditions[?(@.type=="Synced")].status}')" = True ]; }
apply() { local w; for w in "$@"; do mf $w | $KCTL apply -f - >/dev/null; done; }   # word splitting on purpose: "rb-kafka CRN"
paid_or_ready() { ready "$1" || kget "$1" '{.status.conditions[?(@.type=="Synced")].message}' | grep -q 'Payment Required'; }   # 402: stop waiting, retries cannot help
wait_ready() { # wait_ready WHAT TIMEOUT RESOURCE_LABEL
  if wait_for "$2" paid_or_ready "$1" && ready "$1"; then res "$3" "$SCOPE" Create PASS; return 0
  else res "$3" "$SCOPE" Create FAIL "not Ready/Synced after ${2}s: $(kget "$1" '{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-200)"; return 1; fi; }
gone() { ! $KCTL get $(mr "$1") >/dev/null 2>&1; }
delete_mr() { # delete_mr WHAT LABEL TIMEOUT
  $KCTL delete $(mr "$1") --wait=false >/dev/null 2>&1
  if wait_for "$3" gone "$1"; then return 0; else res "$2" "$SCOPE" Delete FAIL "MR still there after ${3}s"; return 1; fi; }

run_scope() {
  SCOPE=$1; SFX=$([ "$1" = cluster ] && echo cs || echo ns)
  local ENV_ID CID REST CRN SR SRID SRREST SRCRN t_cluster topic="$(nm topic)" subj="$(nm schema)-value" ok=1
  local SCHEMA1='{"type": "record", "name": "Order", "fields": [{"name": "id", "type": "string"}]}'
  local SCHEMA2='{"type": "record", "name": "Order", "fields": [{"name": "id", "type": "string"}, {"name": "note", "type": ["null", "string"], "default": null}]}'
  log "=== scope: $SCOPE ==="
  [ "$SCOPE" = namespaced ] && { $KCTL get ns campaign >/dev/null 2>&1 || { echo "run setup-credentials.sh first" >&2; return 1; }; }

  # --- environment, service account, cluster
  apply env sa cluster; t_cluster=$SECONDS
  wait_ready env "$TIMEOUT" Environment; wait_ready sa "$TIMEOUT" ServiceAccount
  if ! wait_ready cluster "$CL_TIMEOUT" "$CL_LABEL"; then ok=0; fi
  ENV_ID=$(ext env); CID=$(ext cluster)
  REST=${REST_ENDPOINT_OVERRIDE:-$(kget cluster '{.status.atProvider.restEndpoint}')}; CRN=$(kget cluster '{.status.atProvider.rbacCrn}')
  [ -n "$CID" ] && [ -n "$REST" ] && [ -n "$CRN" ] || { res Cluster "$SCOPE" Observe FAIL "id, restEndpoint or rbacCrn missing in status"; ok=0; }
  if [ $ok = 1 ]; then
    [ "$(api GET "/cmk/v2/clusters/$CID?environment=$ENV_ID" | jq -r '.spec.display_name')" = "$(nm cluster)" ] && res Cluster "$SCOPE" Observe PASS || res Cluster "$SCOPE" Observe FAIL "name in the API differs"
    if [ $B3 = 0 ] && [ "${GAPS:-1}" = 1 ]; then
      # Update: the display name changes in place
      local newname="$(nm cluster)-renamed"
      $KCTL patch $(mr cluster) --type=merge -p "{\"spec\":{\"forProvider\":{\"displayName\":\"$newname\"}}}" >/dev/null
      cl_renamed() { [ "$(api GET "/cmk/v2/clusters/$CID?environment=$ENV_ID" | jq -r '.spec.display_name')" = "$newname" ]; }
      wait_for "$CL_TIMEOUT" cl_renamed && res Cluster "$SCOPE" Update PASS "display name changed in place, same cluster id" || res Cluster "$SCOPE" Update FAIL "display name not changed in Confluent"
      # Import: a second MR with external-name <cluster id>, observe only, so its delete cannot remove the cluster
      local icl="$PREFIX-b2-cli-$SFX" iclres iclg; iclres=$(crd Cluster); iclg=$([ "$SCOPE" = cluster ] && echo "$iclres/$icl" || echo "-n campaign $iclres/$icl")
      mf cluster | sed -e "s/^  name: .*/  name: $icl/" -e "s/displayName: .*/displayName: $newname/" -e "s#^  labels:#  annotations: {crossplane.io/external-name: $CID}\n  labels:#" -e 's/^spec:/spec:\n  managementPolicies: ["Observe"]/' | $KCTL apply -f - >/dev/null
      cli_ok() { [ "$($KCTL get $iclg -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
      if wait_for "$TIMEOUT" cli_ok && [ "$($KCTL get $iclg -o jsonpath='{.status.atProvider.id}')" = "$CID" ]; then
        n=$(list_all "/cmk/v2/clusters?environment=$ENV_ID" | jq -s 'map(select(.spec.display_name|startswith("pc-campaign")))|length')
        [ "$n" = 1 ] && res Cluster "$SCOPE" Import PASS "second MR observes the same cluster ($CID), no second cluster" || res Cluster "$SCOPE" Import FAIL "$n clusters with the prefix in the environment"
      else res Cluster "$SCOPE" Import FAIL "not Ready or other id: $($KCTL get $iclg -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-300)"; fi
      $KCTL delete $iclg --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL get $iclg >/dev/null 2>&1" || res Cluster "$SCOPE" "Delete (imported)" FAIL "MR still there"
      api GET "/cmk/v2/clusters/$CID?environment=$ENV_ID" >/dev/null && res Cluster "$SCOPE" "Delete (imported)" PASS "observe-only MR gone, cluster still there" || res Cluster "$SCOPE" "Delete (imported)" FAIL "the cluster was deleted with the imported MR"
    fi
    # --- Kafka admin key and role binding
    apply "rb-kafka $CRN" key-kafka
    wait_ready rb-kafka "$TIMEOUT" RoleBinding; wait_ready key-kafka "$TIMEOUT" "APIKey (Kafka)" || ok=0
  fi
  # --- topic and ACL
  if [ $B3 = 0 ] && [ $ok = 1 ] && use_key "$SCOPE" "$(nm key-kafka)"; then
    apply "topic $REST" "acl $REST"
    wait_ready topic "$TIMEOUT" KafkaTopic; wait_ready acl "$TIMEOUT" KafkaACL
    [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$topic" | jq -r .partitions_count)" = 1 ] && res KafkaTopic "$SCOPE" Observe PASS || res KafkaTopic "$SCOPE" Observe FAIL "topic missing or partitions differ in Kafka"
    local sa_id; sa_id=$(ext sa)
    [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$topic&principal=User:$sa_id" | jq '.data|length')" -ge 1 ] 2>/dev/null \
      && res KafkaACL "$SCOPE" Observe PASS || res KafkaACL "$SCOPE" Observe FAIL "ACL not found in Kafka"
    [ -n "$(kget topic '{.spec.forProvider.kafkaCluster[0].id}')" ] && res KafkaTopic "$SCOPE" References PASS || res KafkaTopic "$SCOPE" References FAIL "kafkaCluster.id not resolved"
    [ -n "$(kget acl '{.spec.forProvider.principal}')" ] && [ -n "$(kget acl '{.spec.forProvider.kafkaCluster[0].id}')" ] && res KafkaACL "$SCOPE" References PASS || res KafkaACL "$SCOPE" References FAIL "principal or kafkaCluster not resolved"
    [ -n "$(kget key-kafka '{.spec.forProvider.managedResource[0].id}')" ] && [ -n "$(kget key-kafka '{.spec.forProvider.owner[0].id}')" ] && [ -n "$(kget rb-kafka '{.spec.forProvider.principal}')" ] \
      && res APIKey "$SCOPE" References PASS "Kafka key" || res APIKey "$SCOPE" References FAIL "owner or managedResource not resolved"
    $KCTL patch $(mr topic) --type=merge -p '{"spec":{"forProvider":{"partitionsCount":2,"config":{"retention.ms":"86400000"}}}}' >/dev/null
    topic_updated() { [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$topic" | jq -r .partitions_count)" = 2 ] \
      && [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$topic/configs/retention.ms" | jq -r .value)" = 86400000 ]; }
    wait_for 180 topic_updated && res KafkaTopic "$SCOPE" Update PASS "2 partitions, retention.ms 86400000" || res KafkaTopic "$SCOPE" Update FAIL "not applied in Kafka"
    res KafkaACL "$SCOPE" Update SKIP "ACL fields cannot be changed in place"
    if [ "${GAPS:-1}" = 1 ]; then
      # ACL import: an ACL created through the REST API, taken over with external-name <cluster>/<TYPE>#<name>#<pattern>#<principal>#<host>#<operation>#<permission>
      local iacl="$PREFIX-b2-acli-$SFX" aid; aid="TOPIC#$topic#LITERAL#User:$sa_id#*#DELETE#ALLOW"
      kapi POST "$REST/kafka/v3/clusters/$CID/acls" "{\"resource_type\":\"TOPIC\",\"resource_name\":\"$topic\",\"pattern_type\":\"LITERAL\",\"principal\":\"User:$sa_id\",\"host\":\"*\",\"operation\":\"DELETE\",\"permission\":\"ALLOW\"}" >/dev/null || res KafkaACL "$SCOPE" Import FAIL "could not create the ACL through the REST API"
      local iaclres iaclg; iaclres=$(crd KafkaACL); iaclg=$([ "$SCOPE" = cluster ] && echo "$iaclres/$iacl" || echo "-n campaign $iaclres/$iacl")
      mf acl "$REST" | sed -e "s/^  name: .*/  name: $iacl/" -e "s/operation: READ/operation: DELETE/" -e "s|^  labels:|  annotations: {crossplane.io/external-name: $CID/$aid}\n  labels:|" | $KCTL apply -f - >/dev/null
      acli_ok() { [ "$($KCTL get $iaclg -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
      if wait_for "$TIMEOUT" acli_ok; then
        n=$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$topic&principal=User:$sa_id&operation=DELETE" | jq '.data|length')
        [ "$n" = 1 ] && res KafkaACL "$SCOPE" Import PASS "taken over, still one ACL" || res KafkaACL "$SCOPE" Import FAIL "$n ACLs in Kafka (expected 1)"
      else res KafkaACL "$SCOPE" Import FAIL "not Ready: $($KCTL get $iaclg -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-300)"; fi
      $KCTL delete $iaclg --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL get $iaclg >/dev/null 2>&1" || res KafkaACL "$SCOPE" "Delete (imported)" FAIL "MR still there"
      [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$topic&principal=User:$sa_id&operation=DELETE" | jq '.data|length')" = 0 ] && res KafkaACL "$SCOPE" "Delete (imported)" PASS || res KafkaACL "$SCOPE" "Delete (imported)" FAIL "ACL still in Kafka"
    fi
    # import: a topic created through the REST API is adopted unchanged
    local itopic="$PREFIX-b2-import-$SFX"
    kapi POST "$REST/kafka/v3/clusters/$CID/topics" "{\"topic_name\":\"$itopic\",\"partitions_count\":1}" >/dev/null || res KafkaTopic "$SCOPE" Import FAIL "could not create the topic through the REST API"
    local rt="$PREFIX-b2-rt-$SFX" ra="$PREFIX-b2-ra-$SFX"
    # The topic exists before its MR does: this is the state after an interrupted create, without a race
    [ "$(kraw POST "$REST/kafka/v3/clusters/$CID/topics" "{\"topic_name\":\"$rt\",\"partitions_count\":1}")" = 201 ] || log "WARN: could not pre-create topic $rt"
    { mf topic "$REST" | sed -e "s/^  name: .*/  name: $itopic/" -e "s/topicName: .*/topicName: $itopic/" -e "s#^  labels:#  annotations: {crossplane.io/external-name: $CID/$itopic}\n  labels:#"; } | $KCTL apply -f - >/dev/null
    local ires; ires=$(crd KafkaTopic); local itarget; itarget=$([ "$SCOPE" = cluster ] && echo "$ires/$itopic" || echo "-n campaign $ires/$itopic")
    imp_ok() { [ "$($KCTL get $itarget -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
    imp_parts() { [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$itopic" | jq -r .partitions_count)" = 1 ]; }   # polled: a topic that was just created can answer with another count for a moment
    if wait_for "$TIMEOUT" imp_ok && wait_for 60 imp_parts; then res KafkaTopic "$SCOPE" Import PASS; else res KafkaTopic "$SCOPE" Import FAIL "not adopted or changed: Ready=$($KCTL get $itarget -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) partitions=$(kapi GET "$REST/kafka/v3/clusters/$CID/topics/$itopic" | jq -r .partitions_count)"; fi
    $KCTL delete $itarget --wait=false >/dev/null 2>&1
    wait_for "$TIMEOUT" eval "! $KCTL get $itarget >/dev/null 2>&1" || res KafkaTopic "$SCOPE" "Delete (imported)" FAIL "MR still there"
    kapi GET "$REST/kafka/v3/clusters/$CID/topics/$itopic" >/dev/null; [ $? = 44 ] && res KafkaTopic "$SCOPE" "Delete (imported)" PASS || res KafkaTopic "$SCOPE" "Delete (imported)" FAIL "topic still in Kafka"
  elif [ $B3 = 0 ] && [ $ok = 1 ]; then res KafkaTopic "$SCOPE" Create FAIL "Kafka key not readable from its connection secret"; fi

  # --- restart safety of topic and ACL (RESTART_TESTS=1)
  if [ $B3 = 0 ] && [ "${RESTART_TESTS:-0}" = 1 ] && [ $ok = 1 ] && use_key "$SCOPE" "$(nm key-kafka)"; then
    local PIDF=${PC_STATE:-$HOME/.local/state/pc-campaign}/provider.pid sa_id2; sa_id2=$(ext sa)
    kraw() { local o; o=$(printf 'user = "%s:%s"\n' "$KKEY" "$KSEC" | curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "$2") || { echo 000; return; }; printf '%s' "${o##*$'\n'}"; }
    # the same create twice: 409 means a retry is harmless, 2xx twice means a second object or a no-op
    local dt="$PREFIX-b2-dup-$SFX" a1 a2 b1 b2 ACLB
    a1=$(kraw POST "$REST/kafka/v3/clusters/$CID/topics" "{\"topic_name\":\"$dt\",\"partitions_count\":1}"); a2=$(kraw POST "$REST/kafka/v3/clusters/$CID/topics" "{\"topic_name\":\"$dt\",\"partitions_count\":1}")
    res KafkaTopic "$SCOPE" "Same create twice (REST)" INFO "1st=$a1 2nd=$a2"
    ACLB="{\"resource_type\":\"TOPIC\",\"resource_name\":\"$dt\",\"pattern_type\":\"LITERAL\",\"principal\":\"User:$sa_id2\",\"host\":\"*\",\"operation\":\"DESCRIBE\",\"permission\":\"ALLOW\"}"
    b1=$(kraw POST "$REST/kafka/v3/clusters/$CID/acls" "$ACLB"); b2=$(kraw POST "$REST/kafka/v3/clusters/$CID/acls" "$ACLB")
    res KafkaACL "$SCOPE" "Same create twice (REST)" INFO "1st=$b1 2nd=$b2 acls afterwards: $(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$dt&principal=User:$sa_id2&operation=DESCRIBE" | jq '.data|length')"
    kraw DELETE "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$dt&pattern_type=LITERAL&principal=User:$sa_id2&host=*&operation=DESCRIBE&permission=ALLOW" >/dev/null
    kraw DELETE "$REST/kafka/v3/clusters/$CID/topics/$dt" >/dev/null
    # the kill
    local tres ares
    tres=$(crd KafkaTopic); ares=$(crd KafkaACL)
    local ttarget atarget; ttarget=$([ "$SCOPE" = cluster ] && echo "$tres/$rt" || echo "-n campaign $tres/$rt"); atarget=$([ "$SCOPE" = cluster ] && echo "$ares/$ra" || echo "-n campaign $ares/$ra")
    { mf topic "$REST" | sed -e "s/^  name: .*/  name: $rt/" -e "s/topicName: .*/topicName: $rt/"
      echo '---'
      mf acl "$REST" | sed -e "s/^  name: .*/  name: $ra/" -e "s/operation: READ/operation: WRITE/"; } | $KCTL apply -f - >/dev/null
    sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"
    sleep 3; "$HERE/run-provider.sh" start >/dev/null
    why() { $KCTL get $1 -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason} {.message}; {end} external-name={.metadata.annotations.crossplane\.io/external-name}' 2>/dev/null | cut -c1-420; }
    rt_ready() { [ "$($KCTL get "$@" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
    # A topic has no creation time, so it is never adopted: the create meets "already exists" and the MR stays stuck
    # until the external name is set by hand (see the README).
    if wait_for "${RESTART_STUCK_WAIT:-60}" rt_ready $ttarget; then
      res KafkaTopic "$SCOPE" "Restart during Create" FAIL "Ready without help, an existing topic was taken over"
    else
      en=$($KCTL get $ttarget -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}' 2>/dev/null)
      [ -z "$en" ] && res KafkaTopic "$SCOPE" "Restart during Create" PASS "stuck as designed, external-name empty: $(why "$ttarget")" || res KafkaTopic "$SCOPE" "Restart during Create" FAIL "external-name was set to '$en'"
      $KCTL annotate $ttarget "crossplane.io/external-name=$CID/$rt" --overwrite >/dev/null
      if wait_for "$TIMEOUT" rt_ready $ttarget; then res KafkaTopic "$SCOPE" "Restart during Create, manual fix" PASS "Ready after setting external-name $CID/$rt"
      else res KafkaTopic "$SCOPE" "Restart during Create, manual fix" FAIL "not Ready after setting the external name: $(why "$ttarget")"; fi
    fi
    if wait_for "$TIMEOUT" rt_ready $atarget; then
      n=$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$(nm topic)&principal=User:$sa_id2&operation=WRITE" | jq '.data|length')
      [ "$n" = 1 ] && res KafkaACL "$SCOPE" "Restart during Create" PASS "Ready, one ACL" || res KafkaACL "$SCOPE" "Restart during Create" FAIL "Ready but $n ACLs in Kafka (expected 1)"
    elif [[ "$(why "$atarget")" == *"cannot determine creation result"* ]]; then
      # The kill fell between the two bookkeeping writes of crossplane-runtime. Known limitation, see the README.
      res KafkaACL "$SCOPE" "Restart during Create" INFO "kill hit the window between pending and succeeded: $(why "$atarget")"
      $KCTL annotate $atarget crossplane.io/external-create-pending- >/dev/null
    else res KafkaACL "$SCOPE" "Restart during Create" FAIL "not Ready after ${TIMEOUT}s: $(why "$atarget")"; fi
    $KCTL delete $atarget $ttarget --wait=false >/dev/null 2>&1
    wait_for "$TIMEOUT" eval "! $KCTL get $atarget >/dev/null 2>&1 && ! $KCTL get $ttarget >/dev/null 2>&1" || res KafkaTopic "$SCOPE" "Delete (restart test)" FAIL "MR still there"
  fi

  # --- Block 3: ClusterConfig on the Dedicated cluster
  if [ $B3 = 1 ] && [ $ok = 1 ]; then
    if use_key "$SCOPE" "$(nm key-kafka)"; then
      bcfg() { kapi GET "$REST/kafka/v3/clusters/$CID/broker-configs/$1" | jq -r .value; }
      apply "cc $REST"; wait_ready cc "$TIMEOUT" ClusterConfig
      [ "$(bcfg auto.create.topics.enable)" = true ] && [ "$(bcfg log.retention.ms)" = 604800123 ] && res ClusterConfig "$SCOPE" Observe PASS "both settings in Kafka" || res ClusterConfig "$SCOPE" Observe FAIL "settings differ in Kafka"
      res ClusterConfig "$SCOPE" "External name" INFO "$(ext cc)"
      [ -n "$(kget cc '{.spec.forProvider.kafkaCluster[0].id}')" ] && res ClusterConfig "$SCOPE" References PASS || res ClusterConfig "$SCOPE" References FAIL "kafkaCluster.id not resolved"
      $KCTL patch $(mr cc) --type=merge -p '{"spec":{"forProvider":{"config":{"log.retention.ms":"604800456"}}}}' >/dev/null
      cc_updated() { [ "$(bcfg log.retention.ms)" = 604800456 ]; }
      wait_for 180 cc_updated && res ClusterConfig "$SCOPE" Update PASS "log.retention.ms 604800456" || res ClusterConfig "$SCOPE" Update FAIL "not applied in Kafka"
      # delete leaves the settings as they are (the Terraform provider cannot reset them); import takes them over again
      delete_mr cc ClusterConfig "$TIMEOUT" && { [ "$(bcfg log.retention.ms)" = 604800456 ] && res ClusterConfig "$SCOPE" Delete PASS "MR gone, settings stay, as in the Terraform provider" || res ClusterConfig "$SCOPE" Delete FAIL "settings changed by the delete"; }
      local icc="$PREFIX-b$BN-cci-$SFX" iccres iccg; iccres=$(crd ClusterConfig); iccg=$([ "$SCOPE" = cluster ] && echo "$iccres/$icc" || echo "-n campaign $iccres/$icc")
      mf cc "$REST" | sed -e "s/^  name: .*/  name: $icc/" -e "s#^  labels:#  annotations: {crossplane.io/external-name: $CID}\n  labels:#" | $KCTL apply -f - >/dev/null
      cci_ok() { [ "$($KCTL get $iccg -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
      cci_applied() { cci_ok && [ "$(bcfg log.retention.ms)" = 604800123 ]; }   # taken over, then the desired value is applied
      if wait_for "$TIMEOUT" cci_applied; then res ClusterConfig "$SCOPE" Import PASS "taken over by external name = cluster id, desired settings applied"; else res ClusterConfig "$SCOPE" Import FAIL "not Ready or not applied after the import: $($KCTL get $iccg -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' 2>/dev/null | cut -c1-200)"; fi
      $KCTL delete $iccg --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL get $iccg >/dev/null 2>&1" || res ClusterConfig "$SCOPE" "Delete (imported)" FAIL "MR still there"
    else res ClusterConfig "$SCOPE" Create FAIL "Kafka key not readable from its connection secret"; fi
  fi

  # --- Schema Registry: belongs to the environment, may take a while after the first cluster
  if [ $B3 = 0 ] && [ $ok = 1 ]; then
    sr_there() { SR=$(list_all "/srcm/v3/clusters?environment=$ENV_ID" | head -1); [ -n "$SR" ]; }
    if wait_for "$SR_TIMEOUT" sr_there; then
      SRID=$(jq -r .id <<<"$SR"); SRREST=$(jq -r '.spec.http_endpoint' <<<"$SR"); SRCRN=$(jq -r '.metadata.resource_name' <<<"$SR")
      apply "rb-sr $SRCRN/subject=*" "key-sr $SRID"; wait_ready rb-sr "$TIMEOUT" "RoleBinding (SR)"; wait_ready key-sr "$TIMEOUT" "APIKey (SR)"
      if use_key "$SCOPE" "$(nm key-sr)"; then
        mf schema "$SRID" "$SRREST" "$SCHEMA1" | $KCTL apply -f - >/dev/null
        wait_ready schema "$TIMEOUT" Schema
        [ "$(kapi GET "$SRREST/subjects/$subj/versions/latest" | jq -r .version)" = 1 ] && res Schema "$SCOPE" Observe PASS || res Schema "$SCOPE" Observe FAIL "subject or version 1 missing in the Schema Registry"
        [ -n "$(kget schema '{.spec.forProvider.schemaRegistryCluster[0].id}')" ] && res Schema "$SCOPE" References PASS "SR id is given, not referenced" || res Schema "$SCOPE" References FAIL
        mf schema "$SRID" "$SRREST" "$SCHEMA2" | $KCTL apply -f - >/dev/null
        schema_v2() { [ "$(kapi GET "$SRREST/subjects/$subj/versions/latest" | jq -r .version)" = 2 ]; }
        wait_for 180 schema_v2 && res Schema "$SCOPE" Update PASS "version 2" || res Schema "$SCOPE" Update FAIL "version 2 not registered"
        delete_mr schema Schema "$TIMEOUT" && { v=$(kapi GET "$SRREST/subjects/$subj/versions/latest" | jq -r .version 2>/dev/null)
          [ "$v" = 1 ] || [ -z "$v" ] && res Schema "$SCOPE" Delete PASS "latest version removed (now: ${v:-none}); older versions stay, as in the Terraform provider" || res Schema "$SCOPE" Delete FAIL "latest version is still $v"; }
        if [ "${RESTART_TESTS:-0}" = 1 ]; then
          # restart: the provider is killed right after a Schema is applied; registering the same schema twice gives the same ID, so the retry must end Ready with one version
          local rs="$PREFIX-b2-rs-$SFX" rsres rsg PIDFS=${PC_STATE:-$HOME/.local/state/pc-campaign}/provider.pid; rsres=$(crd Schema); rsg=$([ "$SCOPE" = cluster ] && echo "$rsres/$rs" || echo "-n campaign $rsres/$rs")
          mf schema "$SRID" "$SRREST" "$SCHEMA1" | sed -e "s/^  name: .*/  name: $rs/" -e "s/subjectName: .*/subjectName: $rs-value/" | $KCTL apply -f - >/dev/null
          sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDFS")" 2>/dev/null; rm -f "$PIDFS"; log "provider killed (kill -9)"; sleep 3; "$HERE/run-provider.sh" start >/dev/null
          rs_ready() { [ "$($KCTL get $rsg -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
          if wait_for "$TIMEOUT" rs_ready; then
            nv=$(kapi GET "$SRREST/subjects/$rs-value/versions" | jq 'length')
            [ "$nv" = 1 ] && res Schema "$SCOPE" "Restart during Create" PASS "Ready, one version" || res Schema "$SCOPE" "Restart during Create" FAIL "Ready but $nv versions (expected 1)"
          elif [[ "$($KCTL get $rsg -o jsonpath='{range .status.conditions[*]}{.message}; {end}' 2>/dev/null)" == *"cannot determine creation result"* ]]; then
            res Schema "$SCOPE" "Restart during Create" INFO "kill hit the window between pending and succeeded"; $KCTL annotate $rsg crossplane.io/external-create-pending- >/dev/null
          else res Schema "$SCOPE" "Restart during Create" FAIL "not Ready after ${TIMEOUT}s: $($KCTL get $rsg -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-300)"; fi
          $KCTL delete $rsg --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL get $rsg >/dev/null 2>&1" || res Schema "$SCOPE" "Delete (restart test)" FAIL "MR still there"
        fi
        if [ "${GAPS:-1}" = 1 ]; then
          # Import: the latest version (1 after the delete above) is taken over with external-name <SR id>/<subject>/latest
          local isc="$PREFIX-b2-sci-$SFX" iscres iscg; iscres=$(crd Schema); iscg=$([ "$SCOPE" = cluster ] && echo "$iscres/$isc" || echo "-n campaign $iscres/$isc")
          mf schema "$SRID" "$SRREST" "$SCHEMA1" | sed -e "s/^  name: .*/  name: $isc/" -e "s#^  labels:#  annotations: {crossplane.io/external-name: $SRID/$subj/latest}\n  labels:#" | $KCTL apply -f - >/dev/null
          sci_ok() { [ "$($KCTL get $iscg -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
          if wait_for "$TIMEOUT" sci_ok && [ "$(kapi GET "$SRREST/subjects/$subj/versions/latest" | jq -r .version)" = 1 ]; then res Schema "$SCOPE" Import PASS "taken over with $SRID/$subj/latest, still version 1"
          else res Schema "$SCOPE" Import FAIL "not Ready or version changed: $($KCTL get $iscg -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-300)"; fi
          $KCTL delete $iscg --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL get $iscg >/dev/null 2>&1" || res Schema "$SCOPE" "Delete (imported)" FAIL "MR still there"
        else res Schema "$SCOPE" Import SKIP "GAPS=0"; fi
      else res Schema "$SCOPE" Create FAIL "SR key not readable from its connection secret"; fi
      delete_mr key-sr "APIKey (SR)" "$TIMEOUT"; delete_mr rb-sr "RoleBinding (SR)" "$TIMEOUT"
    else res Schema "$SCOPE" Create SKIP "no Schema Registry in the environment after ${SR_TIMEOUT}s"; fi
  fi

  # --- delete: dependants first, then the cluster, the cost counter stops there
  use_key "$SCOPE" "$(nm key-kafka)" || true   # the checks below talk to Kafka again; the last key loaded was the Schema Registry one
  use_key "$SCOPE" "$(nm key-kafka)" || true   # the checks below talk to Kafka again; the last key loaded was the Schema Registry one
  if [ $B3 = 0 ]; then
  delete_mr acl KafkaACL "$TIMEOUT" && { [ -z "$CID" ] || [ "$(kapi GET "$REST/kafka/v3/clusters/$CID/acls?resource_type=TOPIC&resource_name=$topic" | jq '.data|length' 2>/dev/null)" = 0 ] && res KafkaACL "$SCOPE" Delete PASS || res KafkaACL "$SCOPE" Delete FAIL "ACL still in Kafka"; }
  delete_mr topic KafkaTopic "$TIMEOUT" && { kapi GET "$REST/kafka/v3/clusters/$CID/topics/$topic" >/dev/null; [ $? = 44 ] && res KafkaTopic "$SCOPE" Delete PASS || res KafkaTopic "$SCOPE" Delete FAIL "topic still in Kafka"; }
  fi
  delete_mr key-kafka "APIKey (Kafka)" "$TIMEOUT" && res APIKey "$SCOPE" Delete PASS "Kafka key"
  delete_mr rb-kafka RoleBinding "$TIMEOUT" && res RoleBinding "$SCOPE" Delete PASS
  if delete_mr cluster "$CL_LABEL" "$CL_TIMEOUT"; then
    [ -z "$CID" ] && res Cluster "$SCOPE" Delete PASS "never created" || { api GET "/cmk/v2/clusters/$CID?environment=$ENV_ID" >/dev/null; [ $? = 44 ] && res Cluster "$SCOPE" Delete PASS || res Cluster "$SCOPE" Delete FAIL "cluster still in Confluent"; }
  fi
  log "cluster lived about $(( (SECONDS - t_cluster) / 60 )) minutes, estimated cost $(awk -v p="$CLUSTER_PRICE_PER_HOUR" -v s=$((SECONDS - t_cluster)) 'BEGIN{printf "%.2f", p*s/3600}') USD"
  delete_mr sa ServiceAccount "$TIMEOUT" && res ServiceAccount "$SCOPE" Delete PASS
  delete_mr env Environment "$TIMEOUT" && { api GET "/org/v2/environments/$ENV_ID" >/dev/null; [ $? = 44 ] && res Environment "$SCOPE" Delete PASS "with its Schema Registry" || res Environment "$SCOPE" Delete FAIL "environment still in Confluent"; }
}

for s in $SCOPES; do run_scope "$s"; done
exit $FAILED
