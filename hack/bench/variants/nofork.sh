#!/bin/bash
# Variant C: Terraform provider compiled in, no Terraform CLI and no plugin process.
# Needs BENCH_PROVIDER_BIN.
# The harness points the provider at the mock through the "endpoint" credential key,
# which the provider only honours with this switch (flag --enable-endpoint-override).
export ENABLE_ENDPOINT_OVERRIDE=true
exec "$BENCH_PROVIDER_BIN" "$@"
