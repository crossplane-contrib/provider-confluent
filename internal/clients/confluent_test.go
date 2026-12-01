package clients

import (
	"context"
	"testing"

	"github.com/hashicorp/terraform-plugin-sdk/v2/diag"
	"github.com/hashicorp/terraform-plugin-sdk/v2/helper/schema"
)

type fakeMeta struct{ key string }

func newTestConfigurer(calls *int) *configurer {
	p := &schema.Provider{
		Schema: map[string]*schema.Schema{"cloud_api_key": {Type: schema.TypeString, Optional: true}},
		ConfigureContextFunc: func(_ context.Context, d *schema.ResourceData) (any, diag.Diagnostics) {
			*calls++
			return &fakeMeta{key: d.Get("cloud_api_key").(string)}, nil
		},
	}
	return &configurer{p: p, metas: map[string]configured{}}
}

func TestConfigurer(t *testing.T) {
	ctx := context.Background()
	calls := 0
	c := newTestConfigurer(&calls)
	get := func(id, key string) *fakeMeta {
		t.Helper()
		m, err := c.configure(ctx, id, map[string]any{"cloud_api_key": key})
		if err != nil {
			t.Fatal(err)
		}
		return m.(*fakeMeta)
	}

	a1 := get("pc-a", "A")
	if a2 := get("pc-a", "A"); a2 != a1 || calls != 1 {
		t.Errorf("same ProviderConfig and credentials must reuse the client: calls=%d", calls)
	}
	if b := get("pc-b", "B"); b.key != "B" || calls != 2 {
		t.Errorf("another ProviderConfig must get its own client: key=%q calls=%d", b.key, calls)
	}
	if a := get("pc-a", "A"); a != a1 || calls != 2 {
		t.Errorf("a client must survive configuring another ProviderConfig: calls=%d", calls)
	}
	for _, key := range []string{"A2", "A3", "A4"} {
		if m := get("pc-a", key); m.key != key {
			t.Errorf("rotated credentials must be used, got %q want %q", m.key, key)
		}
	}
	if len(c.metas) != 2 {
		t.Errorf("rotation must replace the cached client, not add one: %d entries", len(c.metas))
	}
}

func TestProviderConfigurationEndpointOverride(t *testing.T) {
	base := map[string]string{"cloud_api_key": "k", "cloud_api_secret": "s"}
	withEndpoint := map[string]string{"cloud_api_key": "k", "cloud_api_secret": "s", "endpoint": "http://mock:8080"}

	cases := map[string]struct {
		creds        map[string]string
		allow        bool
		wantErr      bool
		wantEndpoint any
	}{
		"NoEndpointFlagOff":    {creds: base},
		"NoEndpointFlagOn":     {creds: base, allow: true},
		"EndpointFlagOff":      {creds: withEndpoint, wantErr: true},
		"EndpointFlagOn":       {creds: withEndpoint, allow: true, wantEndpoint: "http://mock:8080"},
		"EmptyEndpointIgnored": {creds: map[string]string{"endpoint": ""}},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			conf, err := providerConfiguration(tc.creds, NewEndpointPolicy(tc.allow, nil))
			if tc.wantErr {
				if err == nil {
					t.Fatal("expected an error when the endpoint override is disabled")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got := conf["endpoint"]; got != tc.wantEndpoint {
				t.Errorf("endpoint = %v, want %v", got, tc.wantEndpoint)
			}
			if conf["cloud_api_key"] != tc.creds["cloud_api_key"] {
				t.Errorf("cloud_api_key not passed through")
			}
		})
	}
}

func TestProviderConfigurationSchemaRegistry(t *testing.T) {
	sr := map[string]string{
		"cloud_api_key":                 "k",
		"cloud_api_secret":              "s",
		"schema_registry_id":            "lsrc-00000",
		"schema_registry_api_key":       "srk",
		"schema_registry_api_secret":    "srs",
		"schema_registry_rest_endpoint": "https://psrc-00000.us-central1.gcp.confluent.cloud",
	}
	with := func(k, v string) map[string]string {
		c := map[string]string{}
		for kk, vv := range sr {
			c[kk] = vv
		}
		c[k] = v
		return c
	}

	cases := map[string]struct {
		creds   map[string]string
		allow   bool
		wantErr bool
	}{
		"PassedThrough":            {creds: sr},
		"HTTPEndpointRejected":     {creds: with("schema_registry_rest_endpoint", "http://psrc-00000.us-central1.gcp.confluent.cloud"), wantErr: true},
		"ForeignHostRejected":      {creds: with("schema_registry_rest_endpoint", "https://sr.example.com"), wantErr: true},
		"IPRejected":               {creds: with("schema_registry_rest_endpoint", "https://169.254.169.254"), wantErr: true},
		"LocalAllowedWithOverride": {creds: with("schema_registry_rest_endpoint", "http://127.0.0.1:8080"), allow: true},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			conf, err := providerConfiguration(tc.creds, NewEndpointPolicy(tc.allow, nil))
			if tc.wantErr {
				if err == nil {
					t.Fatal("expected the Schema Registry endpoint to be rejected")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			for _, k := range []string{"schema_registry_id", "schema_registry_api_key", "schema_registry_api_secret", "schema_registry_rest_endpoint"} {
				if conf[k] != tc.creds[k] {
					t.Errorf("%s = %v, want %v", k, conf[k], tc.creds[k])
				}
			}
		})
	}
}
