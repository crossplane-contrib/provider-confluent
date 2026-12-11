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

// processStart is when this provider process began.
var processStart = time.Now()

const (
	defaultAPIEndpoint = "https://api.confluent.cloud"
	// adoptSkew allows for the difference between the clock of the provider and the clock of Confluent.
	adoptSkew = time.Minute
)

// adoptable lists the Terraform resource types that can be recovered after an interrupted create.
//
//   - adopt: the name is unique in the API (a second create answers 409) or, for pools, at least the one new object
//     with the name is the one of the interrupted create, so it is taken over.
//   - purge: the API accepts the same create twice and keeps both (API keys: 202 twice, two keys). The secret of a key
//     is shown only in the answer of the create, so a key whose answer was lost is useless. It is deleted, and the
//     retry creates a new one.
//   - anyAge: the resource keeps the ID and the creation time of an earlier object when it is created again.
//     Identity providers do: Confluent answers a create with the ID and created_at of the provider that had this
//     JWKS URI before, even after it was deleted (checked against the real API, 2026-12-09). The creation time says
//     nothing, so name and JWKS URI have to match instead.
//
// Role bindings need nothing: the same create twice answers 201 with the same ID, so the retry finds its binding.
// Types whose natural key is not unique, or depends on other resources, are not listed.
var adoptable = map[string]struct {
	path   func(params map[string]any) string
	purge  bool
	anyAge bool
	owner  func(params map[string]any) string // must match when not empty
}{
	"confluent_environment":       {path: func(map[string]any) string { return "/org/v2/environments" }},
	"confluent_service_account":   {path: func(map[string]any) string { return "/iam/v2/service-accounts" }},
	"confluent_identity_provider": {path: func(map[string]any) string { return "/iam/v2/identity-providers" }, anyAge: true},
	// the API refuses the same certificate twice (409), so the authority of the interrupted create is the one with the
	// name; like identity providers it may keep the ID and creation time of an earlier object, so the age is not used
	"confluent_certificate_authority": {path: func(map[string]any) string { return "/iam/v2/certificate-authorities" }, anyAge: true},
	// pool names are not unique (checked against the real API: the same create twice makes two pools), so the pool of
	// the interrupted create is taken over, or the retry would make a second one
	"confluent_identity_pool": {path: func(p map[string]any) string {
		if id := firstID(p["identity_provider"]); id != "" {
			return "/iam/v2/identity-providers/" + url.PathEscape(id) + "/identity-pools"
		}
		return ""
	}},
	"confluent_certificate_pool": {path: func(p map[string]any) string {
		if id := firstID(p["certificate_authority"]); id != "" {
			return "/iam/v2/certificate-authorities/" + url.PathEscape(id) + "/identity-pools"
		}
		return ""
	}},
	// the API keeps both of two identical creates (202 twice, two clusters), so the one of the interrupted create must be
	// taken over before the retry makes a second, billed cluster
	"confluent_kafka_cluster": {path: func(p map[string]any) string {
		if e := firstID(p["environment"]); e != "" {
			return "/cmk/v2/clusters?environment=" + url.QueryEscape(e)
		}
		return ""
	}},
	"confluent_api_key": {
		purge: true,
		path: func(p map[string]any) string {
			if o := ownerID(p); o != "" {
				return "/iam/v2/api-keys?spec.owner=" + url.QueryEscape(o)
			}
			return ""
		},
		owner: ownerID,
	},
}

func ownerID(p map[string]any) string { return firstID(p["owner"]) }

// firstID returns the id of the first block of a Terraform list of blocks such as environment or owner.
func firstID(v any) string {
	if l, ok := v.([]any); ok && len(l) > 0 {
		if m, ok := l[0].(map[string]any); ok {
			id, _ := m["id"].(string)
			return id
		}
	}
	return ""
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
	ID          string   `json:"id"`
	DisplayName string   `json:"display_name"`
	JWKSURI     string   `json:"jwks_uri"` // identity providers
	Spec        struct { // API keys keep these in spec
		DisplayName string `json:"display_name"`
		Owner       struct {
			ID string `json:"id"`
		} `json:"owner"`
	} `json:"spec"`
	Metadata struct {
		CreatedAt time.Time `json:"created_at"`
	} `json:"metadata"`
}

func (a apiItem) name() string {
	if a.DisplayName != "" {
		return a.DisplayName
	}
	return a.Spec.DisplayName
}

// matches returns the IDs of the items with the name that were created since the create began (and, when owner is not
// empty, belong to that owner).
func matches(items []apiItem, name, owner string, since time.Time) []string {
	var ids []string
	for _, it := range items {
		if it.name() == name && (owner == "" || it.Spec.Owner.ID == owner) && !it.Metadata.CreatedAt.Before(since.Add(-adoptSkew)) {
			ids = append(ids, it.ID)
		}
	}
	return ids
}

// pickAdoptee returns the ID of the one item with the name that was created since the create began.
func pickAdoptee(items []apiItem, name string, since time.Time) (string, error) {
	ids := matches(items, name, "", since)
	switch len(ids) {
	case 0:
		return "", nil
	case 1:
		return ids[0], nil
	default:
		return "", errors.Errorf("%d resources named %q were created since the interrupted create (%s); remove the duplicates or set the crossplane.io/external-name annotation yourself", len(ids), name, strings.Join(ids, ", "))
	}
}

// withJWKS keeps the identity providers with the JWKS URI of the spec (all of them when the spec has none).
func withJWKS(items []apiItem, params map[string]any) []apiItem {
	want, _ := params["jwks_uri"].(string)
	if want == "" {
		return items
	}
	var out []apiItem
	for _, it := range items {
		if it.JWKSURI == want {
			out = append(out, it)
		}
	}
	return out
}

func listAll(ctx context.Context, hc *http.Client, base, path, key, secret string) ([]apiItem, error) {
	var out []apiItem
	sep := "?"
	if strings.Contains(path, "?") {
		sep = "&"
	}
	next := base + path + sep + "page_size=100"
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

func deleteItem(ctx context.Context, hc *http.Client, base, path, key, secret string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, base+path, nil)
	if err != nil {
		return err
	}
	req.SetBasicAuth(key, secret)
	resp, err := hc.Do(req)
	if err != nil {
		return err
	}
	_ = resp.Body.Close()
	if resp.StatusCode/100 != 2 && resp.StatusCode != http.StatusNotFound {
		return errors.Errorf("DELETE %s: HTTP %d", path, resp.StatusCode)
	}
	return nil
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
		if tf.GetTerraformResourceType() == "confluent_kafka_topic" && since.Before(processStart) {
			// A topic has no creation time, so it cannot be told from one that existed before. It is never adopted
			// automatically: the topic may hold data of someone else, and deleting the MR would delete it.
			log.Info("The create of this topic was interrupted and the topic may exist. If the create now fails with "+
				"'Topic with this name already exists', set the annotation crossplane.io/external-name to "+
				"<cluster-id>/<topic-name> to adopt it", "name", mg.GetName())
		}
		return nil
	}
	params, err := tf.GetParameters()
	if err != nil {
		return errors.Wrap(err, "cannot read the parameters")
	}
	name, _ := params["display_name"].(string)
	listPath := spec.path(params)
	if name == "" || listPath == "" {
		return nil
	}
	base := defaultAPIEndpoint
	if e := creds[endpoint]; e != "" {
		base = strings.TrimRight(e, "/")
	}
	hc := &http.Client{Timeout: 30 * time.Second}
	items, err := listAll(ctx, hc, base, listPath, creds[cloudAPIKey], creds[cloudAPISecret])
	if err != nil {
		return errors.Wrap(err, "cannot check for a resource of an interrupted create")
	}
	if spec.purge {
		// Only a create of an earlier process can have lost its answer. In this process the callback of a finished
		// create may not have recorded the external name yet, and deleting then would delete the key that works.
		if !since.Before(processStart) {
			return nil
		}
		owner := ""
		if spec.owner != nil {
			owner = spec.owner(params)
		}
		for _, id := range matches(items, name, owner, since) {
			if err := deleteItem(ctx, hc, base, strings.SplitN(listPath, "?", 2)[0]+"/"+id, creds[cloudAPIKey], creds[cloudAPISecret]); err != nil {
				return errors.Wrap(err, "cannot delete the leftover of an interrupted create")
			}
			log.Info("Deleted the leftover of an interrupted create, the secret of it is lost", "kind", tf.GetTerraformResourceType(), "name", mg.GetName(), "id", id)
		}
		return nil
	}
	if spec.anyAge {
		since = time.Time{}
		items = withJWKS(items, params)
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
