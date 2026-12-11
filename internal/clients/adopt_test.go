package clients

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/crossplane/crossplane-runtime/v2/pkg/logging"
	"github.com/crossplane/crossplane-runtime/v2/pkg/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	"github.com/crossplane-contrib/provider-confluent/apis/cluster/confluent/v1alpha1"
	clusterv1beta1 "github.com/crossplane-contrib/provider-confluent/apis/cluster/v1beta1"
)

func item(id, name string, created time.Time) apiItem {
	it := apiItem{ID: id, DisplayName: name}
	it.Metadata.CreatedAt = created
	return it
}

func TestPickAdoptee(t *testing.T) {
	now := time.Now()
	since := now.Add(-time.Minute)
	cases := map[string]struct {
		items []apiItem
		want  string
		err   bool
	}{
		"none":                    {nil, "", false},
		"other name":              {[]apiItem{item("env-1", "other", now)}, "", false},
		"created before create":   {[]apiItem{item("env-1", "x", since.Add(-time.Hour))}, "", false},
		"created after create":    {[]apiItem{item("env-1", "x", now)}, "env-1", false},
		"clock skew is tolerated": {[]apiItem{item("env-1", "x", since.Add(-30*time.Second))}, "env-1", false},
		"old one is ignored":      {[]apiItem{item("env-old", "x", since.Add(-time.Hour)), item("env-2", "x", now)}, "env-2", false},
		"two new ones":            {[]apiItem{item("env-1", "x", now), item("env-2", "x", now)}, "", true},
	}
	for n, c := range cases {
		got, err := pickAdoptee(c.items, "x", since)
		if got != c.want || (err != nil) != c.err {
			t.Errorf("%s: got %q, %v; want %q, err=%v", n, got, err, c.want, c.err)
		}
	}
}

func TestAdopt(t *testing.T) {
	now := time.Now().UTC()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if u, p, ok := r.BasicAuth(); !ok || u != "k" || p != "s" || r.URL.Path != "/org/v2/environments" {
			http.Error(w, "unexpected request "+r.URL.String(), http.StatusBadRequest)
			return
		}
		_, _ = w.Write([]byte(`{"data":[{"id":"env-old","display_name":"mine","metadata":{"created_at":"2020-01-01T00:00:00Z"}},` +
			`{"id":"env-new","display_name":"mine","metadata":{"created_at":"` + now.Format(time.RFC3339Nano) + `"}}],"metadata":{"next":""}}`))
	}))
	defer srv.Close()
	creds := map[string]string{"cloud_api_key": "k", "cloud_api_secret": "s", "endpoint": srv.URL}

	scheme := runtime.NewScheme()
	if err := v1alpha1.SchemeBuilder.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	_ = clusterv1beta1.SchemeBuilder.AddToScheme(scheme)
	mk := func(pending time.Time, ext string) *v1alpha1.Environment {
		e := &v1alpha1.Environment{ObjectMeta: metav1.ObjectMeta{Name: "e"}}
		e.Spec.ForProvider.DisplayName = ptr("mine")
		if !pending.IsZero() {
			meta.SetExternalCreatePending(e, pending)
		}
		if ext != "" {
			meta.SetExternalName(e, ext)
		}
		return e
	}
	ctx := context.Background()
	log := logging.NewNopLogger()

	// interrupted create: the new environment is adopted
	e := mk(now.Add(-time.Second), "")
	kube := fake.NewClientBuilder().WithScheme(scheme).WithObjects(e).Build()
	if err := adopt(ctx, log, kube, nil, e, creds); err != nil {
		t.Fatal(err)
	}
	if got := meta.GetExternalName(e); got != "env-new" {
		t.Errorf("external name = %q, want env-new", got)
	}
	// no create was tried: nothing to adopt
	e = mk(time.Time{}, "")
	if err := adopt(ctx, log, kube, nil, e, creds); err != nil || meta.GetExternalName(e) != "" {
		t.Errorf("without a pending create nothing may change: %v %q", err, meta.GetExternalName(e))
	}
	// the ID is known: nothing to adopt
	e = mk(now, "env-known")
	if err := adopt(ctx, log, kube, nil, e, creds); err != nil || meta.GetExternalName(e) != "env-known" {
		t.Errorf("a known external name must stay: %v %q", err, meta.GetExternalName(e))
	}
	// the environment of the same name is older than the create: it is not ours
	e = mk(now.Add(time.Hour), "")
	if err := adopt(ctx, log, kube, nil, e, creds); err != nil || meta.GetExternalName(e) != "" {
		t.Errorf("an older resource must not be adopted: %v %q", err, meta.GetExternalName(e))
	}
}

func ptr[T any](v T) *T { return &v }

func TestPurgeAPIKey(t *testing.T) {
	now := time.Now().UTC()
	var deleted []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/iam/v2/api-keys" && r.URL.Query().Get("spec.owner") == "sa-1":
			_, _ = w.Write([]byte(`{"data":[` +
				`{"id":"KEY-OLD","spec":{"display_name":"k","owner":{"id":"sa-1"}},"metadata":{"created_at":"2020-01-01T00:00:00Z"}},` +
				`{"id":"KEY-OTHER","spec":{"display_name":"other","owner":{"id":"sa-1"}},"metadata":{"created_at":"` + now.Format(time.RFC3339Nano) + `"}},` +
				`{"id":"KEY-LOST","spec":{"display_name":"k","owner":{"id":"sa-1"}},"metadata":{"created_at":"` + now.Format(time.RFC3339Nano) + `"}}],"metadata":{"next":""}}`))
		case r.Method == http.MethodDelete:
			deleted = append(deleted, r.URL.Path)
		default:
			http.Error(w, "unexpected "+r.Method+" "+r.URL.String(), http.StatusBadRequest)
		}
	}))
	defer srv.Close()
	creds := map[string]string{"cloud_api_key": "k", "cloud_api_secret": "s", "endpoint": srv.URL}
	scheme := runtime.NewScheme()
	_ = v1alpha1.SchemeBuilder.AddToScheme(scheme)
	mk := func(pending time.Time) *v1alpha1.APIKey {
		k := &v1alpha1.APIKey{ObjectMeta: metav1.ObjectMeta{Name: "k"}}
		k.Spec.ForProvider.DisplayName = ptr("k")
		k.Spec.ForProvider.Owner = []v1alpha1.OwnerParameters{{ID: ptr("sa-1"), APIVersion: ptr("iam/v2")}}
		meta.SetExternalCreatePending(k, pending)
		return k
	}
	ctx, log := context.Background(), logging.NewNopLogger()

	// a create of an earlier process: only the key with the name, the owner and a newer age is deleted
	k := mk(now.Add(-time.Second))
	processStart = now.Add(time.Minute)
	if err := adopt(ctx, log, fake.NewClientBuilder().WithScheme(scheme).WithObjects(k).Build(), nil, k, creds); err != nil {
		t.Fatal(err)
	}
	if len(deleted) != 1 || deleted[0] != "/iam/v2/api-keys/KEY-LOST" {
		t.Errorf("deleted = %v, want only KEY-LOST", deleted)
	}
	// a create of this process: its callback may be late, nothing may be deleted
	deleted = nil
	processStart = now.Add(-time.Hour)
	k = mk(now.Add(-time.Second))
	if err := adopt(ctx, log, fake.NewClientBuilder().WithScheme(scheme).WithObjects(k).Build(), nil, k, creds); err != nil || len(deleted) != 0 {
		t.Errorf("a create of this process must not purge: %v %v", err, deleted)
	}
}

func TestClusterPath(t *testing.T) {
	spec := adoptable["confluent_kafka_cluster"]
	if got := spec.path(map[string]any{"environment": []any{map[string]any{"id": "env-1"}}}); got != "/cmk/v2/clusters?environment=env-1" {
		t.Errorf("path = %q", got)
	}
	if got := spec.path(map[string]any{}); got != "" {
		t.Errorf("without an environment there is nothing to look up: %q", got)
	}
	if spec.purge {
		t.Error("clusters are adopted, not purged")
	}
}

func TestWithJWKS(t *testing.T) {
	items := []apiItem{{ID: "op-1", DisplayName: "x", JWKSURI: "https://a/jwks"}, {ID: "op-2", DisplayName: "x", JWKSURI: "https://b/jwks"}}
	if got := withJWKS(items, map[string]any{"jwks_uri": "https://a/jwks"}); len(got) != 1 || got[0].ID != "op-1" {
		t.Errorf("withJWKS = %v, want only op-1", got)
	}
	if got := withJWKS(items, map[string]any{}); len(got) != 2 {
		t.Errorf("without a JWKS URI in the spec all items stay, got %v", got)
	}
	// the creation time of such a provider is old: with since = zero it still matches
	old := []apiItem{{ID: "op-1", DisplayName: "x", Metadata: struct {
		CreatedAt time.Time `json:"created_at"`
	}{CreatedAt: time.Date(2026, 12, 7, 20, 0, 0, 0, time.UTC)}}}
	if id, err := pickAdoptee(old, "x", time.Time{}); err != nil || id != "op-1" {
		t.Errorf("pickAdoptee with since = zero = %q, %v", id, err)
	}
}
