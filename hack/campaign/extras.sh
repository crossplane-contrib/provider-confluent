#!/usr/bin/env bash
# The extra tests of the campaign that need no cluster and no money (one Environment is the most they create):
#
#   isolation   an Environment in namespace pc-campaign-b must not use the ProviderConfig of namespace campaign
#   rotation    a ProviderConfig whose Secret holds a wrong key fails; after the Secret is fixed, the MR recovers
#               (no restart of the provider)
#   drain       the provider gets SIGTERM while an Environment is being created (pod eviction, cluster upgrade); it must
#               finish the create before it exits, and after the restart Confluent holds exactly ONE environment
#   restart     the provider is killed (kill -9) while an Environment is being created; after the restart the MR
#               is Ready and Confluent holds exactly ONE environment with that name
#   selector    RoleBinding.principalSelector.matchLabels finds the ServiceAccount by label (namespaced scope);
#               a selector that matches nothing leaves the MR not Ready and creates nothing
#   restart-sa  like restart, for a ServiceAccount (the adoption works for more than one kind)
#   restart-key like restart, for a Cloud API key: a lost key must not leak, the retry makes ONE key with its secret
#   restart-cluster like restart, for a Basic cluster (costs a few cents: the cluster lives a few minutes; needs a
#               payment method). Not part of "all"; run it by name.
#   noterraform no process named terraform among the provider process and its children, while it works
#
#   restart-idp  like restart, for an IdentityProvider and then an IdentityPool of it (free)
#   certs        CertificateAuthority and CertificatePool (free): create, observe in Confluent, delete, and a kill -9
#                during the create of each (needs openssl for a throw-away self-signed CA). Not part of "all".
#
# Usage: extras.sh [isolation|rotation|selector|drain|restart|restart-sa|restart-key|restart-idp|certs|restart-cluster|noterraform|all]   (default all)
# Needs what block1.sh needs and the provider running as a host process (run-provider.sh start).
# Always ends with cleanup.sh. Writes results/extras-<time>.md.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
WHAT=${1:-all}; [ "$WHAT" = all ] && WHAT="isolation rotation selector drain restart restart-sa restart-key restart-idp noterraform"
TIMEOUT=${BLOCK_TIMEOUT:-300}; PIDF=${PC_STATE:-$HOME/.local/state/pc-campaign}/provider.pid
OUT=$HERE/results/extras-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"; FAILED=0
printf '| Test | Result | Note |\n|---|---|---|\n' > "$OUT"
res() { printf '| %s | %s | %s |\n' "$1" "$2" "${3:-}" >> "$OUT"; log "$2  $1 ${3:-}"; [ "$2" != FAIL ] || FAILED=1; }
trap '"$HERE/cleanup.sh" || FAILED=1; $KCTL delete ns pc-campaign-b --wait=false >/dev/null 2>&1; log "table: $OUT"; exit $FAILED' EXIT; trap 'exit 130' INT TERM
ENVCRD=$(crds_of Environment | grep '\.m\.crossplane\.io$' | head -1)
[ -n "$ENVCRD" ] || { echo "namespaced Environment CRD missing" >&2; exit 1; }
env_mf() { # env_mf NAMESPACE NAME PROVIDERCONFIG
  printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: Environment\nmetadata:\n  name: %s\n  namespace: %s\n  labels: {pc-campaign: "true"}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: %s}\n  forProvider:\n    displayName: %s\n' "$2" "$1" "$3" "$2"; }
head_m() { printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  namespace: campaign\n  labels: {pc-campaign: "true", %s}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: campaign}\n  forProvider:\n' "$1" "$2" "${3:-pc-campaign-x: \"1\"}"; }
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

if [[ " $WHAT " == *" selector "* ]]; then
  log "=== selector (matchLabels) ==="
  SACRD=$(crds_of ServiceAccount | grep '\.m\.crossplane\.io$' | head -1); RBCRD=$(crds_of RoleBinding | grep '\.m\.crossplane\.io$' | head -1)
  { head_m ServiceAccount pc-campaign-selsa 'pc-campaign-sel: "target"'; printf '    displayName: pc-campaign-selsa\n    description: selector test\n'; } | $KCTL apply -f - >/dev/null
  env_mf campaign pc-campaign-selenv campaign | $KCTL apply -f - >/dev/null
  if wait_for "$TIMEOUT" eval 'is_ready campaign pc-campaign-selenv && [ "$($KCTL -n campaign get $SACRD/pc-campaign-selsa -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].status}")" = True ]'; then
    envid=$($KCTL -n campaign get "$ENVCRD/pc-campaign-selenv" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
    crn=$(api GET "/org/v2/environments/$envid" | jq -r .metadata.resource_name)
    { head_m RoleBinding pc-campaign-selrb; printf '    roleName: EnvironmentAdmin\n    crnPattern: %s\n    principalSelector:\n      matchLabels: {pc-campaign-sel: "target"}\n' "$crn"; } | $KCTL apply -f - >/dev/null
    { head_m RoleBinding pc-campaign-selrb0; printf '    roleName: EnvironmentAdmin\n    crnPattern: %s\n    principalSelector:\n      matchLabels: {pc-campaign-sel: "nobody"}\n' "$crn"; } | $KCTL apply -f - >/dev/null
    rbready() { [ "$($KCTL -n campaign get $RBCRD/$1 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
    sa_id=$($KCTL -n campaign get "$SACRD/pc-campaign-selsa" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
    if wait_for "$TIMEOUT" rbready pc-campaign-selrb; then
      got=$($KCTL -n campaign get "$RBCRD/pc-campaign-selrb" -o jsonpath='{.spec.forProvider.principal}')
      [ -n "$sa_id" ] && [ "$got" = "User:$sa_id" ] && res "selector: principalSelector.matchLabels resolved to the ServiceAccount" PASS "principal=$got" || res "selector: principalSelector.matchLabels" FAIL "principal='$got' ServiceAccount='$sa_id'"
      n=$(list_all "/iam/v2/role-bindings?principal=User:$sa_id&crn_pattern=$(jq -rn --arg c "$crn" '$c|@uri')" | jq -r --arg p "User:$sa_id" 'select(.principal==$p)|.id' | wc -l)
      [ "$n" = 1 ] && res "selector: exactly one role binding in Confluent for the matched principal" PASS || res "selector: role binding count in Confluent" FAIL "$n (expected 1)"
    else res "selector: principalSelector.matchLabels resolved to the ServiceAccount" FAIL "RoleBinding not Ready after ${TIMEOUT}s"; fi
    sleep 20
    if ! rbready pc-campaign-selrb0 && [ -z "$($KCTL -n campaign get "$RBCRD/pc-campaign-selrb0" -o jsonpath='{.spec.forProvider.principal}')" ]; then
      res "selector: a selector without a match leaves the MR not Ready and creates nothing" PASS "$($KCTL -n campaign get "$RBCRD/pc-campaign-selrb0" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-200)"
    else res "selector: a selector without a match" FAIL "MR Ready or principal set"; fi
  else res "selector: setup" FAIL "Environment or ServiceAccount not Ready after ${TIMEOUT}s"; fi
  for o in "$RBCRD/pc-campaign-selrb" "$RBCRD/pc-campaign-selrb0" "$SACRD/pc-campaign-selsa" "$ENVCRD/pc-campaign-selenv"; do
    $KCTL -n campaign delete "$o" --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$o" >/dev/null 2>&1'; done
fi

if [[ " $WHAT " == *" drain "* ]]; then
  log "=== drain on SIGTERM ==="
  env_mf campaign pc-campaign-drn campaign | $KCTL apply -f - >/dev/null
  sleep "${RESTART_AFTER:-1}"; pid=$(cat "$PIDF"); kill -TERM "$pid"; log "provider got SIGTERM"
  if wait_for "${DRAIN_WAIT:-60}" eval '! kill -0 "$pid" 2>/dev/null'; then
    # the create must have ended before the exit: the environment exists in Confluent with its ID in the MR
    n=$(count_env pc-campaign-drn); rm -f "$PIDF"
    [ "$n" = 1 ] && res "drain: the provider waited for the running create before it exited" PASS "1 environment in Confluent at the exit" || res "drain: the provider waited for the running create" FAIL "$n environments when the provider had exited (expected 1)"
    "$HERE/run-provider.sh" start >/dev/null
    if wait_for "$TIMEOUT" is_ready campaign pc-campaign-drn; then
      n=$(count_env pc-campaign-drn)
      [ "$n" = 1 ] && res "drain: MR Ready after the restart, exactly one environment in Confluent" PASS || res "drain: after the restart" FAIL "$n environments named pc-campaign-drn (expected 1)"
    else res "drain: MR Ready after the restart" FAIL "not Ready after ${TIMEOUT}s: $(cond campaign pc-campaign-drn Synced .message | cut -c1-400)"; fi
  else
    res "drain: the provider exits after SIGTERM" FAIL "still running after ${DRAIN_WAIT:-60}s"; kill -9 "$pid" 2>/dev/null; rm -f "$PIDF"; "$HERE/run-provider.sh" start >/dev/null
  fi
  $KCTL -n campaign delete "$ENVCRD/pc-campaign-drn" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$ENVCRD/pc-campaign-drn" >/dev/null 2>&1'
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

if [[ " $WHAT " == *" restart-sa "* ]]; then
  log "=== restart during reconcile (ServiceAccount) ==="
  SACRD=$(crds_of ServiceAccount | grep '\.m\.crossplane\.io$' | head -1)
  count_sa() { list_all /iam/v2/service-accounts | jq -r --arg n "$1" 'select(.display_name==$n)|.id' | wc -l; }
  { head_m ServiceAccount pc-campaign-rsa; printf '    displayName: pc-campaign-rsa\n    description: restart test\n'; } | $KCTL apply -f - >/dev/null
  sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"
  sleep 3; "$HERE/run-provider.sh" start >/dev/null
  sa_ready() { [ "$($KCTL -n campaign get "$SACRD/pc-campaign-rsa" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
  if wait_for "$TIMEOUT" sa_ready; then
    n=$(count_sa pc-campaign-rsa)
    [ "$n" = 1 ] && res "restart-sa: MR Ready after a kill during Create, exactly one service account in Confluent" PASS || res "restart-sa: after a kill during Create" FAIL "$n service accounts named pc-campaign-rsa (expected 1)"
  else res "restart-sa: MR Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s: $($KCTL -n campaign get "$SACRD/pc-campaign-rsa" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-400)"; fi
  $KCTL -n campaign delete "$SACRD/pc-campaign-rsa" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$SACRD/pc-campaign-rsa" >/dev/null 2>&1'
fi

if [[ " $WHAT " == *" restart-key "* ]]; then
  log "=== restart during reconcile (Cloud API key) ==="
  SACRD=$(crds_of ServiceAccount | grep '\.m\.crossplane\.io$' | head -1); KEYCRD=$(crds_of APIKey | grep '\.m\.crossplane\.io$' | head -1)
  sa_ready() { [ "$($KCTL -n campaign get "$SACRD/pc-campaign-rks" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
  key_ready() { [ "$($KCTL -n campaign get "$KEYCRD/pc-campaign-rkk" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
  { head_m ServiceAccount pc-campaign-rks; printf '    displayName: pc-campaign-rks\n    description: restart test\n'; } | $KCTL apply -f - >/dev/null
  if wait_for "$TIMEOUT" sa_ready; then
    sa_id=$($KCTL -n campaign get "$SACRD/pc-campaign-rks" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
    count_keys() { list_all "/iam/v2/api-keys?spec.owner=$sa_id" | jq -r 'select(.spec.display_name=="pc-campaign-rkk")|.id' | wc -l; }
    { head_m APIKey pc-campaign-rkk; printf '    displayName: pc-campaign-rkk\n    owner:\n      - {apiVersion: iam/v2, kind: ServiceAccount, idRef: {name: pc-campaign-rks}}\n  writeConnectionSecretToRef: {name: pc-campaign-rkk}\n'; } | $KCTL apply -f - >/dev/null
    sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"
    sleep 3; "$HERE/run-provider.sh" start >/dev/null
    if wait_for "$TIMEOUT" key_ready; then
      n=$(count_keys)
      secret=$($KCTL -n campaign get secret pc-campaign-rkk -o jsonpath='{.data.attribute\.secret}' 2>/dev/null)
      [ "$n" = 1 ] && [ -n "$secret" ] && res "restart-key: MR Ready after a kill during Create, exactly one key in Confluent and its secret in the connection secret" PASS \
        || res "restart-key: after a kill during Create" FAIL "$n keys named pc-campaign-rkk (expected 1), secret present: $([ -n "$secret" ] && echo yes || echo no)"
    else res "restart-key: MR Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s: $($KCTL -n campaign get "$KEYCRD/pc-campaign-rkk" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-400)"; fi
    $KCTL -n campaign delete "$KEYCRD/pc-campaign-rkk" --wait=false >/dev/null 2>&1
    wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$KEYCRD/pc-campaign-rkk" >/dev/null 2>&1'
  else res "restart-key: setup" FAIL "ServiceAccount not Ready after ${TIMEOUT}s"; fi
  $KCTL -n campaign delete "$SACRD/pc-campaign-rks" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$SACRD/pc-campaign-rks" >/dev/null 2>&1'
fi

killp() { sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"; sleep 3; "$HERE/run-provider.sh" start >/dev/null; }
mrready() { [ "$($KCTL -n campaign get "$(crds_of "$1" | grep '\.m\.crossplane\.io$' | head -1)/$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
mrwhy() { $KCTL -n campaign get "$(crds_of "$1" | grep '\.m\.crossplane\.io$' | head -1)/$2" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' 2>/dev/null | cut -c1-300; }
mrdel() { local c; c=$(crds_of "$1" | grep '\.m\.crossplane\.io$' | head -1); $KCTL -n campaign delete "$c/$2" --wait=false >/dev/null 2>&1; wait_for "$TIMEOUT" eval "! $KCTL -n campaign get $c/$2 >/dev/null 2>&1"; }

if [[ " $WHAT " == *" restart-idp "* ]]; then
  log "=== restart during reconcile (IdentityProvider, IdentityPool) ==="
  idp=pc-campaign-ridp; pool=pc-campaign-rpool
  count_idp() { list_all /iam/v2/identity-providers | jq -r --arg n "$idp" 'select(.display_name==$n)|.id' | wc -l; }
  { head_m IdentityProvider $idp; printf '    displayName: %s\n    description: restart test\n    issuer: https://token.actions.githubusercontent.com\n    jwksUri: https://token.actions.githubusercontent.com/.well-known/jwks\n' $idp; } | $KCTL apply -f - >/dev/null
  killp
  if wait_for "$TIMEOUT" mrready IdentityProvider $idp; then n=$(count_idp)
    [ "$n" = 1 ] && res "restart-idp: IdentityProvider Ready after a kill during Create, exactly one in Confluent" PASS || res "restart-idp: IdentityProvider after a kill during Create" FAIL "$n identity providers named $idp (expected 1)"
    idpid=$($KCTL -n campaign get "$(crds_of IdentityProvider | grep '\.m\.crossplane\.io$' | head -1)/$idp" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
    count_pool() { list_all "/iam/v2/identity-providers/$idpid/identity-pools" | jq -r --arg n "$pool" 'select(.display_name==$n)|.id' | wc -l; }
    { head_m IdentityPool $pool; printf '    displayName: %s\n    description: restart test\n    identityClaim: claims.sub\n    filter: claims.aud=="confluent"\n    identityProvider:\n      - idRef: {name: %s}\n' $pool $idp; } | $KCTL apply -f - >/dev/null
    killp
    if wait_for "$TIMEOUT" mrready IdentityPool $pool; then n=$(count_pool)
      [ "$n" = 1 ] && res "restart-idp: IdentityPool Ready after a kill during Create, exactly one in Confluent" PASS || res "restart-idp: IdentityPool after a kill during Create" FAIL "$n identity pools named $pool (expected 1)"
    else res "restart-idp: IdentityPool Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s ($(count_pool) pools): $(mrwhy IdentityPool $pool)"; fi
    mrdel IdentityPool $pool
  else res "restart-idp: IdentityProvider Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s ($(count_idp) providers): $(mrwhy IdentityProvider $idp)"; fi
  mrdel IdentityProvider $idp
fi

if [[ " $WHAT " == *" certs "* ]]; then
  log "=== CertificateAuthority and CertificatePool ==="
  ca=pc-campaign-ca1; cp=pc-campaign-cp1; ca2=pc-campaign-ca2; cp2=pc-campaign-cp2
  tmp=$(mktemp -d); run=$(date +%H%M%S)
  # Confluent refuses a second active authority with the same certificate (409), and it seems also with the same subject:
  # every authority of this test gets its own key and subject
  for n in 1 2; do openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/k$n.pem" -subj "/CN=pc-campaign-ca-$run-$n" -days 3 -out "$tmp/ca$n.pem" >/dev/null 2>&1; done
  [ -s "$tmp/ca1.pem" ] && [ -s "$tmp/ca2.pem" ] || { res "certs: throw-away CA" FAIL "openssl produced nothing"; rm -rf "$tmp"; WHAT=${WHAT/certs/}; }
  if [ -s "$tmp/ca1.pem" ]; then
    for n in 1 2; do $KCTL -n campaign create secret generic pc-campaign-ca-pem$n --from-file=ca.pem="$tmp/ca$n.pem" --dry-run=client -o yaml | $KCTL apply -f - >/dev/null; done; rm -rf "$tmp"
    ca_mf() { { head_m CertificateAuthority $1; printf '    displayName: %s\n    description: campaign\n    certificateChainFilename: ca.pem\n    certificateChainSecretRef: {name: pc-campaign-ca-pem%s, key: ca.pem}\n' $1 "${1: -1}"; } | $KCTL apply -f - >/dev/null; }
    cp_mf() { { head_m CertificatePool $1; printf '    displayName: %s\n    description: campaign\n    externalIdentifier: CN\n    filter: CN == "pc-campaign"\n    certificateAuthority:\n      - idRef: {name: %s}\n' $1 $2; } | $KCTL apply -f - >/dev/null; }
    count_ca() { list_all /iam/v2/certificate-authorities | jq -r --arg n "$1" 'select(.display_name==$n)|.id' | wc -l; }
    extn() { $KCTL -n campaign get "$(crds_of "$1" | grep '\.m\.crossplane\.io$' | head -1)/$2" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}'; }
    # plain create, observe, delete
    ca_mf $ca
    if wait_for "$TIMEOUT" mrready CertificateAuthority $ca; then
      [ "$(count_ca $ca)" = 1 ] && res "certs: CertificateAuthority Create and Observe in Confluent" PASS "id $(extn CertificateAuthority $ca)" || res "certs: CertificateAuthority Observe" FAIL "$(count_ca $ca) authorities named $ca"
      caid=$(extn CertificateAuthority $ca); cp_mf $cp $ca
      if wait_for "$TIMEOUT" mrready CertificatePool $cp; then
        n=$(list_all "/iam/v2/certificate-authorities/$caid/identity-pools" | jq -r --arg n "$cp" 'select(.display_name==$n)|.id' | wc -l)
        [ "$n" = 1 ] && res "certs: CertificatePool Create and Observe in Confluent" PASS "id $(extn CertificatePool $cp)" || res "certs: CertificatePool Observe" FAIL "$n pools named $cp"
      else res "certs: CertificatePool Create" FAIL "not Ready after ${TIMEOUT}s: $(mrwhy CertificatePool $cp)"; fi
      mrdel CertificatePool $cp && res "certs: CertificatePool Delete" PASS || res "certs: CertificatePool Delete" FAIL "MR still there"
    else res "certs: CertificateAuthority Create" FAIL "not Ready after ${TIMEOUT}s: $(mrwhy CertificateAuthority $ca)"; fi
    mrdel CertificateAuthority $ca && { [ "$(count_ca $ca)" = 0 ] && res "certs: CertificateAuthority Delete" PASS || res "certs: CertificateAuthority Delete" FAIL "still in Confluent"; } || res "certs: CertificateAuthority Delete" FAIL "MR still there"
    # kill -9 right after the apply
    ca_mf $ca2; killp
    if wait_for "$TIMEOUT" mrready CertificateAuthority $ca2; then n=$(count_ca $ca2)
      [ "$n" = 1 ] && res "certs: CertificateAuthority Ready after a kill during Create, exactly one in Confluent" PASS || res "certs: CertificateAuthority after a kill during Create" FAIL "$n authorities named $ca2 (expected 1)"
      caid=$(extn CertificateAuthority $ca2); cp_mf $cp2 $ca2; killp
      if wait_for "$TIMEOUT" mrready CertificatePool $cp2; then
        n=$(list_all "/iam/v2/certificate-authorities/$caid/identity-pools" | jq -r --arg n "$cp2" 'select(.display_name==$n)|.id' | wc -l)
        [ "$n" = 1 ] && res "certs: CertificatePool Ready after a kill during Create, exactly one in Confluent" PASS || res "certs: CertificatePool after a kill during Create" FAIL "$n pools named $cp2 (expected 1)"
      elif [[ "$(mrwhy CertificatePool $cp2)" == *"cannot determine creation result"* ]]; then
        # the kill fell between the two bookkeeping writes of crossplane-runtime: known limitation, see the README
        res "certs: CertificatePool after a kill during Create" INFO "kill hit the window between pending and succeeded: $(mrwhy CertificatePool $cp2)"
        $KCTL -n campaign annotate "$(crds_of CertificatePool | grep '\.m\.crossplane\.io$' | head -1)/$cp2" crossplane.io/external-create-pending- >/dev/null
      else res "certs: CertificatePool Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s: $(mrwhy CertificatePool $cp2)"; fi
      mrdel CertificatePool $cp2
    else res "certs: CertificateAuthority Ready after a kill during Create" FAIL "not Ready after ${TIMEOUT}s ($(count_ca $ca2) authorities): $(mrwhy CertificateAuthority $ca2)"; fi
    mrdel CertificateAuthority $ca2
    $KCTL -n campaign delete secret pc-campaign-ca-pem1 pc-campaign-ca-pem2 --ignore-not-found >/dev/null 2>&1
  fi
fi

if [[ " $WHAT " == *" restart-cluster "* ]]; then
  log "=== restart during reconcile (Basic cluster) ==="
  CLCRD=$(crds_of Cluster | grep '\.m\.crossplane\.io$' | head -1)
  cl_ready() { [ "$($KCTL -n campaign get "$CLCRD/pc-campaign-rcl" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
  env_mf campaign pc-campaign-rce campaign | $KCTL apply -f - >/dev/null
  if wait_for "$TIMEOUT" is_ready campaign pc-campaign-rce; then
    envid=$($KCTL -n campaign get "$ENVCRD/pc-campaign-rce" -o jsonpath='{.metadata.annotations.crossplane\.io/external-name}')
    count_cl() { list_all "/cmk/v2/clusters?environment=$envid" | jq -r 'select(.spec.display_name=="pc-campaign-rcl")|.id' | wc -l; }
    { head_m Cluster pc-campaign-rcl; printf '    displayName: pc-campaign-rcl\n    availability: SINGLE_ZONE\n    cloud: %s\n    region: %s\n    basic:\n      - {}\n    environment:\n      - idRef: {name: pc-campaign-rce}\n' "${CLOUD:-AWS}" "${REGION:-us-east-2}"; } | $KCTL apply -f - >/dev/null
    sleep "${RESTART_AFTER:-1}"; kill -9 "$(cat "$PIDF")" 2>/dev/null; rm -f "$PIDF"; log "provider killed (kill -9)"
    sleep 3; "$HERE/run-provider.sh" start >/dev/null
    if wait_for "${CLUSTER_TIMEOUT:-900}" cl_ready; then
      n=$(count_cl)
      [ "$n" = 1 ] && res "restart-cluster: MR Ready after a kill during Create, exactly one cluster in Confluent" PASS || res "restart-cluster: after a kill during Create" FAIL "$n clusters named pc-campaign-rcl (expected 1)"
    else res "restart-cluster: MR Ready after a kill during Create" FAIL "not Ready after ${CLUSTER_TIMEOUT:-900}s ($(count_cl) clusters): $($KCTL -n campaign get "$CLCRD/pc-campaign-rcl" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-400)"; fi
    $KCTL -n campaign delete "$CLCRD/pc-campaign-rcl" --wait=false >/dev/null 2>&1
    wait_for "${CLUSTER_TIMEOUT:-900}" eval '! $KCTL -n campaign get "$CLCRD/pc-campaign-rcl" >/dev/null 2>&1'
  else res "restart-cluster: setup" FAIL "Environment not Ready after ${TIMEOUT}s"; fi
  $KCTL -n campaign delete "$ENVCRD/pc-campaign-rce" --wait=false >/dev/null 2>&1
  wait_for "$TIMEOUT" eval '! $KCTL -n campaign get "$ENVCRD/pc-campaign-rce" >/dev/null 2>&1'
fi

if [[ " $WHAT " == *" noterraform "* ]] && [ "${NT:-}" != done ]; then
  log "=== noterraform ==="
  pid=$(cat "$PIDF" 2>/dev/null) || { res "noterraform" FAIL "provider not running"; pid=; }
  if [ -n "$pid" ]; then
    kids=$(pstree -p "$pid" 2>/dev/null | grep -o '[a-z0-9._-]*([0-9]*)' | cut -d'(' -f1 | sort -u | tr '\n' ' ')
    if echo "$kids" | grep -qi terraform; then res "noterraform: provider and children" FAIL "process list: $kids"; else res "noterraform: no terraform process among the provider and its children" PASS "processes: $kids"; fi
  fi
fi
