package clients

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/crossplane/crossplane-runtime/v2/pkg/logging"
	"github.com/crossplane/crossplane-runtime/v2/pkg/meta"
	"github.com/crossplane/crossplane-runtime/v2/pkg/resource"
	tjcontroller "github.com/crossplane/upjet/v2/pkg/controller"
	upjetresource "github.com/crossplane/upjet/v2/pkg/resource"
	"github.com/pkg/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// Adoption after an interrupted create.
//
// Upjet starts a create in a goroutine and returns at once, so crossplane-runtime marks the create as succeeded
// before the external resource exists. If the provider dies in between (OOM, node loss, kill -9), the resource may
// exist in Confluent while the managed resource has no external name. The next reconcile would create it a second
// time: a 409 for names the API keeps unique, a duplicate for the others.
//
// Before such a retry, the provider looks the resource up by its natural key and, if it is the one the interrupted
// create made, takes over its ID as the external name. "The one the interrupted create made" means: exactly one
// match, created after the managed resource tried to create it. A resource that existed before is never adopted.

const (
	defaultAPIEndpoint = "https://api.confluent.cloud"
	// adoptSkew allows for the difference between the clock of the provider and the clock of Confluent.
	adoptSkew = time.Minute
)

// adoptable lists the Terraform resource types that can be adopted, with the list API and the parameter that is
// their unique name. Types whose natural key is not unique, or depends on other resources, are not listed.
var adoptable = map[string]struct{ path, nameParam string }{
	"confluent_environment":       {"/org/v2/environments", "display_name"},
	"confluent_service_account":   {"/iam/v2/service-accounts", "display_name"},
	"confluent_identity_provider": {"/iam/v2/identity-providers", "display_name"},
}

// needsAdoption reports whether the managed resource tried to create its external resource but never recorded an ID.
func needsAdoption(mg resource.Managed) (time.Time, bool) {
	if meta.WasDeleted(mg) || meta.GetExternalName(mg) != "" {
		return time.Time{}, false
	}
	t := meta.GetExternalCreatePending(mg)
	return t, !t.IsZero()
}

type apiItem struct {
	ID          string `json:"id"`
	DisplayName string `json:"display_name"`
	Metadata    struct {
		CreatedAt time.Time `json:"created_at"`
	} `json:"metadata"`
}

// pickAdoptee returns the ID of the one item with the name that was created since the create began.
func pickAdoptee(items []apiItem, name string, since time.Time) (string, error) {
	var ids []string
	for _, it := range items {
		if it.DisplayName == name && !it.Metadata.CreatedAt.Before(since.Add(-adoptSkew)) {
			ids = append(ids, it.ID)
		}
	}
	switch len(ids) {
	case 0:
		return "", nil
	case 1:
		return ids[0], nil
	default:
		return "", errors.Errorf("%d resources named %q were created since the interrupted create (%s); remove the duplicates or set the crossplane.io/external-name annotation yourself", len(ids), name, strings.Join(ids, ", "))
	}
}

func listAll(ctx context.Context, hc *http.Client, base, path, key, secret string) ([]apiItem, error) {
	var out []apiItem
	next := base + path + "?page_size=100"
	for next != "" {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, next, nil)
		if err != nil {
			return nil, err
		}
		req.SetBasicAuth(key, secret)
		resp, err := hc.Do(req)
		if err != nil {
			return nil, err
		}
		var page struct {
			Data     []apiItem `json:"data"`
			Metadata struct {
				Next string `json:"next"`
			} `json:"metadata"`
		}
		err = json.NewDecoder(resp.Body).Decode(&page)
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return nil, errors.Errorf("GET %s: HTTP %d", path, resp.StatusCode)
		}
		if err != nil {
			return nil, err
		}
		out = append(out, page.Data...)
		next = page.Metadata.Next
		if next != "" {
			// keep the host we were told to talk to; the API answers with absolute URLs
			if u, err := url.Parse(next); err == nil {
				next = base + u.Path + "?" + u.RawQuery
			}
		}
	}
	return out, nil
}

// adopt sets the external name of mg when an interrupted create left a matching resource. It changes nothing when
// there is no such resource, and it fails when it cannot tell, so that a retry never creates a second resource.
func adopt(ctx context.Context, log logging.Logger, kube client.Client, ops *tjcontroller.OperationTrackerStore, mg resource.Managed, creds map[string]string) error {
	since, ok := needsAdoption(mg)
	if !ok {
		return nil
	}
	tf, isTF := mg.(upjetresource.Terraformed)
	if !isTF {
		return nil
	}
	// A create that runs in this process is not interrupted: its resource exists in the API before the answer
	// arrives, and it records the ID itself.
	if ops != nil && ops.Tracker(tf).LastOperation.IsRunning() {
		return nil
	}
	spec, ok := adoptable[tf.GetTerraformResourceType()]
	if !ok {
		return nil
	}
	params, err := tf.GetParameters()
	if err != nil {
		return errors.Wrap(err, "cannot read the parameters")
	}
	name, _ := params[spec.nameParam].(string)
	if name == "" {
		return nil
	}
	base := defaultAPIEndpoint
	if e := creds[endpoint]; e != "" {
		base = strings.TrimRight(e, "/")
	}
	hc := &http.Client{Timeout: 30 * time.Second}
	items, err := listAll(ctx, hc, base, spec.path, creds[cloudAPIKey], creds[cloudAPISecret])
	if err != nil {
		return errors.Wrap(err, "cannot check for a resource of an interrupted create")
	}
	id, err := pickAdoptee(items, name, since)
	if err != nil || id == "" {
		return err
	}
	patch := client.MergeFrom(mg.DeepCopyObject().(client.Object))
	meta.SetExternalName(mg, id)
	if err := kube.Patch(ctx, mg, patch); err != nil {
		return errors.Wrap(err, "cannot record the external name of the adopted resource")
	}
	log.Info("Adopted the resource of an interrupted create", "kind", tf.GetTerraformResourceType(), "name", mg.GetName(), "externalName", id)
	return nil
}
