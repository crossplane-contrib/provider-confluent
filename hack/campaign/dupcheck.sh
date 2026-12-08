#!/usr/bin/env bash
# What does the Confluent Cloud API do when the same create arrives twice? That decides whether a provider that
# lost the answer of the first create can safely retry (409 = safe) or leaks a duplicate.
#
# Creates free objects only (environment, service account, role binding, Cloud API key), sends each create twice,
# prints the status of both calls and how many objects exist afterwards. Deletes everything at the end.
# DUPCHECK_CLUSTER=1 also sends a Basic cluster create twice (a few cents at most; needs a payment method).
# Writes results/dupcheck-<time>.md.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
OUT=$HERE/results/dupcheck-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"
printf '| Resource | 1st create | 2nd create (same input) | Objects afterwards | Note |\n|---|---|---|---|---|\n' > "$OUT"
N=$PREFIX-dup-$(date +%H%M%S)
declare -a CLEAN_UP=()
raw() { # raw METHOD PATH [JSON]: prints "<http code> <body>"
  local out; out=$(printf 'user = "%s:%s"\n' "$CONFLUENT_CLOUD_API_KEY" "$CONFLUENT_CLOUD_API_SECRET" |
    curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "$API$2") || { echo "000 curl failed"; return; }
  printf '%s %s' "${out##*$'\n'}" "${out%$'\n'*}"; }
code() { printf '%s' "${1%% *}"; }
body() { printf '%s' "${1#* }"; }
row() { printf '| %s | %s | %s | %s | %s |\n' "$@" >> "$OUT"; log "$1: 1st=$2 2nd=$3 afterwards=$4 $5"; }
finish() {
  for u in "${CLEAN_UP[@]}"; do raw DELETE "$u" >/dev/null; done
  # a cluster must be gone before its environment can go
  local end=$((SECONDS + 600)); while [ ${#CLUSTERS[@]} -gt 0 ] && [ $SECONDS -lt $end ]; do
    left=0; for c in "${CLUSTERS[@]}"; do r=$(raw GET "/cmk/v2/clusters/$c?environment=$ENV"); [ "$(code "$r")" = 404 ] || { left=1; raw DELETE "/cmk/v2/clusters/$c?environment=$ENV" >/dev/null; }; done; [ $left = 0 ] && break; sleep 10; done
  [ -z "${ENV:-}" ] || raw DELETE "/org/v2/environments/$ENV" >/dev/null
  "$HERE/cleanup.sh" --delete-orphans; "$HERE/cleanup.sh"; log "table: $OUT"; }
declare -a CLUSTERS=()
trap finish EXIT; trap 'exit 130' INT TERM

# environment
r1=$(raw POST /org/v2/environments "{\"display_name\":\"$N-env\"}"); r2=$(raw POST /org/v2/environments "{\"display_name\":\"$N-env\"}")
ENV=$(body "$r1" | jq -r '.id // empty'); [ -n "$ENV" ] && CLEAN_UP=("/org/v2/environments/$ENV" "${CLEAN_UP[@]}")
ENV2=$(body "$r2" | jq -r '.id // empty'); [ -n "$ENV2" ] && CLEAN_UP=("/org/v2/environments/$ENV2" "${CLEAN_UP[@]}")
n=$(list_all /org/v2/environments | jq -r --arg n "$N-env" 'select(.display_name==$n)|.id' | wc -l)
row environment "$(code "$r1")" "$(code "$r2")" "$n" "$(body "$r2" | jq -r '.errors[0].detail // empty' | cut -c1-80)"
[ -n "$ENV" ] || { log "no environment, stop"; exit 1; }
CRN=$(body "$r1" | jq -r .metadata.resource_name)

# service account
r1=$(raw POST /iam/v2/service-accounts "{\"display_name\":\"$N-sa\",\"description\":\"dupcheck\"}"); r2=$(raw POST /iam/v2/service-accounts "{\"display_name\":\"$N-sa\",\"description\":\"dupcheck\"}")
SA=$(body "$r1" | jq -r '.id // empty'); [ -n "$SA" ] && CLEAN_UP=("/iam/v2/service-accounts/$SA" "${CLEAN_UP[@]}")
SA2=$(body "$r2" | jq -r '.id // empty'); [ -n "$SA2" ] && CLEAN_UP=("/iam/v2/service-accounts/$SA2" "${CLEAN_UP[@]}")
n=$(list_all /iam/v2/service-accounts | jq -r --arg n "$N-sa" 'select(.display_name==$n)|.id' | wc -l)
row service-account "$(code "$r1")" "$(code "$r2")" "$n" "$(body "$r2" | jq -r '.errors[0].detail // empty' | cut -c1-80)"
[ -n "$SA" ] || { log "no service account, stop"; exit 1; }

# role binding (same principal, role, CRN)
RB="{\"principal\":\"User:$SA\",\"role_name\":\"EnvironmentAdmin\",\"crn_pattern\":\"$CRN\"}"
r1=$(raw POST /iam/v2/role-bindings "$RB"); r2=$(raw POST /iam/v2/role-bindings "$RB")
for r in "$r1" "$r2"; do id=$(body "$r" | jq -r '.id // empty'); [ -n "$id" ] && CLEAN_UP=("/iam/v2/role-bindings/$id" "${CLEAN_UP[@]}"); done
n=$(list_all "/iam/v2/role-bindings?principal=User:$SA&crn_pattern=$(jq -rn --arg c "$CRN" '$c|@uri')" | jq -r --arg p "User:$SA" 'select(.principal==$p)|.id' | sort -u | wc -l)
row role-binding "$(code "$r1")" "$(code "$r2")" "$n" "same id twice: $([ "$(body "$r1" | jq -r .id)" = "$(body "$r2" | jq -r .id)" ] && echo yes || echo no); $(body "$r2" | jq -r '.errors[0].detail // empty' | cut -c1-60)"

# Cloud API key owned by the service account
K="{\"spec\":{\"display_name\":\"$N-key\",\"description\":\"dupcheck\",\"owner\":{\"id\":\"$SA\",\"api_version\":\"iam/v2\",\"kind\":\"ServiceAccount\"}}}"
r1=$(raw POST /iam/v2/api-keys "$K"); r2=$(raw POST /iam/v2/api-keys "$K")
for r in "$r1" "$r2"; do id=$(body "$r" | jq -r '.id // empty'); [ -n "$id" ] && CLEAN_UP=("/iam/v2/api-keys/$id" "${CLEAN_UP[@]}"); done
n=$(list_all "/iam/v2/api-keys?spec.owner=$SA" | jq -r --arg n "$N-key" 'select(.spec.display_name==$n)|.id' | wc -l)
row api-key "$(code "$r1")" "$(code "$r2")" "$n" "$(body "$r2" | jq -r '.errors[0].detail // empty' | cut -c1-80)"

if [ "${DUPCHECK_CLUSTER:-0}" = 1 ]; then
  C="{\"spec\":{\"display_name\":\"$N-cl\",\"availability\":\"SINGLE_ZONE\",\"cloud\":\"${CLOUD:-AWS}\",\"region\":\"${REGION:-us-east-2}\",\"config\":{\"kind\":\"Basic\"},\"environment\":{\"id\":\"$ENV\"}}}"
  r1=$(raw POST /cmk/v2/clusters "$C"); r2=$(raw POST /cmk/v2/clusters "$C")
  for r in "$r1" "$r2"; do id=$(body "$r" | jq -r '.id // empty'); [ -n "$id" ] && { CLUSTERS+=("$id"); CLEAN_UP=("/cmk/v2/clusters/$id?environment=$ENV" "${CLEAN_UP[@]}"); }; done
  for c in "${CLUSTERS[@]}"; do   # a cluster is deleted only when it is provisioned
    for _ in $(seq 36); do [ "$(body "$(raw GET "/cmk/v2/clusters/$c?environment=$ENV")" | jq -r .status.phase)" = PROVISIONED ] && break; sleep 5; done; done
  n=$(list_all "/cmk/v2/clusters?environment=$ENV" | jq -r --arg n "$N-cl" 'select(.spec.display_name==$n)|.id' | wc -l)
  row cluster "$(code "$r1")" "$(code "$r2")" "$n" "$(body "$r2" | jq -r '.errors[0].detail // empty' | cut -c1-80)"
fi
