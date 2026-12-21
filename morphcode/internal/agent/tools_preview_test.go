package agent

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

func TestOpenPreviewToolRegistrationAndExecution(t *testing.T) {
	reg := NewDefaultRegistry(false)
	def, _, ok := reg.Get(OpenPreviewToolName)
	if !ok {
		t.Fatalf("%s must be registered in the default coding registry", OpenPreviewToolName)
	}
	if def.Mutating {
		t.Fatalf("%s launches a read-only workspace preview and must not require workspace-mutation approval", OpenPreviewToolName)
	}
	if _, _, ok := NewStaffRegistry(false).Get(OpenPreviewToolName); ok {
		t.Fatalf("%s is a local Morph Code tool and must not be in the Staff registry", OpenPreviewToolName)
	}

	var got PreviewOpenInput
	env := ToolEnv{
		OpenPreview: func(_ context.Context, in PreviewOpenInput) (string, error) {
			got = in
			return `{"status":"ready","url":"http://127.0.0.1:41234/w/anymorph/visibility?preview=mock"}`, nil
		},
	}
	out := execToolForTest(t, reg, env, OpenPreviewToolName, `{"path":" /w/anymorph/visibility?preview=mock ","preset_id":"dashboard-design","mode":"DEV"}`)
	if out.IsError {
		t.Fatalf("open_preview failed: %s", out.Text())
	}
	if got.Path != "/w/anymorph/visibility?preview=mock" || got.PresetID != "dashboard-design" || got.Mode != "dev" {
		t.Fatalf("unexpected parsed input: %+v", got)
	}

	// Empty object is valid (defaults).
	if out := execToolForTest(t, reg, env, OpenPreviewToolName, `{}`); out.IsError {
		t.Fatalf("empty args must succeed: %s", out.Text())
	}
	// Invalid mode rejected.
	if out := execToolForTest(t, reg, env, OpenPreviewToolName, `{"mode":"bogus"}`); !out.IsError {
		t.Fatalf("invalid mode must fail")
	}
	// Missing hook fails cleanly.
	if out := execToolForTest(t, reg, ToolEnv{}, OpenPreviewToolName, `{}`); !out.IsError || !strings.Contains(out.Text(), "not available") {
		t.Fatalf("expected unavailable error, got %q (isErr=%v)", out.Text(), out.IsError)
	}
	if title := ToolDisplayTitle(OpenPreviewToolName, json.RawMessage(`{"path":"/design-system"}`)); !strings.Contains(title, "/design-system") {
		t.Fatalf("unexpected ToolDisplayTitle: %q", title)
	}
}

func TestSystemPromptPreviewGuidanceGatedOnAvailability(t *testing.T) {
	withPreview, _ := BuildSystemPromptParts(SystemPromptOptions{PreviewAvailable: true})
	if !strings.Contains(withPreview, OpenPreviewToolName) {
		t.Fatalf("expected %s guidance when PreviewAvailable is true", OpenPreviewToolName)
	}
	withoutPreview, _ := BuildSystemPromptParts(SystemPromptOptions{PreviewAvailable: false})
	if strings.Contains(withoutPreview, OpenPreviewToolName) {
		t.Fatalf("must not mention %s when PreviewAvailable is false", OpenPreviewToolName)
	}
}
