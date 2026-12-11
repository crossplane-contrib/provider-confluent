#!/usr/bin/env bash
# Removes everything the campaign created and proves that nothing is left.
#
#   1. deletes every managed resource labelled pc-campaign=true (both scopes),
#      layer by layer, and waits until the provider has removed them
#   2. asks the Confluent API for objects whose display name starts with
#      "pc-campaign" (environments, service accounts, API keys, identity
#      providers and pools, certificate authorities and pools, clusters). Anything found is an orphan: it is
#      listed and the script exits 1.
#
# --delete-orphans   delete the orphans through the API (only objects whose
#                    display name starts with "pc-campaign", nothing else)
#
# The provider must be running, otherwise the finalizers never finish.
# Needs: KUBECONFIG, CONFLUENT_CLOUD_API_KEY, CONFLUENT_CLOUD_API_SECRET, jq, curl.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
DELETE_ORPHANS=0; [ "${1:-}" = --delete-orphans ] && DELETE_ORPHANS=1
TIMEOUT=${CLEANUP_TIMEOUT:-900}
LAYERS=("KafkaACL KafkaTopic Schema ClusterConfig CertificatePool" "IdentityPool APIKey RoleBinding CertificateAuthority"
        "IdentityProvider Cluster" "ServiceAccount" "Environment")

# --- 1. managed resources ------------------------------------------------------
for layer in "${LAYERS[@]}"; do
  # shellcheck disable=SC2046
  crds=$(crds_of $layer | paste -sd, -)
  [ -n "$crds" ] || continue
  left() { $KCTL get "$crds" -A -l "$LABEL" -o name 2>/dev/null | wc -l; }
  [ "$(left)" = 0 ] && continue
  log "deleting: $layer ($(left) resources)"
  $KCTL delete "$crds" -A -l "$LABEL" --wait=false >/dev/null
  if ! wait_for "$TIMEOUT" eval '[ "$(left)" = 0 ]'; then
    log "STILL THERE after ${TIMEOUT}s (is the provider running?):"; $KCTL get "$crds" -A -l "$LABEL" -o name; exit 2
  fi
done
log "all labelled managed resources are gone"

# --- 2. orphans in Confluent ----------------------------------------------------
ORPHANS=$(mktemp); trap 'rm -f "$ORPHANS"' EXIT
mine() { jq -c --arg p "$PREFIX" 'select((.display_name // .spec.display_name // "") | startswith($p))'; }
add() { # add KIND PATH_OF_ITEM [JQ_NAME] : reads items from stdin, appends "kind<TAB>path<TAB>name"
  jq -r --arg k "$1" --arg base "$2" '[$k, ($base + .id), (.display_name // .spec.display_name)] | @tsv'; }
STRICT=1 list_all /org/v2/environments | mine | add environment /org/v2/environments/ >> "$ORPHANS"
STRICT=1 list_all /iam/v2/service-accounts | mine | add service-account /iam/v2/service-accounts/ >> "$ORPHANS"
STRICT=1 list_all /iam/v2/api-keys | mine | add api-key /iam/v2/api-keys/ >> "$ORPHANS"
IDPS=$(list_all /iam/v2/identity-providers | mine)
if [ -n "$IDPS" ]; then
  printf '%s\n' "$IDPS" | add identity-provider /iam/v2/identity-providers/ >> "$ORPHANS"
  for idp in $(printf '%s\n' "$IDPS" | jq -r .id); do
    list_all "/iam/v2/identity-providers/$idp/identity-pools" | add identity-pool "/iam/v2/identity-providers/$idp/identity-pools/" >> "$ORPHANS"
  done
fi
CAS=$(list_all /iam/v2/certificate-authorities | mine)
if [ -n "$CAS" ]; then
  printf '%s\n' "$CAS" | add certificate-authority /iam/v2/certificate-authorities/ >> "$ORPHANS"
  for ca in $(printf '%s\n' "$CAS" | jq -r .id); do
    list_all "/iam/v2/certificate-authorities/$ca/identity-pools" | add certificate-pool "/iam/v2/certificate-authorities/$ca/identity-pools/" >> "$ORPHANS"
  done
fi
list_all /org/v2/environments | mine | jq -r .id | while read -r env; do
  list_all "/cmk/v2/clusters?environment=$env" | add cluster /cmk/v2/clusters/ | sed "s/\$/?environment=$env/" >> "$ORPHANS"
done

if [ ! -s "$ORPHANS" ]; then log "CLEAN: no object with prefix '$PREFIX' in Confluent"; exit 0; fi
log "ORPHANS in Confluent (display name starts with '$PREFIX'):"
column -t -s$'\t' "$ORPHANS" | sed 's/^/  /'
[ $DELETE_ORPHANS = 1 ] || { log "run with --delete-orphans to remove them"; exit 1; }
# dependency order: clusters, pools, API keys, identity providers, certificate authorities, service accounts, environments
for kind in cluster identity-pool certificate-pool api-key identity-provider certificate-authority service-account environment; do
  awk -F'\t' -v k=$kind '$1==k {print $2}' "$ORPHANS" | while read -r path; do
    log "deleting $kind $path"; api DELETE "$path" >/dev/null || [ $? = 44 ] || log "  failed"
  done
done
log "re-run without --delete-orphans to verify"; exit 1
