package litellm

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/url"

	p "github.com/pulumi/pulumi-go-provider"
	"github.com/pulumi/pulumi-go-provider/infer"

	"github.com/jmmaloney4/sector7/provider/internal/checkutil"
	"github.com/jmmaloney4/sector7/provider/internal/diffutil"
	"github.com/jmmaloney4/sector7/provider/internal/kube"
)

// TeamRecord is the LiteLLM team registration. It replaces the inner dynamic
// child of sector7's LiteLLMTeam ComponentResource; the component itself is
// unchanged and keeps its URN.
type TeamRecord struct {
	// Transport is injected. Production wires kube.SPDYTransport; tests wire
	// kube.Fake against an httptest.Server.
	Transport kube.Transport
}

// TeamArgs mirrors TeamProviderInputs (admin.ts:41-52) exactly.
//
// Note DesiredTeamID's wire name is `desiredTeamId`, not `teamId`. The TS
// wrapper `teamProviderInputs` already performs that rename from the public
// LiteLLMTeamArgs.teamId, so this both matches the serialised state and avoids
// colliding with the `teamId` *output* below.
type TeamArgs struct {
	AdminTarget
	TeamAlias      string            `pulumi:"teamAlias"`
	DesiredTeamID  string            `pulumi:"desiredTeamId,optional"`
	Models         []string          `pulumi:"models,optional"`
	MaxBudget      *float64          `pulumi:"maxBudget,optional"`
	BudgetDuration string            `pulumi:"budgetDuration,optional"`
	Tags           []string          `pulumi:"tags,optional"`
	Metadata       map[string]string `pulumi:"metadata,optional"`
}

// TeamState embeds the inputs, mirroring `TeamProviderState extends
// TeamProviderInputs`, so stored state carries every input and Update/Delete
// see the same shape they always have.
type TeamState struct {
	TeamArgs
	// TeamID is the team_id actually in LiteLLM, resolved on create or adopt.
	TeamID string `pulumi:"teamId"`
}

// Annotate carries the schema defaults. It must be on the args type with a
// pointer receiver so SetDefault can take addresses of real fields; these are
// the same defaults teamProviderInputs applied in TypeScript, moved into the
// schema so both sides of a Diff see populated values.
func (a *TeamArgs) Annotate(ann infer.Annotator) {
	ann.SetDefault(&a.ProxyDeploymentName, "litellm")
	ann.SetDefault(&a.ProxyPort, 4000)
	ann.Describe(&a.DesiredTeamID, "Caller-requested team_id; empty lets LiteLLM assign one.")
}

// Check validates inputs.
//
// DefaultCheck must be called explicitly: implementing CustomCheck *replaces*
// infer's default, which is what decodes the inputs and applies every
// SetDefault above. Omitting it silently drops both.
func (TeamRecord) Check(ctx context.Context, req infer.CheckRequest) (infer.CheckResponse[TeamArgs], error) {
	args, failures, err := infer.DefaultCheck[TeamArgs](ctx, req.NewInputs)
	if err != nil {
		return infer.CheckResponse[TeamArgs]{Inputs: args, Failures: failures}, err
	}
	// This was the last hand-rolled copy of the idiom checkutil exists to own.
	// Sharing the helper is not just deduplication: the local loop had no way
	// to tell an unknown input from a missing one, so a TeamRecord whose
	// masterKey or proxyNamespace comes from a resource created in the same
	// update failed preview with a spurious "is required" (#378).
	checkutil.RequireNonEmpty(&failures, req.NewInputs,
		checkutil.NamedField{Name: "proxyNamespace", Value: args.ProxyNamespace},
		checkutil.NamedField{Name: "masterKey", Value: args.MasterKey},
		checkutil.NamedField{Name: "proxyDeploymentName", Value: args.ProxyDeploymentName},
		checkutil.NamedField{Name: "teamAlias", Value: args.TeamAlias},
	)
	return infer.CheckResponse[TeamArgs]{Inputs: args, Failures: failures}, nil
}

// Diff reproduces admin.ts:380-404.
//
// Only desiredTeamId forces replacement, and only when it is non-empty AND
// differs from the team we actually manage. Promoting an auto-assigned team to
// an explicit id that already equals the managed team is the same object, not a
// new one; an empty desired id means "keep the assigned one".
func (TeamRecord) Diff(_ context.Context, req infer.DiffRequest[TeamArgs, TeamState]) (p.DiffResponse, error) {
	olds, news := req.State, req.Inputs
	diffs := map[string]p.PropertyDiff{}

	managed := olds.TeamID
	if managed == "" {
		managed = olds.DesiredTeamID
	}
	if news.DesiredTeamID != "" && news.DesiredTeamID != managed {
		diffs["desiredTeamId"] = p.PropertyDiff{Kind: p.UpdateReplace}
	}

	// An admin-target change does not alter the remote team, but it must still
	// flow into stored state so a later update/delete targets the new
	// deployment and uses the new master key rather than the stale ones.
	if olds.AdminTarget.Changed(news.AdminTarget) {
		diffs["adminTarget"] = p.PropertyDiff{Kind: p.Update}
	}
	if olds.TeamAlias != news.TeamAlias {
		diffs["teamAlias"] = p.PropertyDiff{Kind: p.Update}
	}
	if !diffutil.StringsEqual(olds.Models, news.Models) {
		diffs["models"] = p.PropertyDiff{Kind: p.Update}
	}
	if !diffutil.Float64PtrEqual(olds.MaxBudget, news.MaxBudget) {
		diffs["maxBudget"] = p.PropertyDiff{Kind: p.Update}
	}
	if olds.BudgetDuration != news.BudgetDuration {
		diffs["budgetDuration"] = p.PropertyDiff{Kind: p.Update}
	}
	if !diffutil.StringsEqual(olds.Tags, news.Tags) {
		diffs["tags"] = p.PropertyDiff{Kind: p.Update}
	}
	if !diffutil.StringMapEqual(olds.Metadata, news.Metadata) {
		diffs["metadata"] = p.PropertyDiff{Kind: p.Update}
	}

	return p.DiffResponse{
		HasChanges:   len(diffs) > 0,
		DetailedDiff: diffs,
		// Create-before-delete, matching the dynamic provider. Contrast
		// litellm:Key, which must delete first because a key alias cannot be
		// duplicated.
		DeleteBeforeReplace: false,
	}, nil
}

// buildTeamBody is the /team/new body. Do NOT post it to /team/update: its
// "metadata" is the caller's map alone, and LiteLLM's /team/update replaces
// metadata wholesale. Every update goes through updateTeam, which swaps in the
// merged map.
func buildTeamBody(a TeamArgs, teamIDOverride string) map[string]any {
	body := map[string]any{
		"team_alias": a.TeamAlias,
		"models":     orEmptySlice(a.Models),
		"metadata":   orEmptyMap(a.Metadata),
	}
	// tags is a LiteLLM Enterprise feature — only send it when non-empty.
	if len(a.Tags) > 0 {
		body["tags"] = a.Tags
	}
	teamID := teamIDOverride
	if teamID == "" {
		teamID = a.DesiredTeamID
	}
	if teamID != "" {
		body["team_id"] = teamID
	}
	if a.MaxBudget != nil {
		body["max_budget"] = *a.MaxBudget
	}
	if a.BudgetDuration != "" {
		body["budget_duration"] = a.BudgetDuration
	}
	return body
}

// readTeamMetadata returns the team's current metadata as LiteLLM holds it.
//
// Metadata is deliberately map[string]any, not map[string]string: other owners
// write structured values (metadata.logging is a list of objects) and they must
// survive a round trip untouched. For the same reason the response is decoded
// with UseNumber: float64 rounds integers past 2^53, so a foreign
// {"account_id": 123456789012345678} would be rewritten corrupted.
//
// Three answers exist and only two are usable. "metadata": {...} is the map,
// and "metadata": null is an empty map (LiteLLM serialises a team with no
// metadata as null). A response with NO metadata key is unknown, not empty,
// and is an error: nothing in it says whether other owners wrote anything, so
// treating it as empty is the blind write this function exists to prevent.
// v1.104's /team/info always emits the key (litellm/models/team.py:71 declares
// `metadata: dict | None = None`, and team_endpoints.py:4856-5000 returns the
// model with no exclude_none), so an absent key means a shape this code was
// not written against. The only location read is inside team_info (or a bare
// team object): there metadata is never a sibling of team_info, and guessing
// at other locations would trade a loud refusal for a possible silent wipe.
//
// An unreadable team is an error, never an empty map.
func readTeamMetadata(ctx context.Context, c *httpxClient, teamID string) (map[string]any, error) {
	var raw json.RawMessage
	if err := call(ctx, c, "GET", "/team/info?team_id="+url.QueryEscape(teamID), nil, &raw, true); err != nil {
		return nil, err
	}
	var info map[string]any
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(&info); err != nil {
		return nil, fmt.Errorf("sector7: LiteLLM /team/info for %q returned an unparseable body: %w", teamID, err)
	}
	// LiteLLM wraps the team as {team_info: {...}}; tolerate a bare team object
	// (recognised by its team_id) as other versions return.
	obj := info
	if inner, ok := info["team_info"].(map[string]any); ok {
		obj = inner
	} else if _, ok := info["team_id"]; !ok {
		return nil, fmt.Errorf("sector7: LiteLLM /team/info for %q returned no team object", teamID)
	}
	m, present := obj["metadata"]
	if !present {
		return nil, fmt.Errorf("sector7: LiteLLM /team/info for %q has no metadata key, so its current metadata is unknown (not empty)", teamID)
	}
	switch m := m.(type) {
	case nil:
		return map[string]any{}, nil
	case map[string]any:
		return m, nil
	default:
		return nil, fmt.Errorf("sector7: LiteLLM /team/info for %q returned non-object metadata (%T)", teamID, m)
	}
}

// mergeTeamMetadata computes what /team/update must be sent so that Pulumi
// changes only the keys it owns.
//
// Ownership is the set of keys Pulumi has ever written to this team: those in
// previouslyOwned (the last-applied inputs) and those in desired. Owned keys
// are first dropped from current, then desired is laid over, so an owned key
// removed from the inputs is deleted while a key Pulumi never set (such as
// "logging") passes through untouched. current is not mutated.
func mergeTeamMetadata(current map[string]any, previouslyOwned, desired map[string]string) map[string]any {
	merged := make(map[string]any, len(current)+len(desired))
	for k, v := range current {
		merged[k] = v
	}
	for k := range previouslyOwned {
		delete(merged, k)
	}
	for k, v := range desired {
		merged[k] = v
	}
	return merged
}

// updateTeam is the single chokepoint for POST /team/update.
//
// LiteLLM replaces metadata wholesale on that endpoint, so sending Pulumi's map
// directly erases metadata written by other owners (garden's per-team
// metadata.logging callback routing, jmmaloney4/sector7#487). Routing every
// update, adoption included, through here means no caller can forget the
// read-merge: body's "metadata" is always overwritten with the merge, and if
// the team cannot be read the update is refused rather than sent blind.
//
// The read and write are two calls, so a writer landing in between can still be
// lost. The window is one round trip; closing it needs a server-side merge that
// LiteLLM does not offer.
func updateTeam(ctx context.Context, c *httpxClient, teamID string, body map[string]any, previouslyOwned, desired map[string]string) error {
	current, err := readTeamMetadata(ctx, c, teamID)
	if err != nil {
		return fmt.Errorf("sector7: refusing to update team %q without its current metadata (a blind write would erase keys other owners set): %w", teamID, err)
	}
	body["metadata"] = mergeTeamMetadata(current, previouslyOwned, desired)
	return call(ctx, c, "POST", "/team/update", body, nil, true)
}

// findTeamID looks for an existing team to adopt, matched by explicit team_id
// ONLY.
//
// Adoption is deliberately not done by team_alias: aliases are not unique on a
// LiteLLM admin plane, so matching one would let a new resource adopt and
// overwrite an unrelated team's models/budgets/metadata — an authorization
// boundary problem on a shared control plane.
func findTeamID(ctx context.Context, c *httpxClient, desired string) (string, error) {
	if desired == "" {
		return "", nil
	}
	var raw any
	if err := call(ctx, c, "GET", "/team/list", nil, &raw, true); err != nil {
		return "", err
	}
	for _, t := range teamsFrom(raw) {
		if id, ok := t["team_id"].(string); ok && id == desired {
			return id, nil
		}
	}
	return "", nil
}

func (r TeamRecord) Create(ctx context.Context, req infer.CreateRequest[TeamArgs]) (infer.CreateResponse[TeamState], error) {
	out := infer.CreateResponse[TeamState]{Output: TeamState{TeamArgs: req.Inputs}}
	if req.DryRun {
		return out, nil
	}

	c, done, err := connect(ctx, r.Transport, req.Inputs.AdminTarget)
	if err != nil {
		return out, err
	}
	defer done()

	existing, err := findTeamID(ctx, c, req.Inputs.DesiredTeamID)
	if err != nil {
		return out, err
	}

	teamID := existing
	if existing != "" {
		// Adopt and reconcile in one step. An adopted team may already carry
		// metadata from other owners, so this merges like any other update;
		// nothing was previously owned by this resource.
		if err := updateTeam(ctx, c, existing, buildTeamBody(req.Inputs, existing), nil, req.Inputs.Metadata); err != nil {
			return out, err
		}
	} else {
		var resp struct {
			TeamID string `json:"team_id"`
		}
		// Never retried: a retried /team/new after a timeout that actually
		// succeeded would create a duplicate team.
		if err := call(ctx, c, "POST", "/team/new", buildTeamBody(req.Inputs, ""), &resp, false); err != nil {
			return out, err
		}
		teamID = resp.TeamID
		if teamID == "" {
			teamID = req.Inputs.DesiredTeamID
		}
	}
	if teamID == "" {
		return out, fmt.Errorf("sector7: LiteLLM /team/new returned no team_id")
	}

	out.ID = teamID
	out.Output.TeamID = teamID
	return out, nil
}

func (r TeamRecord) Update(ctx context.Context, req infer.UpdateRequest[TeamArgs, TeamState]) (infer.UpdateResponse[TeamState], error) {
	out := infer.UpdateResponse[TeamState]{Output: TeamState{TeamArgs: req.Inputs, TeamID: req.ID}}
	if req.DryRun {
		return out, nil
	}

	c, done, err := connect(ctx, r.Transport, req.Inputs.AdminTarget)
	if err != nil {
		return out, err
	}
	defer done()

	// Keyed on the Pulumi resource id, which is the LiteLLM team_id — not on
	// news.DesiredTeamID, which may be empty for an auto-assigned team.
	body := buildTeamBody(req.Inputs, req.ID)
	applyClearedFields(body,
		req.State.MaxBudget, req.Inputs.MaxBudget,
		req.State.BudgetDuration, req.Inputs.BudgetDuration,
		req.State.Tags, req.Inputs.Tags)

	if err := updateTeam(ctx, c, req.ID, body, req.State.Metadata, req.Inputs.Metadata); err != nil {
		return out, err
	}
	return out, nil
}

func (r TeamRecord) Delete(ctx context.Context, req infer.DeleteRequest[TeamState]) (infer.DeleteResponse, error) {
	if req.ID == "" {
		return infer.DeleteResponse{}, nil
	}
	c, done, err := connect(ctx, r.Transport, req.State.AdminTarget)
	if err != nil {
		return infer.DeleteResponse{}, err
	}
	defer done()

	// Tolerate "already gone" — see the equivalent note in key.go Delete.
	if err := call(ctx, c, "POST", "/team/delete", map[string]any{"team_ids": []string{req.ID}}, nil, true); err != nil && !isMissingObject(err) {
		return infer.DeleteResponse{}, err
	}
	return infer.DeleteResponse{}, nil
}

// Deliberately NO Read: the dynamic teamProvider had none, and adding refresh
// semantics to a resource that has never had them is a separate,
// independently-reviewable change. The whole point of this migration is that a
// bad refresh must not be able to touch live resources.
//
// If a Read is ever added it must NOT copy remote metadata into state.Metadata.
// updateTeam treats state.Metadata as the keys Pulumi owns (the last-applied
// inputs), so a refresh that imported foreign keys such as "logging" would
// make the next update delete them.
