# Security Policy

## Supported Versions

| Version | Supported |
| ------- | --------- |
| 2.x     | Yes, latest minor release |
| 1.x     | No. Please upgrade to 2.x |

Security fixes are made on `main` and released as a new patch version of the
latest 2.x minor release. Please upgrade to the latest release before reporting
an issue.

## Reporting a Vulnerability

Please do **not** report security vulnerabilities in public issues. Instead,
send an email to `crossplane-security@lists.cncf.io` with the details of the
issue, as described in the [Crossplane security
policy](https://github.com/crossplane/crossplane/blob/main/SECURITY.md).

Useful information to include: the affected provider-confluent version, a
description of the issue and its impact, and steps to reproduce it.

Reports sent to `crossplane-security@lists.cncf.io` are handled through the
Crossplane security process. The Crossplane security team will coordinate with
the provider maintainers listed in [OWNERS.md](./OWNERS.md) on triage, a fix, and
disclosure. This is a volunteer-run community project, so please allow a
reasonable amount of time for a response.

## Security Model

provider-confluent acts with the Confluent Cloud API keys of its
ProviderConfigs. Anyone who can create or change a managed resource can make the
provider call the Confluent Cloud API with the credentials of every
ProviderConfig that resource may reference. Grant write access to managed
resources and ProviderConfigs accordingly:

- Cluster-scoped resources (`confluent.crossplane.io`) can reference any
  cluster-scoped ProviderConfig. Restrict who may create them.
- Namespaced resources (`confluent.m.crossplane.io`) can reference a
  ProviderConfig in their own namespace or a ClusterProviderConfig. The
  credentials Secret of a namespaced ProviderConfig is always read from the
  namespace of the managed resource. For multi-tenant clusters, give each team
  a namespace with its own ProviderConfig and do not grant teams access to
  ClusterProviderConfigs they should not use.

The provider only sends requests to Confluent Cloud:

- Kafka and Schema Registry REST endpoints, both in managed resources
  (`restEndpoint`) and in ProviderConfig credentials (`kafka_rest_endpoint`,
  `schema_registry_rest_endpoint`), must be `https` URLs on `confluent.cloud` or `confluentgov.com`. IP addresses
  and URLs with user information are rejected. If you reach Confluent Cloud
  through other host names, for example a private DNS zone, allow those domains
  with `--allowed-endpoint-domains`.
- The `endpoint` key in ProviderConfig credentials, which overrides the
  Confluent Cloud API URL, is ignored unless the provider runs with
  `--enable-endpoint-override`. This flag exists for tests against a mock API
  and must not be set in production.

## Vulnerabilities in Dependencies

Since 2.0.0 the provider image contains neither the Terraform CLI nor a
Terraform provider binary. The Confluent Terraform provider (Apache-2.0) is
compiled into the provider, and its version is pinned in `go.mod` together with
all other Go dependencies. Findings in dependencies are fixed by upgrading the
dependency and releasing a new patch version; please report them like any other
issue unless they are exploitable through provider-confluent.

The 1.x images embed the Terraform CLI 1.5.7, the last MPL-licensed release.
Known findings in it are tracked in
[#50](https://github.com/crossplane-contrib/provider-confluent/issues/50) and
are resolved by upgrading to 2.x.
