#!/usr/bin/env bash
# Starts, stops and inspects the provider as a host process against the cluster in KUBECONFIG.
#   run-provider.sh start [path/to/provider]   (default: _output/bin/<os>_<arch>/provider, from make build or go build)
#   run-provider.sh stop | status
#   run-provider.sh logs [N]                   last N lines with secret-looking lines removed (default 60)
# The log file is private (mode 600) and lives in ~/.local/state/pc-campaign/.
# REHEARSAL=1 allows the "endpoint" override for runs against hack/bench/mock.py. Never set it for the real API.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
: "${KUBECONFIG:?set KUBECONFIG to the cluster of the campaign}"
STATE=${XDG_STATE_HOME:-$HOME/.local/state}/pc-campaign; mkdir -p "$STATE"; chmod 700 "$STATE"
PIDF=$STATE/provider.pid LOGF=$STATE/provider.log
alive() { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; }
case ${1:-} in
  start)
    alive && { echo "already running (pid $(cat "$PIDF"))"; exit 0; }
    OS=$(uname -s | tr '[:upper:]' '[:lower:]'); ARCH=$(uname -m); case $ARCH in x86_64) ARCH=amd64;; aarch64) ARCH=arm64;; esac
    BIN=${2:-${PROVIDER_BIN:-$ROOT/_output/bin/${OS}_${ARCH}/provider}}
    [ -x "$BIN" ] || { echo "no provider binary at $BIN (run make build)" >&2; exit 1; }
    umask 077
    ENABLE_ENDPOINT_OVERRIDE=$([ "${REHEARSAL:-0}" = 1 ] && echo true || echo false) \
      setsid nohup "$BIN" --poll "${POLL:-30s}" --max-reconcile-rate 10 --metrics-bind-address "${METRICS_ADDR:-127.0.0.1:18184}" \
      > "$LOGF" 2>&1 < /dev/null &
    echo $! > "$PIDF"; sleep 3
    alive && echo "started (pid $(cat "$PIDF")), context $(kubectl config current-context)" || { echo "exited at once:"; tail -n 20 "$LOGF"; exit 1; } ;;
  stop) alive && { kill "$(cat "$PIDF")"; rm -f "$PIDF"; echo stopped; } || echo "not running" ;;
  status) alive && echo "running (pid $(cat "$PIDF"))" || echo "not running" ;;
  logs) grep -viE 'secret|authorization|password|bearer|api_key|apikey' "$LOGF" | tail -n "${2:-60}" | cut -c1-300 ;;
  *) sed -n 2,8p "$0"; exit 1 ;;
esac
