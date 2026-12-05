package provider

import (
	"strings"
	"testing"

	"github.com/blang/semver"
	p "github.com/pulumi/pulumi-go-provider"
	"github.com/pulumi/pulumi-go-provider/integration"
	"github.com/pulumi/pulumi/sdk/v3/go/property"
)

func providerConfigServer(t *testing.T, version string) integration.Server {
	t.Helper()
	prov, err := New()
	if err != nil {
		t.Fatal(err)
	}
	srv, err := integration.NewServer(t.Context(), Name, semver.MustParse(version),
		integration.WithProvider(prov))
	if err != nil {
		t.Fatal(err)
	}
	return srv
}

func assertNoReplaceInConfigDiff(t *testing.T, resp p.DiffResponse) {
	t.Helper()
	for k, d := range resp.DetailedDiff {
		if d.Kind == p.AddReplace || d.Kind == p.DeleteReplace || d.Kind == p.UpdateReplace {
			t.Fatalf("config field %q must not force provider replace; got kind %v", k, d.Kind)
		}
	}
}

// TestProviderConfigUpgradeV25ToV27NoReplace simulates the garden#3636 preview: a stack
// created under v0.25 (no kubeconfig/connectToken in provider state) upgrades to v0.27
// with those keys supplied via stack config. Provider replacement must not cascade into
// every sector7:onepassword:Item.
func TestProviderConfigUpgradeV25ToV27NoReplace(t *testing.T) {
	srv := providerConfigServer(t, "0.27.0")
	resp, err := srv.DiffConfig(p.DiffRequest{
		Urn: "urn:pulumi:preview::garden::pulumi:providers:sector7::default_0_25_0",
		ID:  "default_0_25_0",
		State: property.NewMap(map[string]property.Value{
			"version": property.New("0.25.0"),
		}),
		Inputs: property.NewMap(map[string]property.Value{
			"version":                      property.New("0.27.0"),
			"__pulumi-go-provider-infer":   property.New(true),
			"kubeconfig":                   property.New("apiVersion: v1\nkind: Config\n").WithSecret(true),
			"connectToken":                 property.New("vault-connect-token").WithSecret(true),
		}),
	})
	if err != nil {
		t.Fatal(err)
	}
	assertNoReplaceInConfigDiff(t, resp)
}

func TestProviderConfigRuntimeCredentialChangeNoReplace(t *testing.T) {
	srv := providerConfigServer(t, "0.27.0")
	const (
		oldKube = "apiVersion: v1\nclusters:\n- name: old\n"
		newKube = "apiVersion: v1\nclusters:\n- name: new\n"
	)
	resp, err := srv.DiffConfig(p.DiffRequest{
		Urn: "urn:pulumi:stack::proj::pulumi:providers:sector7::default",
		ID:  "default",
		State: property.NewMap(map[string]property.Value{
			"version":    property.New("0.27.0"),
			"kubeconfig": property.New(oldKube).WithSecret(true),
		}),
		Inputs: property.NewMap(map[string]property.Value{
			"version":                    property.New("0.27.0"),
			"__pulumi-go-provider-infer": property.New(true),
			"kubeconfig":                 property.New(newKube).WithSecret(true),
		}),
	})
	if err != nil {
		t.Fatal(err)
	}
	assertNoReplaceInConfigDiff(t, resp)
	if !resp.HasChanges {
		t.Fatal("rotated kubeconfig should still diff (update)")
	}
	if k := resp.DetailedDiff["kubeconfig"].Kind; k != p.Update {
		t.Fatalf("kubeconfig change want Update, got %v", k)
	}
}

// TestOnePasswordItemDiffNoReplaceAfterProviderConfigShapeChange ensures provider
// config churn does not imply item replacement when program inputs match state.
func TestOnePasswordItemDiffNoReplaceAfterProviderConfigShapeChange(t *testing.T) {
	srv := providerConfigServer(t, "0.27.0")
	const hash = "1853c8f86e7c3cf7a92e1d3e3b7f7ad8b4b8b8b8b8b8b8b8b8b8b8b8b8b8b8"
	state := property.NewMap(map[string]property.Value{
		"vault":          property.New("vault-id"),
		"title":          property.New("item-title"),
		"category":       property.New("LOGIN"),
		"uuid":           property.New("item-uuid"),
		"itemPath":       property.New("vaults/vault-id/items/item-uuid"),
		"contentHash":    property.New(hash),
		"managedLabels":  property.New([]property.Value{property.New("managed")}),
		"kubeconfig":     property.New("apiVersion: v1\n"),
		"connectToken":   property.New("tok"),
		"namespace":      property.New("1password"),
		"deploymentName": property.New("connect"),
		"connectPort":    property.New(8080.0),
	})
	inputs := state.
		Delete("uuid", "itemPath", "contentHash", "managedLabels").
		Set("fields", property.New([]property.Value{
			property.New(property.NewMap(map[string]property.Value{
				"label": property.New("password"),
				"value": property.New("secret"),
			})),
		}))
	resp, err := srv.Diff(p.DiffRequest{
		Urn:    "urn:pulumi:stack::proj::sector7:onepassword:Item::example",
		ID:     "item-uuid",
		State:  state,
		Inputs: inputs,
	})
	if err != nil {
		t.Fatal(err)
	}
	for k, d := range resp.DetailedDiff {
		if d.Kind == p.AddReplace || d.Kind == p.DeleteReplace || d.Kind == p.UpdateReplace {
			t.Fatalf("item field %q must not replace on provider upgrade path; got %v", k, d.Kind)
		}
	}
}

func TestProviderConfigLegacyEmptySecretNotReplace(t *testing.T) {
	srv := providerConfigServer(t, "0.27.0")
	resp, err := srv.DiffConfig(p.DiffRequest{
		State: property.NewMap(map[string]property.Value{
			"version":      property.New("0.27.0"),
			"kubeconfig":   property.New("").WithSecret(true),
			"connectToken": property.New("").WithSecret(true),
		}),
		Inputs: property.NewMap(map[string]property.Value{
			"version":                    property.New("0.27.0"),
			"__pulumi-go-provider-infer": property.New(true),
		}),
	})
	if err != nil {
		t.Fatal(err)
	}
	assertNoReplaceInConfigDiff(t, resp)
	if resp.HasChanges {
		for k, d := range resp.DetailedDiff {
			if strings.HasPrefix(k, "__") {
				continue
			}
			t.Fatalf("legacy empty secrets vs unset should not change config; %q: %v", k, d)
		}
	}
}