package agent

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// The ask_user schema only exposes option labels, so every option arrived with an
// empty value. Clients key options by value, which rendered the first option twice
// and returned "" as the answer.
func TestAskUserFillsOptionValuesFromLabels(t *testing.T) {
	var captured []model.QuestionItem
	env := ToolEnv{
		AskUser: func(_ context.Context, _ string, _ string, questions []model.QuestionItem) (model.QuestionResponse, error) {
			captured = questions
			return model.QuestionResponse{
				Action:  "accept",
				Answers: map[string][]string{questions[0].ID: {questions[0].Options[1].Value}},
			}, nil
		},
	}

	raw, _ := json.Marshal(map[string]any{
		"questions": []map[string]any{{
			"question": "이 Slack 발송 승인 2건은 어떻게 할까요?",
			"options": []map[string]any{
				{"label": "거절해서 지우기", "description": "메시지를 보내지 않습니다."},
				{"label": "그대로 두기"},
				{"label": "직접 값", "value": "custom"},
			},
		}},
	})

	out := execAskUserTool(context.Background(), env, raw)
	if out.IsError {
		t.Fatalf("unexpected error: %s", out.Blocks[0].Text)
	}
	if len(captured) != 1 || len(captured[0].Options) != 3 {
		t.Fatalf("unexpected questions: %+v", captured)
	}
	want := []string{"거절해서 지우기", "그대로 두기", "custom"}
	for i, opt := range captured[0].Options {
		if opt.Value != want[i] {
			t.Fatalf("option %d value = %q, want %q", i, opt.Value, want[i])
		}
	}
	if out.Blocks[0].Text != `User answers: {"q1":["그대로 두기"]}` {
		t.Fatalf("unexpected output: %s", out.Blocks[0].Text)
	}
}

func TestAskUserDisambiguatesDuplicateOptionValues(t *testing.T) {
	var captured []model.QuestionItem
	env := ToolEnv{
		AskUser: func(_ context.Context, _ string, _ string, questions []model.QuestionItem) (model.QuestionResponse, error) {
			captured = questions
			return model.QuestionResponse{Action: "decline"}, nil
		},
	}

	raw, _ := json.Marshal(map[string]any{
		"questions": []map[string]any{{
			"question": "Pick one",
			"options":  []map[string]any{{"label": "Same"}, {"label": "Same"}},
		}},
	})

	execAskUserTool(context.Background(), env, raw)
	opts := captured[0].Options
	if opts[0].Value == opts[1].Value {
		t.Fatalf("duplicate option values must be disambiguated: %+v", opts)
	}
}
