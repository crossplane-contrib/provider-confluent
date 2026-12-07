#!/usr/bin/env bash
# Helpers shared by the campaign scripts. Source it, do not run it.
#
# Credentials come from the environment of the calling shell:
#   CONFLUENT_CLOUD_API_KEY / CONFLUENT_CLOUD_API_SECRET  (Cloud resource management key)
# They are handed to curl on stdin, so they never show up in the process list
# and are never printed. CONFLUENT_ENDPOINT overrides the API URL (rehearsal
# against hack/bench/mock.py only).
: "${KUBECONFIG:?set KUBECONFIG to the cluster of the campaign}"
KCTL=${KUBECTL:-kubectl}
API=${CONFLUENT_ENDPOINT:-https://api.confluent.cloud}
PREFIX=pc-campaign          # every object of the campaign has a display name starting with this
LABEL=pc-campaign=true      # and every managed resource carries this label

log() { printf '%s %s\n' "$(date +%T)" "$*"; }
need_creds() { : "${CONFLUENT_CLOUD_API_KEY:?export CONFLUENT_CLOUD_API_KEY}" "${CONFLUENT_CLOUD_API_SECRET:?export CONFLUENT_CLOUD_API_SECRET}"; }

# api METHOD PATH [JSON]: prints the response body.
# Exit status: 0 for 2xx, 44 for 404, 43 for 403, 1 for anything else (the body goes to stderr then).
# The real API answers 403, not 404, for deleted API keys and role bindings.
api() {
  local out code
  out=$(printf 'user = "%s:%s"\n' "$CONFLUENT_CLOUD_API_KEY" "$CONFLUENT_CLOUD_API_SECRET" |
    curl -sS -K - -X "$1" -H 'Content-Type: application/json' ${3:+-d "$3"} -w '\n%{http_code}' "$API$2") || return 1
  code=${out##*$'\n'}; out=${out%$'\n'*}
  case $code in
    2*) printf '%s' "$out"; return 0 ;;
    404) return 44 ;;
    403) return 43 ;;
    *) printf 'API %s %s -> HTTP %s: %s\n' "$1" "$2" "$code" "$(printf '%s' "$out" | head -c 300)" >&2; return 1 ;;
  esac
}

# list_all PATH: one JSON object per line for every item of a paginated list.
# A 404 counts as an empty list, unless STRICT=1 (then it is an error: a wrong path must not look like "nothing there").
list_all() {
  local next=$1 sep='?' body rc
  [[ $1 == *\?* ]] && sep='&'
  next="$1${sep}page_size=100"
  while [ -n "$next" ]; do
    body=$(api GET "$next") && rc=0 || rc=$?
    [ $rc = 44 ] && { [ "${STRICT:-0}" = 1 ] && { echo "list $1: 404, the path is probably wrong" >&2; return 1; }; return 0; }
    [ $rc = 0 ] || return 1
    jq -c '.data[]?' <<<"$body"
    next=$(jq -r '.metadata.next // empty' <<<"$body")
    next=${next#"$API"}
  done
}

wait_for() {  # wait_for SECONDS CMD...: until CMD succeeds
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 3; done
}

# kind -> CRD name(s), e.g. "environments.confluent.crossplane.io environments.confluent.m.crossplane.io"
crds_of() {
  $KCTL get crd -o json | jq -r --arg kinds "$*" '
    ($kinds | split(" ")) as $k
    | .items[] | select(.spec.group | test("^confluent(\\.m)?\\.crossplane\\.io$"))
    | select(.spec.names.kind as $n | $k | index($n)) | .metadata.name'
}
