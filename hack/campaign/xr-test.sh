#!/usr/bin/env bash
# Composition test: one XR creates Environment, ServiceAccount, RoleBinding and APIKey. The RoleBinding finds its
# principal and the APIKey its owner with matchControllerRef, the RoleBinding gets the CRN of the Environment from
# a patch. Free: Block 1 resources only. Writes results/xr-<time>.md.
#
#   xr-test.sh [cluster|namespaced|both]      (default both)
#   INSTALL_CROSSPLANE=1                      install Crossplane (helm) and the function if they are missing;
#                                             without it the script stops when Crossplane is not there
#   CROSSPLANE_VERSION=2.5.0   FUNCTION_PACKAGE=xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform:v0.9.0
#
# Needs what block1.sh needs. The provider may run as a host process or as a package in the cluster.
# Always ends with cleanup.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
SCOPES=${1:-both}; [ "$SCOPES" = both ] && SCOPES="cluster namespaced"
TIMEOUT=${BLOCK_TIMEOUT:-420}; CPV=${CROSSPLANE_VERSION:-2.5.0}
FN=${FUNCTION_PACKAGE:-xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform:v0.9.0}
HELM=${HELM:-helm}
OUT=$HERE/results/xr-$(date +%Y%m%d-%H%M%S).md; mkdir -p "$HERE/results"; FAILED=0
printf '| Check | Scope | Result | Note |\n|---|---|---|---|\n' > "$OUT"
res() { printf '| %s | %s | %s | %s |\n' "$1" "$2" "$3" "${4:-}" >> "$OUT"; log "$3  $1 ($2) ${4:-}"; [ "$3" != FAIL ] || FAILED=1; }
trap '"$HERE/cleanup.sh" || FAILED=1; log "table: $OUT"; exit $FAILED' EXIT; trap 'exit 130' INT TERM
ORG=${CONFLUENT_ORG_ID:-$(api GET /org/v2/organizations 2>/dev/null | jq -r '.data[0].id // empty')}
[ -n "$ORG" ] || { echo "organization id unknown: export CONFLUENT_ORG_ID" >&2; exit 1; }

# --- Crossplane and the function --------------------------------------------------------------------------------
if ! $KCTL -n crossplane-system get deploy crossplane >/dev/null 2>&1; then
  [ "${INSTALL_CROSSPLANE:-0}" = 1 ] || { echo "Crossplane is not installed in $($KCTL config current-context); run with INSTALL_CROSSPLANE=1" >&2; exit 1; }
  log "installing Crossplane $CPV"
  $HELM repo add crossplane-stable https://charts.crossplane.io/stable >/dev/null 2>&1; $HELM repo update >/dev/null 2>&1
  $HELM install crossplane crossplane-stable/crossplane --namespace crossplane-system --create-namespace --version "$CPV" --wait --timeout ${HELM_TIMEOUT:-5m} >/dev/null \
    && res "Crossplane $CPV installed" - PASS || { res "Crossplane install" - FAIL; $KCTL -n crossplane-system get pods 2>&1 | head -8; $KCTL -n crossplane-system logs deploy/crossplane -c crossplane-init --tail 12 2>&1 | cut -c1-300; $KCTL -n crossplane-system get events --sort-by=.lastTimestamp 2>&1 | tail -6 | cut -c1-250; exit 1; }
fi
# Crossplane may manage the Confluent kinds even when the provider is not installed as a package
$KCTL apply -f - >/dev/null <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: pc-campaign-compose-confluent, labels: {rbac.crossplane.io/aggregate-to-crossplane: "true"}}
rules:
  - apiGroups: [confluent.crossplane.io, confluent.m.crossplane.io]
    resources: ["*"]
    verbs: ["*"]
YAML
$KCTL apply -f - >/dev/null <<YAML
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata: {name: function-patch-and-transform}
spec: {package: $FN}
YAML
if $KCTL wait function.pkg.crossplane.io/function-patch-and-transform --for=condition=Healthy --timeout=300s >/dev/null 2>&1; then res "function-patch-and-transform healthy" - PASS "$FN"
else res "function-patch-and-transform healthy" - FAIL "not Healthy after 300s"; exit 1; fi

cond() { $KCTL "$@" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
run_scope() {
  local s=$1 api kind plural name target ns=() nsflag=() plur
  if [ "$s" = cluster ]; then api=confluent.crossplane.io; kind=ClusterCampaignStack; plural=clustercampaignstacks; name=pc-campaign-xr-cs
  else api=confluent.m.crossplane.io; kind=CampaignStack; plural=campaignstacks; name=pc-campaign-xr-ns; nsflag=(-n campaign); fi
  log "=== scope: $s ==="
  "$HERE/xr/gen.sh" "$s" | $KCTL apply -f - >/dev/null || { res "XRD and Composition applied" "$s" FAIL; return; }
  $KCTL wait "xrd/$plural.campaign.pc.example.org" --for=condition=Established --timeout=120s >/dev/null 2>&1 || { res "XRD established" "$s" FAIL; return; }
  res "XRD and Composition applied" "$s" PASS
  target="$plural.campaign.pc.example.org/$name"
  sleep 3
  { printf 'apiVersion: campaign.pc.example.org/v1alpha1\nkind: %s\nmetadata:\n  name: %s\n' "$kind" "$name"
    [ "$s" = namespaced ] && printf '  namespace: campaign\n'
    printf '  labels: {pc-campaign: "true"}\nspec:\n  organizationId: %s\n' "$ORG"; } | $KCTL apply -f - >/dev/null || { res "XR created" "$s" FAIL; return; }
  xr_ready() { [ "$(cond "${nsflag[@]}" get "$target")" = True ]; }
  if wait_for "$TIMEOUT" xr_ready; then res "XR Ready (all four composed resources Ready)" "$s" PASS
  else res "XR Ready" "$s" FAIL "$($KCTL "${nsflag[@]}" get "$target" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' | cut -c1-300)"; fi
  # the selectors did their work
  local sa_id env_id rb_p key_o kget
  kget() { $KCTL "${nsflag[@]}" get "$1.$api" -l crossplane.io/composite="$name" -o jsonpath="$2" 2>/dev/null; }
  sa_id=$(kget serviceaccounts '{.items[0].metadata.annotations.crossplane\.io/external-name}')
  env_id=$(kget environments '{.items[0].metadata.annotations.crossplane\.io/external-name}')
  rb_p=$(kget rolebindings '{.items[0].spec.forProvider.principal}')
  key_o=$(kget apikeys '{.items[0].spec.forProvider.owner[0].id}')
  [ -n "$sa_id" ] && [ "$rb_p" = "User:$sa_id" ] && res "RoleBinding principalSelector.matchControllerRef resolved to the ServiceAccount" "$s" PASS || res "RoleBinding principalSelector.matchControllerRef" "$s" FAIL "principal='$rb_p' ServiceAccount='$sa_id'"
  [ -n "$sa_id" ] && [ "$key_o" = "$sa_id" ] && res "APIKey owner.idSelector.matchControllerRef resolved to the ServiceAccount" "$s" PASS || res "APIKey owner.idSelector.matchControllerRef" "$s" FAIL "owner='$key_o' ServiceAccount='$sa_id'"
  local crn; crn=$(kget rolebindings '{.items[0].spec.forProvider.crnPattern}')
  [ -n "$env_id" ] && [[ "$crn" == *"environment=$env_id" ]] && res "RoleBinding crnPattern patched from the Environment id" "$s" PASS || res "RoleBinding crnPattern patch" "$s" FAIL "crnPattern='$crn' environment='$env_id'"
  local rbid; rbid=$(kget rolebindings '{.items[0].metadata.annotations.crossplane\.io/external-name}')
  if [ -n "$rbid" ] && api GET "/iam/v2/role-bindings/$rbid" | jq -e --arg p "User:$sa_id" '.principal == $p' >/dev/null; then res "role binding in Confluent has the ServiceAccount as principal" "$s" PASS
  else res "role binding in Confluent" "$s" FAIL "principal differs or object missing"; fi
  # delete: the XR takes the composed resources with it
  $KCTL "${nsflag[@]}" delete "$target" --wait=false >/dev/null 2>&1
  xr_gone() { ! $KCTL "${nsflag[@]}" get "$target" >/dev/null 2>&1; }
  if wait_for "$TIMEOUT" xr_gone; then res "XR deleted, composed resources gone" "$s" PASS; else res "XR deleted" "$s" FAIL "still there after ${TIMEOUT}s"; fi
  api GET "/org/v2/environments/$env_id" >/dev/null; [ $? = 44 ] && res "Environment gone in Confluent" "$s" PASS || res "Environment gone in Confluent" "$s" FAIL
}
for s in $SCOPES; do run_scope "$s"; done
exit $FAILED
