#!/usr/bin/env bash
# Block 1 of the test campaign: Environment, ServiceAccount, APIKey (cloud key),
# RoleBinding, IdentityProvider, IdentityPool. All of them are free as far as we
# know (prices not verified). Runs the six checks of the test matrix for each,
# in the cluster-scoped and the namespaced API group, and writes a Markdown
# table to results/block1-<time>.md (no secrets in it).
#
#   Create      MR Ready and Synced, object exists in Confluent with the right name
#   Observe     status.atProvider matches the API, stays Ready and Synced
#   Update      a changed field arrives in Confluent, the id stays the same (no recreate)
#   References  *Ref fields resolve (RoleBinding principal, APIKey owner, IdentityPool provider)
#   Import      an object created through the API is adopted with crossplane.io/external-name, unchanged
#   Delete      MR gone, object gone in Confluent
#
# Usage: block1.sh [cluster|namespaced|both]    (default both)
# Needs: KUBECONFIG, CONFLUENT_CLOUD_API_KEY, CONFLUENT_CLOUD_API_SECRET, the provider running
# (run-provider.sh start), setup-credentials.sh done, jq, curl.
# Optional: CONFLUENT_ORG_ID (otherwise read from the API).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
SCOPES=${1:-both}; [ "$SCOPES" = both ] && SCOPES="cluster namespaced"
TIMEOUT=${BLOCK_TIMEOUT:-300}
OUT=$HERE/results/block1-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"
FAILED=0
printf '| Resource | Scope | Check | Result | Note |\n|---|---|---|---|---|\n' > "$OUT"
res() { # res KIND SCOPE CHECK PASS|FAIL [NOTE]
  printf '| %s | %s | %s | %s | %s |\n' "$1" "$2" "$3" "$4" "${5:-}" >> "$OUT"
  log "$4  $1 ($2) $3 ${5:-}"; [ "$4" = PASS ] || FAILED=1; }

ORG=${CONFLUENT_ORG_ID:-$(api GET /org/v2/organizations 2>/dev/null | jq -r '.data[0].id // empty')}
[ -n "$ORG" ] || { echo "organization id unknown: export CONFLUENT_ORG_ID" >&2; exit 1; }

# --- manifests ----------------------------------------------------------------
head_of() { # head_of SCOPE KIND NAME
  if [ "$1" = cluster ]; then printf 'apiVersion: confluent.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  labels: {pc-campaign: "true"}\n' "$2" "$3"
  else printf 'apiVersion: confluent.m.crossplane.io/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n  namespace: campaign\n  labels: {pc-campaign: "true"}\nspec:\n  providerConfigRef: {kind: ProviderConfig, name: campaign}\n' "$2" "$3"; fi; }
body() { [ "$1" = cluster ] && printf 'spec:\n' || true; }
secret_ref() { [ "$1" = cluster ] && printf '  writeConnectionSecretToRef: {namespace: crossplane-system, name: %s}\n' "$2" || printf '  writeConnectionSecretToRef: {name: %s}\n' "$2"; }
manifest() { # manifest SCOPE KIND [EXTRA]  (SCOPE cluster|namespaced)
  local s=$1 sfx; sfx=$([ "$1" = cluster ] && echo cs || echo ns)
  case $2 in
    Environment) head_of "$s" Environment "$PREFIX-env-$sfx"; body "$s"
      printf '  forProvider:\n    displayName: %s\n    streamGovernance:\n      - package: ESSENTIALS\n' "$PREFIX-env-$sfx" ;;
    ServiceAccount) head_of "$s" ServiceAccount "$PREFIX-sa-$sfx"; body "$s"
      printf '  forProvider:\n    displayName: %s\n    description: Test Service Account for provider-confluent\n' "$PREFIX-sa-$sfx" ;;
    APIKey) head_of "$s" APIKey "$PREFIX-apikey-$sfx"; body "$s"
      printf '  forProvider:\n    displayName: %s\n    description: Cloud API key of the campaign\n    owner:\n      - apiVersion: iam/v2\n        kind: ServiceAccount\n        idRef: {name: %s}\n' "$PREFIX-apikey-$sfx" "$PREFIX-sa-$sfx"
      secret_ref "$s" "$PREFIX-apikey-$sfx" ;;
    RoleBinding) head_of "$s" RoleBinding "$PREFIX-rb-$sfx"; body "$s"
      printf '  forProvider:\n    roleName: EnvironmentAdmin\n    crnPattern: crn://confluent.cloud/organization=%s/environment=%s\n    principalRef: {name: %s}\n' "$ORG" "$3" "$PREFIX-sa-$sfx" ;;
    IdentityProvider) head_of "$s" IdentityProvider "$PREFIX-idp-$sfx"; body "$s"
      printf '  forProvider:\n    displayName: %s\n    description: Test Identity Provider for provider-confluent\n    issuer: https://token.actions.githubusercontent.com\n    jwksUri: https://token.actions.githubusercontent.com/.well-known/jwks\n' "$PREFIX-idp-$sfx" ;;
    IdentityPool) head_of "$s" IdentityPool "$PREFIX-pool-$sfx"; body "$s"
      printf '  forProvider:\n    displayName: %s\n    description: Test Identity Pool for provider-confluent\n    identityClaim: claims.sub\n    filter: claims.aud=="confluent"\n    identityProvider:\n      - idRef: {name: %s}\n' "$PREFIX-pool-$sfx" "$PREFIX-idp-$sfx" ;;
  esac; }

# --- helpers --------------------------------------------------------------------
crd() { # crd SCOPE KIND -> CRD name of that kind in the group of the scope
  if [ "$1" = cluster ]; then crds_of "$2" | grep -v '\.m\.crossplane\.io$' | head -1
  else crds_of "$2" | grep '\.m\.crossplane\.io$' | head -1; fi; }
mr() { local n; n=$(crd "$1" "$2"); if [ "$1" = cluster ]; then echo "$n/$3"; else echo "-n campaign $n/$3"; fi; }
kget() { $KCTL get $(mr "$1" "$2" "$3") -o jsonpath="$4" 2>/dev/null; }   # kget SCOPE KIND NAME JSONPATH
is_ready() { [ "$(kget "$1" "$2" "$3" '{.status.conditions[?(@.type=="Ready")].status}')" = True ] \
          && [ "$(kget "$1" "$2" "$3" '{.status.conditions[?(@.type=="Synced")].status}')" = True ]; }
ext() { kget "$1" "$2" "$3" '{.metadata.annotations.crossplane\.io/external-name}'; }
api_path() { case $1 in Environment) echo /org/v2/environments/$2;; ServiceAccount) echo /iam/v2/service-accounts/$2;;
  APIKey) echo /iam/v2/api-keys/$2;; RoleBinding) echo /iam/v2/role-bindings/$2;; IdentityProvider) echo /iam/v2/identity-providers/$2;; esac; }
apiname() { jq -r '.display_name // .spec.display_name // .principal // empty'; }
ready_all() { local s=$1; shift; local k; for k in "$@"; do is_ready "$s" "$k" "$PREFIX-$(short "$k")-$(sfx "$s")" || return 1; done; }
short() { case $1 in Environment) echo env;; ServiceAccount) echo sa;; APIKey) echo apikey;; RoleBinding) echo rb;; IdentityProvider) echo idp;; IdentityPool) echo pool;; esac; }
sfx() { [ "$1" = cluster ] && echo cs || echo ns; }
name() { echo "$PREFIX-$(short "$2")-$(sfx "$1")"; }

run_scope() {
  local s=$1 k n id env_id idp_id
  log "=== scope: $s ==="
  [ "$s" = namespaced ] && { $KCTL get ns campaign >/dev/null 2>&1 || { echo "run setup-credentials.sh first" >&2; return 1; }; }
  # --- create: the independent ones first, then what needs an id
  for k in Environment ServiceAccount IdentityProvider; do manifest "$s" "$k" | $KCTL apply -f - >/dev/null; done
  manifest "$s" APIKey | $KCTL apply -f - >/dev/null; manifest "$s" IdentityPool | $KCTL apply -f - >/dev/null
  for k in Environment ServiceAccount IdentityProvider APIKey IdentityPool; do
    if wait_for "$TIMEOUT" is_ready "$s" "$k" "$(name "$s" $k)"; then res "$k" "$s" Create PASS
    else res "$k" "$s" Create FAIL "not Ready/Synced after ${TIMEOUT}s: $(kget "$s" "$k" "$(name "$s" $k)" '{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-160)"; fi
  done
  env_id=$(ext "$s" Environment "$(name "$s" Environment)")
  [ -n "$env_id" ] || { res RoleBinding "$s" Create FAIL "environment has no id"; return 1; }
  manifest "$s" RoleBinding "$env_id" | $KCTL apply -f - >/dev/null
  if wait_for "$TIMEOUT" is_ready "$s" RoleBinding "$(name "$s" RoleBinding)"; then res RoleBinding "$s" Create PASS
  else res RoleBinding "$s" Create FAIL "not Ready/Synced after ${TIMEOUT}s: $(kget "$s" RoleBinding "$(name "$s" RoleBinding)" '{.status.conditions[?(@.type=="Synced")].message}' | cut -c1-160)"; fi

  # --- observe: the name in Confluent matches, and nothing drifts for a while
  for k in Environment ServiceAccount APIKey IdentityProvider RoleBinding; do
    id=$(ext "$s" "$k" "$(name "$s" $k)")
    got=$(api GET "$(api_path "$k" "$id")" | apiname)
    if [ "$k" = RoleBinding ]; then [ -n "$got" ] && res "$k" "$s" Observe PASS "principal $got" || res "$k" "$s" Observe FAIL "not found in API ($id)"
    elif [ "$got" = "$(name "$s" $k)" ]; then res "$k" "$s" Observe PASS; else res "$k" "$s" Observe FAIL "API name '$got', expected '$(name "$s" $k)'"; fi
  done
  idp_id=$(ext "$s" IdentityProvider "$(name "$s" IdentityProvider)")
  id=$(ext "$s" IdentityPool "$(name "$s" IdentityPool)")
  got=$(api GET "/iam/v2/identity-providers/$idp_id/identity-pools/$id" | apiname)
  [ "$got" = "$(name "$s" IdentityPool)" ] && res IdentityPool "$s" Observe PASS || res IdentityPool "$s" Observe FAIL "API name '$got'"
  sleep $((${POLL_WAIT:-70}))
  for k in Environment ServiceAccount APIKey IdentityProvider IdentityPool RoleBinding; do
    is_ready "$s" "$k" "$(name "$s" $k)" || res "$k" "$s" Observe FAIL "no longer Ready/Synced after ${POLL_WAIT:-70}s"
  done

  # --- references
  [ -n "$(kget "$s" RoleBinding "$(name "$s" RoleBinding)" '{.spec.forProvider.principal}')" ] && res RoleBinding "$s" References PASS || res RoleBinding "$s" References FAIL "principal not resolved"
  [ -n "$(kget "$s" APIKey "$(name "$s" APIKey)" '{.spec.forProvider.owner[0].id}')" ] && res APIKey "$s" References PASS || res APIKey "$s" References FAIL "owner.id not resolved"
  [ -n "$(kget "$s" IdentityPool "$(name "$s" IdentityPool)" '{.spec.forProvider.identityProvider[0].id}')" ] && res IdentityPool "$s" References PASS || res IdentityPool "$s" References FAIL "identityProvider.id not resolved"

  # --- update: change a field, it must arrive in Confluent and the id must stay
  local env_before=$env_id sa_id; sa_id=$(ext "$s" ServiceAccount "$(name "$s" ServiceAccount)")
  $KCTL patch $(mr "$s" Environment "$(name "$s" Environment)") --type=merge -p "{\"spec\":{\"forProvider\":{\"displayName\":\"$(name "$s" Environment)-v2\"}}}" >/dev/null
  $KCTL patch $(mr "$s" ServiceAccount "$(name "$s" ServiceAccount)") --type=merge -p '{"spec":{"forProvider":{"description":"changed by block1"}}}' >/dev/null
  env_named_v2() { [ "$(api GET "$(api_path Environment "$env_id")" | apiname)" = "$(name "$s" Environment)-v2" ]; }
  sa_changed() { [ "$(api GET "$(api_path ServiceAccount "$sa_id")" | jq -r .description)" = "changed by block1" ]; }
  if wait_for 180 env_named_v2 && [ "$(ext "$s" Environment "$(name "$s" Environment)")" = "$env_before" ]; then res Environment "$s" Update PASS; else res Environment "$s" Update FAIL "name or id wrong in Confluent"; fi
  if wait_for 180 sa_changed && [ "$(ext "$s" ServiceAccount "$(name "$s" ServiceAccount)")" = "$sa_id" ]; then res ServiceAccount "$s" Update PASS; else res ServiceAccount "$s" Update FAIL; fi
  # put the name back so the cleanup prefix still matches and drift stays quiet
  $KCTL patch $(mr "$s" Environment "$(name "$s" Environment)") --type=merge -p "{\"spec\":{\"forProvider\":{\"displayName\":\"$(name "$s" Environment)\"}}}" >/dev/null

  # --- import: objects created through the API are adopted unchanged
  for k in Environment ServiceAccount; do
    local iname="$PREFIX-import-$(short "$k")-$(sfx "$s")" created
    if [ "$k" = Environment ]; then created=$(api POST /org/v2/environments "{\"display_name\":\"$iname\",\"stream_governance\":{\"package\":\"ESSENTIALS\"}}")
    else created=$(api POST /iam/v2/service-accounts "{\"display_name\":\"$iname\",\"description\":\"import test\"}"); fi
    iid=$(jq -r .id <<<"$created")
    [ -n "$iid" ] && [ "$iid" != null ] || { res "$k" "$s" Import FAIL "could not create the object through the API"; continue; }
    { manifest "$s" "$k" | sed -e "s/^  name: .*/  name: $iname/" -e "s/displayName: .*/displayName: $iname/" -e "/^    description:/s/:.*/: import test/" \
        -e "s#^  labels:#  annotations: {crossplane.io/external-name: $iid}\n  labels:#"; } | $KCTL apply -f - >/dev/null
    if wait_for "$TIMEOUT" is_ready "$s" "$k" "$iname"; then
      [ "$(api GET "$(api_path "$k" "$iid")" | apiname)" = "$iname" ] && [ "$(ext "$s" "$k" "$iname")" = "$iid" ] \
        && res "$k" "$s" Import PASS || res "$k" "$s" Import FAIL "name or external-name changed"
    else res "$k" "$s" Import FAIL "not Ready after ${TIMEOUT}s"; fi
    $KCTL delete $(mr "$s" "$k" "$iname") --wait=false >/dev/null
  done

  # --- delete: dependants first
  for k in IdentityPool RoleBinding APIKey IdentityProvider ServiceAccount Environment; do
    id=$(ext "$s" "$k" "$(name "$s" $k)")
    $KCTL delete $(mr "$s" "$k" "$(name "$s" $k)") --wait=false >/dev/null
    gone() { ! $KCTL get $(mr "$s" "$k" "$(name "$s" $k)") >/dev/null 2>&1; }
    if wait_for "$TIMEOUT" gone; then
      p=$([ "$k" = IdentityPool ] && echo "/iam/v2/identity-providers/$idp_id/identity-pools/$id" || api_path "$k" "$id")
      api GET "$p" >/dev/null; rc=$?
      if [ $rc = 44 ]; then res "$k" "$s" Delete PASS
      elif [ $rc = 43 ] && [[ $k = APIKey || $k = RoleBinding ]]; then res "$k" "$s" Delete PASS "the API answers 403, not 404, for the deleted object"
      else res "$k" "$s" Delete FAIL "MR gone but the object is still in Confluent"; fi
    else res "$k" "$s" Delete FAIL "MR still there after ${TIMEOUT}s"; fi
  done
  for k in Environment ServiceAccount; do  # the imported ones were deleted above through their MRs
    iname="$PREFIX-import-$(short "$k")-$(sfx "$s")"
    gone_i() { ! $KCTL get $(mr "$s" "$k" "$iname") >/dev/null 2>&1; }
    wait_for "$TIMEOUT" gone_i && res "$k" "$s" "Delete (imported)" PASS || res "$k" "$s" "Delete (imported)" FAIL "MR still there"
  done
}

for s in $SCOPES; do run_scope "$s"; done
log "=== orphan check ==="
if "$HERE/cleanup.sh"; then res all - "Cleanup" PASS "no orphans in Confluent"; else res all - "Cleanup" FAIL "orphans or leftovers, see output"; fi
log "table: $OUT"; [ $FAILED = 0 ] && log "BLOCK 1: ALL PASS" || log "BLOCK 1: FAILURES, see $OUT"
exit $FAILED
