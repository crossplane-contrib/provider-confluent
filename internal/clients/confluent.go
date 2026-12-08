package clients

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"sync"

	"github.com/confluentinc/terraform-provider-confluent/xpprovider"
	"github.com/crossplane/crossplane-runtime/v2/pkg/logging"
	"github.com/crossplane/crossplane-runtime/v2/pkg/resource"
	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
	terraformsdk "github.com/hashicorp/terraform-plugin-sdk/v2/terraform"
	"github.com/pkg/errors"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tjcontroller "github.com/crossplane/upjet/v2/pkg/controller"
	"github.com/crossplane/upjet/v2/pkg/terraform"

	clusterv1beta1 "github.com/crossplane-contrib/provider-confluent/apis/cluster/v1beta1"
	namespacedv1beta1 "github.com/crossplane-contrib/provider-confluent/apis/namespaced/v1beta1"
)

const (
	// ProviderConfig secret keys
	cloudAPIKey       = "cloud_api_key"
	cloudAPISecret    = "cloud_api_secret"
	kafkaAPIKey       = "kafka_api_key"
	kafkaAPISecret    = "kafka_api_secret"
	kafkaRESTEndpoint = "kafka_rest_endpoint"
	endpoint          = "endpoint"

	srID           = "schema_registry_id"
	srAPIKey       = "schema_registry_api_key"
	srAPISecret    = "schema_registry_api_secret"
	srRESTEndpoint = "schema_registry_rest_endpoint"

	// error messages
	errNoProviderConfig     = "no providerConfigRef provided"
	errGetProviderConfig    = "cannot get referenced ProviderConfig"
	errTrackUsage           = "cannot track ProviderConfig usage"
	errExtractCredentials   = "cannot extract credentials"
	errUnmarshalCredentials = "cannot unmarshal confluent credentials as JSON"
	errEndpointOverride     = "the credentials set \"endpoint\", but overriding the Confluent Cloud API endpoint is disabled; it is only meant for tests and needs the provider flag --enable-endpoint-override"
)

// TerraformSetupBuilder builds a terraform.SetupFn that configures the
// Terraform provider, which runs in-process (no Terraform CLI), for a managed
// resource. The configured clients are cached per ProviderConfig and replaced
// when its credentials change.
//
// endpoints decides which REST endpoints the credentials and the managed
// resource may set, see EndpointPolicy. Its AllowOverride also lets the
// credentials point the provider at another Confluent Cloud API URL, such as
// a mock.
func TerraformSetupBuilder(version, userAgent string, endpoints EndpointPolicy, log logging.Logger, ops *tjcontroller.OperationTrackerStore) terraform.SetupFn {
	cfg := &configurer{p: xpprovider.GetProvider(version, userAgent), metas: map[string]configured{}}
	return func(ctx context.Context, client client.Client, mg resource.Managed) (terraform.Setup, error) {
		if err := endpoints.CheckManaged(mg); err != nil {
			return terraform.Setup{}, err
		}
		pcSpec, err := resolveProviderConfig(ctx, client, mg)
		if err != nil {
			return terraform.Setup{}, errors.Wrap(err, "cannot resolve provider config")
		}

		data, err := resource.CommonCredentialExtractor(ctx, pcSpec.Credentials.Source, client, pcSpec.Credentials.CommonCredentialSelectors)
		if err != nil {
			return terraform.Setup{}, errors.Wrap(err, errExtractCredentials)
		}
		creds := map[string]string{}
		if err := json.Unmarshal(data, &creds); err != nil {
			return terraform.Setup{}, errors.Wrap(err, errUnmarshalCredentials)
		}

		if err := adopt(ctx, log, client, ops, mg, creds); err != nil {
			return terraform.Setup{}, err
		}

		conf, err := providerConfiguration(creds, endpoints)
		if err != nil {
			return terraform.Setup{}, err
		}
		ps := terraform.Setup{Configuration: conf}
		ps.Meta, err = cfg.configure(ctx, providerConfigID(mg), ps.Configuration)
		return ps, errors.Wrap(err, "cannot configure the confluent provider")
	}
}

// providerConfiguration maps the credentials to the Terraform provider
// configuration. An "endpoint" in the credentials is an error unless the
// endpoint override is allowed, so that a test setting never silently reaches
// the real Confluent Cloud API and is never honoured in production. The Kafka
// and Schema Registry REST endpoints must pass the endpoint policy.
//
// The Schema Registry keys are optional. The Terraform provider expects all
// four or none of them; with all four, Schema resources need no
// schemaRegistryCluster, restEndpoint or credentials of their own.
func providerConfiguration(creds map[string]string, endpoints EndpointPolicy) (map[string]any, error) {
	for _, k := range []string{kafkaRESTEndpoint, srRESTEndpoint} {
		if err := endpoints.Check(creds[k]); err != nil {
			return nil, errors.Wrap(err, k)
		}
	}
	conf := map[string]any{
		cloudAPIKey:       creds[cloudAPIKey],
		cloudAPISecret:    creds[cloudAPISecret],
		kafkaAPIKey:       creds[kafkaAPIKey],
		kafkaAPISecret:    creds[kafkaAPISecret],
		kafkaRESTEndpoint: creds[kafkaRESTEndpoint],
		srID:              creds[srID],
		srAPIKey:          creds[srAPIKey],
		srAPISecret:       creds[srAPISecret],
		srRESTEndpoint:    creds[srRESTEndpoint],
	}
	if v := creds[endpoint]; v != "" {
		if !endpoints.AllowOverride {
			return nil, errors.New(errEndpointOverride)
		}
		conf[endpoint] = v
	}
	return conf, nil
}

// providerConfigID identifies the ProviderConfig a managed resource uses.
func providerConfigID(mg resource.Managed) string {
	switch managed := mg.(type) {
	case resource.LegacyManaged: //nolint:staticcheck // still handling cluster-scoped behavior
		if ref := managed.GetProviderConfigReference(); ref != nil {
			return "cluster/" + ref.Name
		}
	case resource.ModernManaged:
		if ref := managed.GetProviderConfigReference(); ref != nil {
			if ref.Kind == "ProviderConfig" { // namespaced; a ClusterProviderConfig is shared
				return ref.Kind + "/" + managed.GetNamespace() + "/" + ref.Name
			}
			return ref.Kind + "/" + ref.Name
		}
	}
	return ""
}

// configurer configures one provider instance and remembers the result per
// ProviderConfig. The result is replaced, not added to, when the credentials of
// a ProviderConfig change, so that the cache and the HTTP clients it holds do
// not grow with every rotation. Configure changes the state of the instance, so
// it is serialized.
type configurer struct {
	mu    sync.Mutex
	p     *schema.Provider
	metas map[string]configured
}

type configured struct {
	hash string
	meta any
}

func (c *configurer) configure(ctx context.Context, id string, conf map[string]any) (any, error) {
	b, err := json.Marshal(conf)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(b)
	hash := hex.EncodeToString(sum[:])

	c.mu.Lock()
	defer c.mu.Unlock()
	if m, ok := c.metas[id]; ok && m.hash == hash {
		return m.meta, nil
	}
	if diags := c.p.Configure(context.WithoutCancel(ctx), &terraformsdk.ResourceConfig{Config: conf}); diags != nil && diags.HasError() {
		return nil, errors.Errorf("failed to configure the provider: %v", diags)
	}
	c.metas[id] = configured{hash: hash, meta: c.p.Meta()}
	return c.metas[id].meta, nil
}

func toSharedPCSpec(pc *clusterv1beta1.ProviderConfig) (*namespacedv1beta1.ProviderConfigSpec, error) {
	if pc == nil {
		return nil, nil
	}
	data, err := json.Marshal(pc.Spec)
	if err != nil {
		return nil, err
	}

	var mSpec namespacedv1beta1.ProviderConfigSpec
	err = json.Unmarshal(data, &mSpec)
	return &mSpec, err
}

func resolveProviderConfig(ctx context.Context, crClient client.Client, mg resource.Managed) (*namespacedv1beta1.ProviderConfigSpec, error) {
	switch managed := mg.(type) {
	case resource.LegacyManaged: //nolint:staticcheck // still handling cluster-scoped behavior
		return resolveLegacy(ctx, crClient, managed)
	case resource.ModernManaged:
		return resolveModern(ctx, crClient, managed)
	default:
		return nil, errors.New("resource is not a managed resource")
	}
}

func resolveLegacy(ctx context.Context, client client.Client, mg resource.LegacyManaged) (*namespacedv1beta1.ProviderConfigSpec, error) { //nolint:staticcheck // still handling cluster-scoped behavior
	configRef := mg.GetProviderConfigReference()
	if configRef == nil {
		return nil, errors.New(errNoProviderConfig)
	}
	pc := &clusterv1beta1.ProviderConfig{}
	if err := client.Get(ctx, types.NamespacedName{Name: configRef.Name}, pc); err != nil {
		return nil, errors.Wrap(err, errGetProviderConfig)
	}

	t := resource.NewLegacyProviderConfigUsageTracker(client, &clusterv1beta1.ProviderConfigUsage{})
	if err := t.Track(ctx, mg); err != nil {
		return nil, errors.Wrap(err, errTrackUsage)
	}

	return toSharedPCSpec(pc)
}

func resolveModern(ctx context.Context, crClient client.Client, mg resource.ModernManaged) (*namespacedv1beta1.ProviderConfigSpec, error) {
	configRef := mg.GetProviderConfigReference()
	if configRef == nil {
		return nil, errors.New(errNoProviderConfig)
	}

	pcRuntimeObj, err := crClient.Scheme().New(namespacedv1beta1.SchemeGroupVersion.WithKind(configRef.Kind))
	if err != nil {
		return nil, errors.Wrap(err, "unknown GVK for ProviderConfig")
	}
	pcObj, ok := pcRuntimeObj.(client.Object)
	if !ok {
		// This indicates a programming error, types are not properly generated
		return nil, errors.New(" is not an Object")
	}

	// Namespace will be ignored if the PC is a cluster-scoped type
	if err := crClient.Get(ctx, types.NamespacedName{Name: configRef.Name, Namespace: mg.GetNamespace()}, pcObj); err != nil {
		return nil, errors.Wrap(err, errGetProviderConfig)
	}

	var pcSpec namespacedv1beta1.ProviderConfigSpec
	pcu := &namespacedv1beta1.ProviderConfigUsage{}
	switch pc := pcObj.(type) {
	case *namespacedv1beta1.ProviderConfig:
		pcSpec = pc.Spec
		if pcSpec.Credentials.SecretRef != nil {
			pcSpec.Credentials.SecretRef.Namespace = mg.GetNamespace()
		}
	case *namespacedv1beta1.ClusterProviderConfig:
		pcSpec = pc.Spec
	default:
		return nil, errors.New("unknown provider config type")
	}
	t := resource.NewProviderConfigUsageTracker(crClient, pcu)
	if err := t.Track(ctx, mg); err != nil {
		return nil, errors.Wrap(err, errTrackUsage)
	}
	return &pcSpec, nil
}
