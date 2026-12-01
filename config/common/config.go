package common

import (
	"fmt"

	xpref "github.com/crossplane/crossplane-runtime/v2/pkg/reference"
	xpresource "github.com/crossplane/crossplane-runtime/v2/pkg/resource"
	"github.com/crossplane/upjet/v2/pkg/config"
	"github.com/crossplane/upjet/v2/pkg/resource"
	"github.com/hashicorp/terraform-plugin-sdk/v2/terraform"
)

const (
	SelfPackagePath            = "github.com/crossplane-contrib/provider-confluent/config/common"
	ExtractPrincipalIDFuncPath = SelfPackagePath + ".ExtractPrincipalID()"
)

// Extract the identifier of a user to use for
// principal references
func ExtractPrincipalID() xpref.ExtractValueFn {
	return func(mr xpresource.Managed) string {
		tr, ok := mr.(resource.Terraformed)
		if !ok {
			return ""
		}

		userID := tr.GetID()
		if len(userID) == 0 {
			return ""
		}

		return fmt.Sprintf("User:%v", userID) // append 'User:' infront of the service account ID when resolving 'principal' field.
	}
}

// UnmarkSensitiveCredentials marks the "credentials" block of a resource as
// not sensitive. The Terraform provider marks the block itself and its "key"
// and "secret" attributes as sensitive, but Upjet can only turn string
// attributes into secret references. The attributes stay sensitive and
// become keySecretRef and secretSecretRef, the same API as before.
func UnmarkSensitiveCredentials(r *config.Resource) {
	if s, ok := r.TerraformResource.Schema["credentials"]; ok {
		s.Sensitive = false
	}
}

// IgnoreUnsetComputedBlocks drops the "<block>.#" diff that the Terraform
// SDK reports for an Optional and Computed block that is neither configured
// nor known in the state. Terraform stores the empty block in its state after
// the first apply, so the diff only appears once. Upjet rebuilds the state
// from the managed resource on every reconcile, where an empty block is not
// recorded, so the diff never goes away and every reconcile runs an update.
// Example: the "metadata" block of confluent_schema when the schema has no
// metadata.
func IgnoreUnsetComputedBlocks(blocks ...string) config.CustomDiff {
	return func(diff *terraform.InstanceDiff, _ *terraform.InstanceState, c *terraform.ResourceConfig) (*terraform.InstanceDiff, error) {
		if diff == nil {
			return nil, nil
		}
		for _, b := range blocks {
			if c != nil {
				if _, set := c.Get(b); set {
					continue
				}
			}
			k := b + ".#"
			if d, ok := diff.Attributes[k]; ok && d.NewComputed && d.Old == "" && d.New == "" {
				delete(diff.Attributes, k)
			}
		}
		return diff, nil
	}
}
