#!/usr/bin/env bash
# Creates the credentials Secrets and the two ProviderConfigs of the campaign:
#   cluster scope: Secret crossplane-system/confluent-provider-config, ProviderConfig "default"
#   namespaced:    Secret campaign/confluent-credentials,              ProviderConfig campaign/campaign
# The key comes from CONFLUENT_CLOUD_API_KEY / CONFLUENT_CLOUD_API_SECRET and is never printed.
# CONFLUENT_ENDPOINT (rehearsal against the mock only) is added as "endpoint".
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
CREDS=$(jq -n --arg k "$CONFLUENT_CLOUD_API_KEY" --arg s "$CONFLUENT_CLOUD_API_SECRET" --arg e "${CONFLUENT_ENDPOINT:-}" \
  '{cloud_api_key:$k, cloud_api_secret:$s} + (if $e == "" then {} else {endpoint:$e} end)')
for ns in crossplane-system campaign; do $KCTL get ns "$ns" >/dev/null 2>&1 || $KCTL create ns "$ns" >/dev/null; done
# the JSON goes in on stdin, not as an argument, so it is not visible in the process list
secret() { printf '%s' "$CREDS" | $KCTL -n "$1" create secret generic "$2" --from-file=credentials=/dev/stdin --dry-run=client -o yaml | $KCTL apply -f - >/dev/null; }
secret crossplane-system confluent-provider-config
secret campaign confluent-credentials
$KCTL apply -f - >/dev/null <<'YAML'
apiVersion: confluent.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {name: default}
spec:
  credentials:
    source: Secret
    secretRef: {namespace: crossplane-system, name: confluent-provider-config, key: credentials}
---
apiVersion: confluent.m.crossplane.io/v1beta1
kind: ProviderConfig
metadata: {name: campaign, namespace: campaign}
spec:
  credentials:
    source: Secret
    secretRef: {namespace: campaign, name: confluent-credentials, key: credentials}
YAML
log "secrets and ProviderConfigs are in place (context: $($KCTL config current-context))"
