#!/usr/bin/env bash
# Runs one block through the recording proxy and puts everything back afterwards.
#
#   record-run.sh block2 namespaced        (any: block1|block2, cluster|namespaced|both)
#
# Needs what the block needs (KUBECONFIG, CONFLUENT_CLOUD_API_KEY/SECRET, CLUSTER_PRICE_PER_HOUR for block2).
# Steps: stop the provider, start the proxy on 127.0.0.1:18990, write the credentials with the proxy as
# "endpoint", start the provider with REHEARSAL=1 (the only way it honours the endpoint), run the block.
# At the end, also after an error or Ctrl-C: stop the proxy, write the credentials WITHOUT endpoint, restart
# the provider WITHOUT REHEARSAL. Only the Cloud API is recorded; Kafka REST and Schema Registry go direct.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); . "$HERE/lib.sh"; need_creds
BLOCK=${1:?block1 or block2}; SCOPE=${2:-cluster}
case $BLOCK in block1|block2) ;; *) echo "block1 or block2" >&2; exit 2;; esac
PORT=18990; PROXY=
trap '' PIPE
restore() {
  trap - EXIT; log "=== restoring: proxy off, credentials without endpoint, provider without REHEARSAL ==="
  [ -z "$PROXY" ] || kill "$PROXY" 2>/dev/null
  "$HERE/run-provider.sh" stop || true
  CONFLUENT_ENDPOINT= "$HERE/setup-credentials.sh" >/dev/null && log "credentials: endpoint removed" || log "WARNING: setup-credentials failed, run it by hand"
  "$HERE/run-provider.sh" start || log "WARNING: provider not restarted"
  log "recording: $(ls -t "$HOME"/.local/state/pc-campaign/recordings/*.jsonl 2>/dev/null | head -1)"
}
trap restore EXIT; trap 'exit 130' INT TERM

"$HERE/run-provider.sh" stop || true
python3 -I "$HERE/record-proxy.py" $PORT >/dev/null 2>&1 & PROXY=$!
for _ in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.5; done
kill -0 "$PROXY" 2>/dev/null || { echo "proxy did not start" >&2; exit 1; }
export CONFLUENT_ENDPOINT=http://127.0.0.1:$PORT
"$HERE/setup-credentials.sh" >/dev/null || { echo "setup-credentials failed" >&2; exit 1; }
REHEARSAL=1 "$HERE/run-provider.sh" start || exit 1
sleep 5
"$HERE/$BLOCK.sh" "$SCOPE"; rc=$?
exit $rc
