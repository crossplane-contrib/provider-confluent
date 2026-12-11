package confluent_kafka_cluster_config

import (
	"github.com/crossplane/upjet/v2/pkg/config"

	"github.com/crossplane-contrib/provider-confluent/config/common"
)

// Configure configures individual resources by adding custom ResourceConfigurators.
func Configure(p *config.Provider) {
	p.AddResourceConfigurator("confluent_kafka_cluster_config", func(r *config.Resource) {
		// We need to override the default group that upjet generated for
		r.ShortGroup = "confluent"
		r.UseAsync = true
		common.UnmarkSensitiveCredentials(r)

		// Allows us to reference the Kafka cluster ID via spec.forProvider.kafkaCluster.idRef.
		// TerraformName instead of Type, so that the reference works in both API scopes.
		r.References["kafka_cluster.id"] = config.Reference{
			TerraformName: "confluent_kafka_cluster",
		}
	})
}
