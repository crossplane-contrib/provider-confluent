#!/usr/bin/env bash
# Block 3 of the test campaign: ClusterConfig on a DEDICATED Kafka cluster (create, observe, update, delete, import).
# THIS ONE COSTS MORE THAN BLOCK 2: a Dedicated cluster is billed per CKU and hour while it exists, and creating
# and deleting it takes much longer than a Basic cluster. It is block2.sh in Block 3 mode, so all variables of
# block2.sh apply. Usage: CLUSTER_PRICE_PER_HOUR=<usd per CKU hour> block3.sh [cluster|namespaced|both]
#   CKU=1                 size of the cluster
#   DEDICATED_MINUTES=90  assumed lifetime, only used for the estimate and MAX_COST (default 10 USD)
exec env BLOCK3=1 "$(dirname "$0")/block2.sh" "$@"
