package confluent_kafka_acl

import (
	"github.com/crossplane-contrib/provider-confluent/config/common"
	"github.com/crossplane/upjet/v2/pkg/config"
)

// Configure configures individual resources by adding custom ResourceConfigurators.
func Configure(p *config.Provider) {
	p.AddResourceConfigurator("confluent_kafka_acl", func(r *config.Resource) {
		// We need to override the default group that upjet generated for
		r.ShortGroup = "confluent"
		r.UseAsync = true
		common.UnmarkSensitiveCredentials(r)
		r.Kind = "KafkaACL"

		// Allows us to reference managedResource ID via spec.forProvider.managedResource.id
		r.References["kafka_cluster.id"] = config.Reference{
			TerraformName: "confluent_kafka_cluster",
		}

		// Allows us to reference managedResource ID via spec.forProvider.principal.idSelector
		r.References["principal"] = config.Reference{
			TerraformName: "confluent_service_account",
			Extractor:     common.ExtractPrincipalIDFuncPath,
		}
	})
}
