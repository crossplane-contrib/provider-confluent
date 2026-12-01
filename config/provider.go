/*
Copyright 2023 The Crossplane Authors.
*/

package config

import (
	// Note(turkenh): we are importing this to embed provider schema document
	_ "embed"

	ujconfig "github.com/crossplane/upjet/pkg/config"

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
)

const (
	resourcePrefix = "confluent"
	modulePath     = "github.com/crossplane-contrib/provider-confluent"
)

//go:embed schema.json
var providerSchema string

//go:embed provider-metadata.yaml
var providerMetadata string

// GetProvider returns provider configuration
func GetProvider() *ujconfig.Provider {
	pc := ujconfig.NewProvider([]byte(providerSchema), resourcePrefix, modulePath, []byte(providerMetadata),
		ujconfig.WithRootGroup("crossplane.io"),
		ujconfig.WithIncludeList(ExternalNameConfigured()),
		ujconfig.WithFeaturesPackage("internal/features"),
		ujconfig.WithDefaultResourceOptions(
			ExternalNameConfigurations(),
		))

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

	pc.ConfigureResources()
	return pc
}
