package agent

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestRequestEnvSyncEnvKeySavesSecretBlind(t *testing.T) {
	saved := map[string]string{}
	var capturedItem model.QuestionItem

	env := ToolEnv{
		AskUser: func(_ context.Context, _ string, _ string, questions []model.QuestionItem) (model.QuestionResponse, error) {
			if len(questions) != 1 {
				t.Fatalf("expected 1 question, got %d", len(questions))
			}
			capturedItem = questions[0]
			return model.QuestionResponse{
				Action:  "accept",
				Answers: map[string][]string{questions[0].ID: {"super-secret-op-key-999"}},
			}, nil
		},
		SaveProjectEnv: func(values map[string]string, source string) error {
			if source != "manual" {
				t.Fatalf("expected manual source, got %q", source)
			}
			for k, v := range values {
				saved[k] = v
			}
			return nil
		},
	}

	raw, _ := json.Marshal(map[string]any{
		"env_key": "OPERATOR_KEY",
		"reason":  "Needed to query production scheduler task diagnostics",
	})
	out := execRequestEnvSyncTool(context.Background(), env, raw)
	if out.IsError {
		t.Fatalf("unexpected error: %s", out.Text())
	}
	if capturedItem.EnvKey != "OPERATOR_KEY" || !capturedItem.IsSecret || !capturedItem.SaveToProject {
		t.Fatalf("unexpected question item metadata: %+v", capturedItem)
	}
	if saved["OPERATOR_KEY"] != "super-secret-op-key-999" {
		t.Fatalf("expected OPERATOR_KEY saved, got %+v", saved)
	}
	if got := out.Text(); containsString(got, "super-secret-op-key-999") {
		t.Fatalf("plaintext secret leaked into tool output: %s", got)
	}
}

func TestRequestEnvSyncCLIPresetMacSynced(t *testing.T) {
	var capturedItem model.QuestionItem
	env := ToolEnv{
		AskUser: func(_ context.Context, _ string, _ string, questions []model.QuestionItem) (model.QuestionResponse, error) {
			capturedItem = questions[0]
			return model.QuestionResponse{
				Action:  "accept",
				Answers: map[string][]string{"__synced__": {"true"}},
			}, nil
		},
	}
	raw, _ := json.Marshal(map[string]any{
		"cli_preset": "gcloud",
		"reason":     "gcloud credentials needed for task inspection",
	})
	out := execRequestEnvSyncTool(context.Background(), env, raw)
	if out.IsError {
		t.Fatalf("unexpected error: %s", out.Text())
	}
	if capturedItem.CLIPreset != "gcloud" || !capturedItem.IsSecret {
		t.Fatalf("unexpected cli preset question: %+v", capturedItem)
	}
	if !containsString(out.Text(), "synced from the user's Mac") {
		t.Fatalf("expected Mac sync confirmation, got: %s", out.Text())
	}
}

func TestEnsureToolchainDetectsExistingBinary(t *testing.T) {
	raw, _ := json.Marshal(map[string]any{"tools": []string{"sh"}})
	out := execEnsureToolchainTool(context.Background(), ToolEnv{}, raw)
	if out.IsError {
		t.Fatalf("unexpected error: %s", out.Text())
	}
	if !containsString(out.Text(), "Already available") && !containsString(out.Text(), "already available") {
		t.Fatalf("expected sh to be detected as already available, got: %s", out.Text())
	}
}

func containsString(haystack, needle string) bool {
	return len(needle) == 0 || (len(haystack) >= len(needle) && stringIndex(haystack, needle) >= 0)
}

func stringIndex(s, sub string) int {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return i
		}
	}
	return -1
}
