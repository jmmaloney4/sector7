package litellm

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/pulumi/pulumi-go-provider/infer"
)

// Metadata ownership (jmmaloney4/sector7#487). LiteLLM's /team/update replaces
// metadata wholesale, so the provider must read-merge-write and touch only the
// keys Pulumi owns.

// routingValue is the kind of value another owner writes under
// metadata.logging: structured, and not expressible as map[string]string.
func routingValue() []any {
	return []any{map[string]any{
		"callback_name": "langfuse",
		"callback_type": "success_and_failure",
		"callback_vars": map[string]any{"langfuse_host": "https://lf.example"},
	}}
}

// teamInfoHarness serves /team/info with the given metadata in LiteLLM's
// wrapped {team_info: {...}} shape.
func teamInfoHarness(t *testing.T, metadata map[string]any) *harness {
	t.Helper()
	return newHarness(t, func(r recorded) (int, any) {
		if strings.HasPrefix(r.Path, "/team/info") {
			return 200, map[string]any{"team_info": map[string]any{
				"team_id": "personal", "metadata": metadata,
			}}
		}
		return 200, map[string]any{}
	})
}

// updateTeamMeta runs Update with the given old and new metadata inputs and
// returns the metadata the provider sent on /team/update (nil if none sent).
func updateTeamMeta(t *testing.T, h *harness, old, news map[string]string) (map[string]any, error) {
	t.Helper()
	oldArgs := baseTeamArgs()
	oldArgs.Metadata = old
	newArgs := baseTeamArgs()
	newArgs.Metadata = news
	_, err := (TeamRecord{Transport: h.tr}).Update(t.Context(),
		infer.UpdateRequest[TeamArgs, TeamState]{
			ID: "personal", State: TeamState{TeamArgs: oldArgs, TeamID: "personal"}, Inputs: newArgs,
		})
	if err != nil {
		return nil, err
	}
	upd := h.find("POST /team/update")
	if upd == nil {
		return nil, nil
	}
	md, _ := upd.Body["metadata"].(map[string]any)
	return md, nil
}

func TestTeamUpdateMetadata(t *testing.T) {
	t.Run("preserves keys Pulumi never set", func(t *testing.T) {
		h := teamInfoHarness(t, map[string]any{"logging": routingValue(), "owned": "old"})
		md, err := updateTeamMeta(t, h, map[string]string{"owned": "old"}, map[string]string{"owned": "new"})
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(md["logging"], any(routingValue())) {
			t.Fatalf("foreign key metadata.logging must survive an update untouched; got %v", md["logging"])
		}
		if md["owned"] != "new" {
			t.Fatalf("owned key must carry the new value; got %v", md["owned"])
		}
	})

	t.Run("preserves foreign keys even when Pulumi owns no metadata at all", func(t *testing.T) {
		// The #487 repro: no metadata input, so the old code sent {} and wiped
		// everything.
		h := teamInfoHarness(t, map[string]any{"logging": routingValue()})
		md, err := updateTeamMeta(t, h, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(md["logging"], any(routingValue())) {
			t.Fatalf("an update with no metadata inputs must not erase logging; got %v", md)
		}
	})

	t.Run("writes owned keys, adding new ones", func(t *testing.T) {
		h := teamInfoHarness(t, map[string]any{"logging": routingValue()})
		md, err := updateTeamMeta(t, h, map[string]string{"a": "1"}, map[string]string{"a": "1", "b": "2"})
		if err != nil {
			t.Fatal(err)
		}
		if md["a"] != "1" || md["b"] != "2" || md["logging"] == nil || len(md) != 3 {
			t.Fatalf("expected a, b and the preserved logging; got %v", md)
		}
	})

	t.Run("deletes an owned key removed from the inputs", func(t *testing.T) {
		h := teamInfoHarness(t, map[string]any{"logging": routingValue(), "a": "1", "b": "2"})
		md, err := updateTeamMeta(t, h, map[string]string{"a": "1", "b": "2"}, map[string]string{"a": "1"})
		if err != nil {
			t.Fatal(err)
		}
		if _, present := md["b"]; present {
			t.Fatalf("b was removed from the inputs and must be deleted; got %v", md)
		}
		if md["a"] != "1" || md["logging"] == nil {
			t.Fatalf("a and logging must be kept; got %v", md)
		}
	})

	t.Run("does not delete a remote key Pulumi never owned", func(t *testing.T) {
		// "stale" is on the remote but in neither the old nor the new inputs.
		h := teamInfoHarness(t, map[string]any{"stale": "x", "a": "1"})
		md, err := updateTeamMeta(t, h, map[string]string{"a": "1"}, map[string]string{})
		if err != nil {
			t.Fatal(err)
		}
		if md["stale"] != "x" {
			t.Fatalf("a key outside Pulumi's ownership must survive; got %v", md)
		}
		if _, present := md["a"]; present {
			t.Fatalf("a was owned and removed; got %v", md)
		}
	})

	t.Run("reads a bare team object with null metadata", func(t *testing.T) {
		h := newHarness(t, func(r recorded) (int, any) {
			if strings.HasPrefix(r.Path, "/team/info") {
				return 200, map[string]any{"team_id": "personal", "metadata": nil}
			}
			return 200, map[string]any{}
		})
		md, err := updateTeamMeta(t, h, nil, map[string]string{"a": "1"})
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(md, map[string]any{"a": "1"}) {
			t.Fatalf("expected only the owned key; got %v", md)
		}
	})

	t.Run("reads wrapped null metadata as empty", func(t *testing.T) {
		// A team that never had metadata set comes back as metadata: null. That
		// is a positive statement that nothing is there, unlike an absent key.
		h := teamInfoHarness(t, nil)
		md, err := updateTeamMeta(t, h, nil, map[string]string{"a": "1"})
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(md, map[string]any{"a": "1"}) {
			t.Fatalf("expected only the owned key; got %v", md)
		}
	})

	t.Run("preserves large integers in foreign metadata exactly", func(t *testing.T) {
		// encoding/json decodes numbers into float64, which rounds past 2^53:
		// 123456789012345678 would come back as 123456789012345680.
		h := newHarness(t, func(r recorded) (int, any) {
			if strings.HasPrefix(r.Path, "/team/info") {
				return 200, json.RawMessage(`{"team_info":{"team_id":"personal","metadata":{"account_id":123456789012345678}}}`)
			}
			return 200, map[string]any{}
		})
		if _, err := updateTeamMeta(t, h, nil, map[string]string{"a": "1"}); err != nil {
			t.Fatal(err)
		}
		if raw := h.find("POST /team/update").Raw; !strings.Contains(raw, `"account_id":123456789012345678`) {
			t.Fatalf("a foreign integer must round-trip digit for digit; sent %s", raw)
		}
	})

	t.Run("refuses to write when the team cannot be read", func(t *testing.T) {
		cases := map[string]func(recorded) (int, any){
			"auth failure": func(r recorded) (int, any) {
				if strings.HasPrefix(r.Path, "/team/info") {
					return 403, map[string]any{}
				}
				return 200, map[string]any{}
			},
			"no team object": func(r recorded) (int, any) { return 200, map[string]any{} },
			// An absent metadata key is "unknown", not "empty": the response
			// does not say whether other owners wrote anything, so writing the
			// merge would be the blind write this PR exists to remove.
			"metadata key absent from team_info": func(r recorded) (int, any) {
				if strings.HasPrefix(r.Path, "/team/info") {
					return 200, map[string]any{"team_info": map[string]any{"team_id": "personal"}}
				}
				return 200, map[string]any{}
			},
			"metadata key absent from a bare team object": func(r recorded) (int, any) {
				if strings.HasPrefix(r.Path, "/team/info") {
					return 200, map[string]any{"team_id": "personal"}
				}
				return 200, map[string]any{}
			},
			// LiteLLM v1.104 never nests metadata beside team_info
			// (TeamInfoResponseObject is {team_id, team_info, keys,
			// team_memberships}), so a sibling is not read as a fallback: a
			// shape that has to be guessed at is a shape we do not understand.
			"metadata only as a sibling of team_info": func(r recorded) (int, any) {
				if strings.HasPrefix(r.Path, "/team/info") {
					return 200, map[string]any{
						"team_info": map[string]any{"team_id": "personal"},
						"metadata":  map[string]any{"logging": routingValue()},
					}
				}
				return 200, map[string]any{}
			},
			"non-object metadata": func(r recorded) (int, any) {
				if strings.HasPrefix(r.Path, "/team/info") {
					return 200, map[string]any{"team_info": map[string]any{"metadata": "oops"}}
				}
				return 200, map[string]any{}
			},
		}
		for name, respond := range cases {
			t.Run(name, func(t *testing.T) {
				h := newHarness(t, respond)
				if _, err := updateTeamMeta(t, h, nil, map[string]string{"a": "1"}); err == nil {
					t.Fatal("an unreadable team must fail the update, not fall back to a blind write")
				}
				if h.find("POST /team/update") != nil {
					t.Fatalf("no /team/update may be sent without the current metadata; saw %v", h.paths())
				}
			})
		}
	})

	t.Run("a dry run never touches the proxy", func(t *testing.T) {
		h := teamInfoHarness(t, nil)
		_, err := (TeamRecord{Transport: h.tr}).Update(t.Context(),
			infer.UpdateRequest[TeamArgs, TeamState]{
				ID: "personal", DryRun: true,
				State:  TeamState{TeamArgs: baseTeamArgs(), TeamID: "personal"},
				Inputs: baseTeamArgs(),
			})
		if err != nil {
			t.Fatal(err)
		}
		if len(h.paths()) != 0 {
			t.Fatalf("preview must not call the proxy; saw %v", h.paths())
		}
	})
}

func TestTeamCreateMetadata(t *testing.T) {
	t.Run("a brand-new team is created with the inputs verbatim and no read", func(t *testing.T) {
		h := newHarness(t, func(r recorded) (int, any) {
			if r.Path == "/team/list" {
				return 200, map[string]any{"teams": []any{}}
			}
			if r.Path == "/team/new" {
				return 200, map[string]any{"team_id": "personal"}
			}
			return 200, map[string]any{}
		})
		args := baseTeamArgs()
		args.Metadata = map[string]string{"a": "1"}
		if _, err := (TeamRecord{Transport: h.tr}).Create(t.Context(),
			infer.CreateRequest[TeamArgs]{Inputs: args}); err != nil {
			t.Fatal(err)
		}
		if h.find("GET /team/info") != nil {
			t.Fatalf("a new team has nothing to preserve; saw %v", h.paths())
		}
		md, _ := h.find("POST /team/new").Body["metadata"].(map[string]any)
		if !reflect.DeepEqual(md, map[string]any{"a": "1"}) {
			t.Fatalf("expected the inputs verbatim; got %v", md)
		}
	})

	t.Run("adopting an existing team merges instead of replacing", func(t *testing.T) {
		h := newHarness(t, func(r recorded) (int, any) {
			switch {
			case r.Path == "/team/list":
				return 200, map[string]any{"teams": []any{map[string]any{"team_id": "personal"}}}
			case strings.HasPrefix(r.Path, "/team/info"):
				return 200, map[string]any{"team_info": map[string]any{
					"team_id": "personal", "metadata": map[string]any{"logging": routingValue()},
				}}
			}
			return 200, map[string]any{}
		})
		args := baseTeamArgs()
		args.Metadata = map[string]string{"a": "1"}
		if _, err := (TeamRecord{Transport: h.tr}).Create(t.Context(),
			infer.CreateRequest[TeamArgs]{Inputs: args}); err != nil {
			t.Fatal(err)
		}
		md, _ := h.find("POST /team/update").Body["metadata"].(map[string]any)
		if md["a"] != "1" || !reflect.DeepEqual(md["logging"], any(routingValue())) {
			t.Fatalf("adoption must keep the adopted team's foreign metadata; got %v", md)
		}
	})
}

func TestMergeTeamMetadata(t *testing.T) {
	current := map[string]any{"keep": "k", "mine": "old", "gone": "g"}
	got := mergeTeamMetadata(current, map[string]string{"mine": "old", "gone": "g"}, map[string]string{"mine": "new"})
	want := map[string]any{"keep": "k", "mine": "new"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	if current["mine"] != "old" || len(current) != 3 {
		t.Fatalf("merge must not mutate its input; got %v", current)
	}
	if empty := mergeTeamMetadata(nil, nil, nil); empty == nil || len(empty) != 0 {
		t.Fatalf("an empty merge must be an empty object, never JSON null; got %v", empty)
	}
}
