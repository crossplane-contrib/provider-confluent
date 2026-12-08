# Campaign scripts (v2.0.0 test campaign with the Trial account)

Scripts for the test campaign against a Confluent Cloud trial account. Block 1 covers Environment,
ServiceAccount, APIKey (cloud key), RoleBinding, IdentityProvider and IdentityPool, Block 2 covers
Cluster, Kafka topic, ACL and Schema, both in the cluster-scoped and the namespaced API group.
`extras.sh`, `xr-test.sh` and `dupcheck.sh` check selectors, Compositions and what happens when
the provider restarts in the middle of a create. All scripts were rehearsed against `hack/bench/mock.py`
before they ran against the real API.

Rules: the key lives only in your shell. Never `source` the scripts (`. ./lib.sh`) in the shell that holds the key: start them as programs. The scripts hand it to `curl` on stdin and to `kubectl`
on stdin, never print it and never write it to a file. Look at every output before you share it.

## Files

| File | What it does |
|---|---|
| `setup-credentials.sh` | Secrets and ProviderConfigs for both scopes (`default`, and `campaign/campaign`) |
| `run-provider.sh` | `start`, `stop`, `status`, `logs` of the provider as a host process; log is private, `logs` filters secret-looking lines |
| `block1.sh` | the six checks per resource, both scopes, writes `results/block1-<time>.md` |
| `block2.sh` | Cluster, topic, ACL, Schema; `RESTART_TESTS=1` adds the same-create-twice and kill checks for topic and ACL |
| `extras.sh` | isolation, credential rotation, selectors, drain, restart of the provider during a create, no `terraform` process |
| `xr-test.sh` | Composition with `matchControllerRef` in a kind cluster with Crossplane |
| `dupcheck.sh` | sends each create twice to see whether a retry is safe (`DUPCHECK_CLUSTER=1` adds a Basic cluster, costs money) |
| `cleanup.sh` | deletes everything labelled `pc-campaign=true`, then lists orphans in Confluent (`--delete-orphans` removes them) |
| `record-proxy.py` | optional: records the real API traffic for improving the mock |
| `lib.sh` | shared helpers |

Everything created by the campaign has a name starting with `pc-campaign` and the label
`pc-campaign=true`. The cleanup only touches objects with that prefix.

## One-time setup (in your own shell)

```sh
export CONFLUENT_CLOUD_API_KEY=...        # from your environment variables
export CONFLUENT_CLOUD_API_SECRET=...
export KUBECONFIG=$HOME/.kube/campaign.yaml
export PATH=$HOME/.local/bin-pc:$PATH      # kubectl from the repo's tool cache
cd ~/Projects/pc-spike-c                   # branch spike/nofork-c
make build                                 # _output/bin/linux_amd64/provider (Go 1.27)
```

`CONFLUENT_ORG_ID` is optional (it is read from the API otherwise).

## Run

1. `hack/campaign/setup-credentials.sh`
2. `hack/campaign/run-provider.sh start`, then `run-provider.sh logs` should show the controllers starting without errors.
3. **First contact, harmless:** `hack/campaign/cleanup.sh`. It only lists. Expected: `CLEAN: no object with prefix 'pc-campaign' in Confluent`.
   If it fails with an HTTP error, the list paths are wrong or the key lacks a role. Tell Claude the message (it contains no secret).
4. `hack/campaign/block1.sh cluster`, read the result table, then `hack/campaign/block1.sh namespaced`.
   (`block1.sh both` does both. Allow about 10 to 15 minutes per scope.)
5. `hack/campaign/cleanup.sh` at the end must say CLEAN. Then check the Billing page of the Trial account.

If a run is interrupted: `run-provider.sh status` (the provider must still run, otherwise
finalizers never finish), then `cleanup.sh`. As a last resort `cleanup.sh --delete-orphans`.

## What you look at after a run

- `results/block1-*.md`: every FAIL has a note. Send Claude the table, not the logs.
- `run-provider.sh logs 100`: errors from the API are fine to share, they contain no key.
- Confluent console: Environments, Service accounts, API keys, Identity providers are empty again.
- Billing: nothing charged. Block 1 should be free, prices are not verified.

## Recording real answers for the mock (optional, recommended on the first real run)

The mock only knows what we assumed about the API. The proxy writes down what the real API
answers, so the mock fixtures can follow it.

```sh
python3 -I hack/campaign/record-proxy.py &     # listens on 127.0.0.1:18990, forwards to api.confluent.cloud
export CONFLUENT_ENDPOINT=http://127.0.0.1:18990
hack/campaign/setup-credentials.sh              # now the credentials JSON contains the endpoint
REHEARSAL=1 hack/campaign/run-provider.sh start # the provider accepts an endpoint override only with this switch
hack/campaign/block1.sh cluster
```

- `REHEARSAL=1` only lets *this* local provider process honour the `endpoint` key. Use it for
  recording on your own machine, never in a shared cluster.
- Recordings land in `~/.local/state/pc-campaign/recordings/<time>.jsonl` (mode 600). Stored are
  method, path, status and the JSON bodies. Not stored: headers (so no Authorization) and every
  value whose key contains secret, password, token, private or credential.
- The bodies still contain ids and names of your organization. Nothing leaves your machine
  until you have looked at them. For mock fixtures, organization, user and resource ids are
  replaced by the placeholders the mock uses.
- Only the Cloud API is recorded. Kafka REST and Schema Registry (Block 2) use their own
  hosts and are not covered by this proxy.
- `record-run.sh block2 namespaced` does all of this in one go (proxy, credentials with `endpoint`, provider
  with `REHEARSAL=1`, the block) and restores everything afterwards, also after an error or Ctrl-C.
- Without the proxy, unset `CONFLUENT_ENDPOINT` and run `setup-credentials.sh` again, so the
  credentials JSON loses the `endpoint` key, and start the provider without `REHEARSAL`.

## Cost

Block 1 creates no cluster. For Block 2 (Basic cluster, topics, ACLs, schema) look up the price
first, let the cluster live only for the block, and delete it afterwards (`cleanup.sh`
verifies that no cluster with the prefix is left).
