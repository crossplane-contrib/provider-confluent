package common

import (
	"testing"

	"github.com/hashicorp/terraform-plugin-sdk/v2/terraform"
)

func TestIgnoreUnsetComputedBlocks(t *testing.T) {
	computed := func() *terraform.ResourceAttrDiff { return &terraform.ResourceAttrDiff{NewComputed: true} }
	cases := map[string]struct {
		config   map[string]any
		attrs    map[string]*terraform.ResourceAttrDiff
		wantKeys []string
	}{
		"UnsetBlockDropped": {
			config: map[string]any{"subject_name": "s"},
			attrs:  map[string]*terraform.ResourceAttrDiff{"metadata.#": computed()},
		},
		"ConfiguredBlockKept": {
			config:   map[string]any{"metadata": []any{map[string]any{"properties": map[string]any{"a": "b"}}}},
			attrs:    map[string]*terraform.ResourceAttrDiff{"metadata.#": computed()},
			wantKeys: []string{"metadata.#"},
		},
		"RealChangeKept": {
			config:   map[string]any{},
			attrs:    map[string]*terraform.ResourceAttrDiff{"metadata.#": {Old: "1", New: "0"}, "format": {Old: "AVRO", New: "JSON"}},
			wantKeys: []string{"metadata.#", "format"},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			diff := &terraform.InstanceDiff{Attributes: tc.attrs}
			got, err := IgnoreUnsetComputedBlocks("metadata")(diff, nil, terraform.NewResourceConfigRaw(tc.config))
			if err != nil {
				t.Fatal(err)
			}
			if len(got.Attributes) != len(tc.wantKeys) {
				t.Fatalf("got %d attributes %v, want %v", len(got.Attributes), got.Attributes, tc.wantKeys)
			}
			for _, k := range tc.wantKeys {
				if _, ok := got.Attributes[k]; !ok {
					t.Errorf("attribute %q dropped", k)
				}
			}
		})
	}
	if d, err := IgnoreUnsetComputedBlocks("metadata")(nil, nil, nil); d != nil || err != nil {
		t.Errorf("nil diff: got %v, %v", d, err)
	}
}
