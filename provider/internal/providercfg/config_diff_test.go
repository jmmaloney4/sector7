package providercfg

import (
	"context"
	"testing"

	p "github.com/pulumi/pulumi-go-provider"
	"github.com/pulumi/pulumi-go-provider/infer"
)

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