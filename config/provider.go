/*
Copyright 2023 The Crossplane Authors.
*/

package config

import (
	// Note(turkenh): we are importing this to embed provider schema document
	_ "embed"

	"github.com/confluentinc/terraform-provider-confluent/xpprovider"
	ujconfig "github.com/crossplane/upjet/v2/pkg/config"

	"github.com/crossplane-contrib/provider-confluent/config/common"
	confluentapikey "github.com/crossplane-contrib/provider-confluent/config/confluent_api_key"
	confluentcertificateauthority "github.com/crossplane-contrib/provider-confluent/config/confluent_certificate_authority"
	confluentcertificatepool "github.com/crossplane-contrib/provider-confluent/config/confluent_certificate_pool"
	confluentenvironment "github.com/crossplane-contrib/provider-confluent/config/confluent_environment"
	confluentidentitypool "github.com/crossplane-contrib/provider-confluent/config/confluent_identity_pool"
	confluentidentityprovider "github.com/crossplane-contrib/provider-confluent/config/confluent_identity_provider"
	confluentkafkaacl "github.com/crossplane-contrib/provider-confluent/config/confluent_kafka_acl"
	confluentkafkacluster "github.com/crossplane-contrib/provider-confluent/config/confluent_kafka_cluster"
	confluentkafkaclusterconfig "github.com/crossplane-contrib/provider-confluent/config/confluent_kafka_cluster_config"
	confluentkafkatopic "github.com/crossplane-contrib/provider-confluent/config/confluent_kafka_topic"
	confluentrolebinding "github.com/crossplane-contrib/provider-confluent/config/confluent_role_binding"
	confluentserviceaccount "github.com/crossplane-contrib/provider-confluent/config/confluent_service_account"
	"github.com/crossplane-contrib/provider-confluent/internal/version"
)

const (
	resourcePrefix = "confluent"
	modulePath     = "github.com/crossplane-contrib/provider-confluent"
	userAgent      = "crossplane-provider-confluent"
)

//go:embed schema.json
var providerSchema string

//go:embed provider-metadata.yaml
var providerMetadata string

// GetProvider returns provider configuration of the cluster-scoped resources.
func GetProvider() *ujconfig.Provider {
	pc := newProvider("crossplane.io")
	configure(pc)
	return pc
}

// GetProviderNamespaced returns provider configuration of the namespaced
// resources, which live in the confluent.m.crossplane.io API group.
func GetProviderNamespaced() *ujconfig.Provider {
	pc := newProvider("m.crossplane.io",
		ujconfig.WithExampleManifestConfiguration(ujconfig.ExampleManifestConfiguration{
			ManagedResourceNamespace: "crossplane-system",
		}))
	configure(pc)
	return pc
}

// newProvider returns a provider configuration that runs the Terraform
// provider in-process (no Terraform CLI).
func newProvider(rootGroup string, opts ...ujconfig.ProviderOption) *ujconfig.Provider {
	return ujconfig.NewProvider([]byte(providerSchema), resourcePrefix, modulePath, []byte(providerMetadata),
		append([]ujconfig.ProviderOption{
			ujconfig.WithRootGroup(rootGroup),
			ujconfig.WithIncludeList([]string{}),
			ujconfig.WithTerraformPluginSDKIncludeList(ExternalNameConfigured()),
			ujconfig.WithTerraformProvider(xpprovider.GetProvider(version.Version, userAgent)),
			ujconfig.WithFeaturesPackage("internal/features"),
			ujconfig.WithDefaultResourceOptions(
				ExternalNameConfigurations(),
			),
		}, opts...)...)
}

// configure applies the resource configurations that are shared by the
// cluster-scoped and the namespaced provider.
func configure(pc *ujconfig.Provider) {
	for _, configure := range []func(provider *ujconfig.Provider){
		// add custom config functions
		confluentenvironment.Configure,
		confluentkafkaclusterconfig.Configure,
		confluentkafkacluster.Configure,
		confluentserviceaccount.Configure,
		confluentapikey.Configure,
		confluentkafkaacl.Configure,
		confluentkafkatopic.Configure,
		confluentidentitypool.Configure,
		confluentidentityprovider.Configure,
		confluentrolebinding.Configure,
		confluentcertificateauthority.Configure,
		confluentcertificatepool.Configure,
	} {
		configure(pc)
	}

	pc.AddResourceConfigurator("confluent_schema", func(r *ujconfig.Resource) {
		common.UnmarkSensitiveCredentials(r)
		// Without this, every reconcile of a schema without metadata sees a
		// diff on "metadata" and runs an update, in a tight loop.
		r.TerraformCustomDiff = common.IgnoreUnsetComputedBlocks("metadata")
	})

	pc.ConfigureResources()
}
