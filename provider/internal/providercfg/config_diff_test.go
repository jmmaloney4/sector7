package providercfg

import (
	"context"
	"reflect"
	"strings"
	"testing"

	p "github.com/pulumi/pulumi-go-provider"
	"github.com/pulumi/pulumi-go-provider/infer"
)

// TestConfigDiffCoversAllConfigFields fails when a new field is added to Config
// without updating Config.Diff (or the explicit handled set).
func TestConfigDiffCoversAllConfigFields(t *testing.T) {
	t.Parallel()
	handled := pulumiNamesHandledByConfigDiff()
	typ := reflect.TypeOf(Config{})
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		tag := field.Tag.Get("pulumi")
		name, _, _ := strings.Cut(tag, ",")
		if name == "" {
			t.Fatalf("field %s missing pulumi struct tag", field.Name)
		}
		if _, ok := handled[name]; !ok {
			t.Fatalf("Config.%s (pulumi:%q) is not handled by Diff", field.Name, name)
		}
	}
	if len(handled) != typ.NumField() {
		t.Fatalf("handled set has %d keys but Config has %d fields", len(handled), typ.NumField())
	}
}

func TestConfigDiffNeverReplace(t *testing.T) {
	t.Parallel()
	resp, err := (Config{}).Diff(context.Background(), infer.DiffRequest[Config, Config]{
		State: Config{Kubeconfig: "old"},
		Inputs: Config{
			Kubeconfig:   "new",
			ConnectToken: "tok",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	for k, d := range resp.DetailedDiff {
		if d.Kind == p.AddReplace || d.Kind == p.DeleteReplace || d.Kind == p.UpdateReplace {
			t.Fatalf("%s: replace kind %v", k, d.Kind)
		}
	}
	if resp.DeleteBeforeReplace {
		t.Fatal("provider config must not delete-before-replace")
	}
	if resp.DetailedDiff["kubeconfig"].Kind != p.Update {
		t.Fatalf("kubeconfig: %v", resp.DetailedDiff["kubeconfig"].Kind)
	}
	if resp.DetailedDiff["connectToken"].Kind != p.Add {
		t.Fatalf("connectToken: %v", resp.DetailedDiff["connectToken"].Kind)
	}
}

func TestConfigDiffUnsetEquivalent(t *testing.T) {
	t.Parallel()
	resp, err := (Config{}).Diff(context.Background(), infer.DiffRequest[Config, Config]{
		State:  Config{Kubeconfig: "x", ConnectToken: ""},
		Inputs: Config{Kubeconfig: "x"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if resp.HasChanges {
		t.Fatalf("empty connectToken vs unset should not diff: %+v", resp.DetailedDiff)
	}
}
