#!/bin/bash
# Variant A: v1.0.1 architecture (Terraform CLI per reconcile, shared plugin process).
# Needs BENCH_PROVIDER_BIN (provider with the endpoint patch), BENCH_TERRAFORM_DIR
# (directory with the terraform 1.5.7 binary) and BENCH_PLUGIN (the terraform-provider-confluent binary); BENCH_PLUGIN_VERSION sets its version.
export UPBOUND_CONTEXT=local TERRAFORM_VERSION=1.5.7 TERRAFORM_PROVIDER_SOURCE=confluentinc/confluent \
  TERRAFORM_PROVIDER_VERSION="${BENCH_PLUGIN_VERSION:-2.25.0}" TERRAFORM_NATIVE_PROVIDER_PATH="$BENCH_PLUGIN" PATH="$BENCH_TERRAFORM_DIR:$PATH"
exec "$BENCH_PROVIDER_BIN" "$@"
