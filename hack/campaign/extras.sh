#!/usr/bin/env bash
# The extra tests of the campaign that need no cluster and no money (one Environment is the most they create):
#
#   isolation   an Environment in namespace pc-campaign-b must not use the ProviderConfig of namespace campaign
#   rotation    a ProviderConfig whose Secret holds a wrong key fails; after the Secret is fixed, the MR recovers
#               (no restart of the provider)
#   restart     the provider is killed (kill -9) while an Environment is being created; after the restart the MR
#               is Ready and Confluent holds exactly ONE environment with that name
#   noterraform no process named terraform among the provider process and its children, while it works
#
# Usage: extras.sh [isolation|rotation|restart|noterraform|all]   (default all)
# Needs what block1.sh needs and the provider running as a host process (run-provider.sh start).
# Always ends with cleanup.sh. Writes results/extras-<time>.md.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
WHAT=${1:-all}; [ "$WHAT" = all ] && WHAT="isolation rotation restart noterraform"
TIMEOUT=${BLOCK_TIMEOUT:-300}; PIDF=${PC_STATE:-$HOME/.local/state/pc-campaign}/provider.pid
OUT=$HERE/results/extras-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"; FAILED=0
printf '| Test | Result | Note |\n|---|---|---|\n' > "$OUT"
res() { printf '| %s | %s | %s |\n' "$1" "$2" "${3:-}" >> "$OUT"; log "$2  $1 ${3:-}"; [ "$2" != FAIL ] || FAILED=1; }
trap '"$HERE/cleanup.sh" || FAILED=1; $KCTL delete ns pc-campaign-b --wait=false >/dev/null 2>&1; log "table: $OUT"; exit $FAILED' EXIT; trap 'exit 130' INT TERM
ENVCRD=$(crds_of Environment | grep '\.m\.crossplane\.io$' | head -1)
[ -n "$ENVCRD" ] || { echo "namespaced Environment CRD missing" >&2; exit 1; }
env_mf() { # env_mf NAMESPACE NAME PROVIDERCONFIG
  printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: Environment\nmetadata:\n  name: %s\n  namespace: %s\n  labels: {pc-campaign: "true"}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: %s}\n  forProvider:\n    displayName: %s\n' "$2" "$1" "$3" "$2"; }
cond() { $KCTL -n "$1" get "$ENVCRD/$2" -o jsonpath="{.status.conditions[?(@.type==\"$3\")]$4}" 2>/dev/null; }
is_ready() { [ "$(cond "$1" "$2" Ready .status)" = True ]; }
count_env() { list_all /org/v2/environments | jq -r --arg n "$1" 'select(.display_name==$n)|.id' | wc -l; }
creds_json() { jq -n --arg k "$CONFLUENT_CLOUD_API_KEY" --arg s "$CONFLUENT_CLOUD_API_SECRET" --arg e "${CONFLUENT_ENDPOINT_FOR_PROVIDER:-}" \
  '{cloud_api_key:$k, cloud_api_secret:$s} + (if $e == "" then {} else {endpoint:$e} end)'; }
set_secret() { # set_secret NAME JSON(stdin)
  $KCTL -n campaign create secret generic "$1" --from-file=credentials=/dev/stdin --dry-run=client -o yaml | $KCTL apply -f - >/dev/null; }

if [[ " $WHAT " == *" isolation "* ]]; then
  log "=== isolation ==="
  $KCTL create ns pc-campaign-b >/dev/null 2>&1 || true
  env_mf pc-campaign-b pc-campaign-iso campaign | $KCTL apply -f - >/dev/null
  sleep "${ISOLATION_WAIT:-60}"
  if [ "$(cond pc-campaign-b pc-campaign-iso Ready .status)" != True ] && [ "$(count_env pc-campaign-iso)" = 0 ]; then
    res "isolation: MR in another namespace cannot use the ProviderConfig" PASS "Synced: $(cond pc-campaign-b pc-campaign-iso Synced .message | cut -c1-300)"
  else res "isolation: MR in another namespace cannot use the ProviderConfig" FAIL "MR Ready or an environment was created"; fi
  $KCTL -n pc-campaign-b delete "$ENVCRD/pc-campaign-iso" --wait=false >/dev/null 2>&1
  $KCTL delete ns pc-campaign-b --wait=false >/dev/null 2>&1
fi

if [[ " $WHAT " == *" rotation "* ]]; then
  log "=== rotation ==="
  printf '{"cloud_api_key":"WRONGKEY0000000","cloud_api_secret":"wrong"}' | set_secret confluent-credentials-bad
  $KCTL apply -f - >/dev/null <<'YAML'
apiVersion: confluent.m.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {name: campaign-bad, namespace: campaign}
spec:
  credentials:
    source: Secret
    secretRef: {namespace: campaign, name: confluent-credentials-bad, key: credentials}
YAML
  [ $? = 0 ] || { res "rotation" FAIL "could not create the second ProviderConfig"; WHAT=${WHAT/rotation/}; }
  env_mf campaign pc-campaign-rot campaign-bad | $KCTL apply -f - >/dev/null
  wait_for 120 eval '[ -n "$(cond campaign pc-campaign-rot Synced .message)" ] && [ "$(cond campaign pc-campaign-rot Synced .status)" = False ]'
  if [ "$(cond campaign pc-campaign-rot Ready .status)" != True ] && [ "$(count_env pc-campaign-rot)" = 0 ]; then res "rotation: wrong key is rejected" PASS "$(cond campaign pc-campaign-rot Synced .message | cut -c1-300)"
  else res "rotation: wrong key is rejected" FAIL "MR Ready or object created with a wrong key"; fi
  creds_json | set_secret confluent-credentials-bad
  log "ProviderConfigs in campaign: $($KCTL -n campaign get providerconfigs.confluent.m.crossplane.io -o name 2>&1 | tr '\n' ' ')"
  if wait_for "$TIMEOUT" is_ready campaign pc-campaign-rot; then res "rotation: MR recovers after the Secret holds the right key, provider not restarted" PASS
  else res "rotation: MR recovers after the Secret holds the right key, provider not restarted" FAIL "still not Ready after ${TIMEOUT}s: $(cond campaign pc-campaign-rot Synced .message | cut -c1-400)"; fi
  $KCTL -n campaign delete "$ENVCRD/pc-campaign-rot" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$ENVCRD/pc-campaign-rot" >/dev/null 2>&1'
  $KCTL -n campaign delete providerconfigs.confluent.m.crossplane.io campaign-bad >/dev/null 2>&1 || true
  $KCTL -n campaign delete secret confluent-credentials-bad >/dev/null 2>&1 || true
fi

if [[ " $WHAT " == *" restart "* ]]; then
  log "=== restart during reconcile ==="
  env_mf campaign pc-campaign-rst campaign | $KCTL apply -f - >/dev/null
  sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"
  sleep 3; "$HERE/run-provider.sh" start >/dev/null
  if wait_for "$TIMEOUT" is_ready campaign pc-campaign-rst; then
    n=$(count_env pc-campaign-rst)
    [ "$n" = 1 ] && res "restart: MR Ready after a kill during Create, exactly one environment in Confluent" PASS || res "restart: after a kill during Create" FAIL "$n environments named pc-campaign-rst (expected 1)"
  else res "restart: MR Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s: $(cond campaign pc-campaign-rst Synced .message | cut -c1-400)"; fi
  if [[ " $WHAT " == *" noterraform "* ]]; then
    pid=$(cat "$PIDF"); kids=$(pstree -p "$pid" 2>/dev/null | grep -o '[a-z0-9._-]*([0-9]*)' | cut -d'(' -f1 | sort -u | tr '\n' ' ')
    if echo "$kids" | grep -qi terraform; then res "noterraform: provider and children" FAIL "process list: $kids"; else res "noterraform: no terraform process among the provider and its children" PASS "processes: $kids"; fi
    NT=done
  fi
  $KCTL -n campaign delete "$ENVCRD/pc-campaign-rst" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$ENVCRD/pc-campaign-rst" >/dev/null 2>&1'
fi

if [[ " $WHAT " == *" noterraform "* ]] && [ "${NT:-}" != done ]; then
  log "=== noterraform ==="
  pid=$(cat "$PIDF" 2>/dev/null) || { res "noterraform" FAIL "provider not running"; pid=; }
  if [ -n "$pid" ]; then
    kids=$(pstree -p "$pid" 2>/dev/null | grep -o '[a-z0-9._-]*([0-9]*)' | cut -d'(' -f1 | sort -u | tr '\n' ' ')
    if echo "$kids" | grep -qi terraform; then res "noterraform: provider and children" FAIL "process list: $kids"; else res "noterraform: no terraform process among the provider and its children" PASS "processes: $kids"; fi
  fi
fi
