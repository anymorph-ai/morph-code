package memory

import (
	"context"
	"fmt"
	"time"
)

// Phase identifies the pipeline stage executing a model completion.
type Phase string

const (
	PhaseExtract     Phase = "extract"
	PhaseConsolidate Phase = "consolidate"
)

// CompletionRequest is the provider-agnostic input to MemoryCompleter.
type CompletionRequest struct {
	Phase           Phase
	MemberID        string
	ThreadID        string
	SystemPrompt    string
	UserPrompt      string
	JSONSchema      []byte
	ModelID         string
	ReasoningEffort string
	MaxOutputTokens int
	Timeout         time.Duration
}

// CompletionResult carries the model output and usage accounting.
type CompletionResult struct {
	Content         string
	ModelUsed       string
	ProviderUsed    string
	ReasoningEffort string
	RoutedAccount   string
	InputTokens     int
	OutputTokens    int
	CachedTokens    int
}

// MemoryCompleter abstracts LLM calls for Phase 1 extraction (MorphWorkerLuna / BYOK)
// and Phase 2 consolidation (AgyACP / BYOK). Implementations MUST fail explicitly rather
// than silently substituting a different model.
type MemoryCompleter interface {
	Complete(ctx context.Context, req CompletionRequest) (CompletionResult, error)
}

// FuncCompleter adapts a plain function into a MemoryCompleter (used for BYOK / tests).
type FuncCompleter func(ctx context.Context, req CompletionRequest) (CompletionResult, error)

func (f FuncCompleter) Complete(ctx context.Context, req CompletionRequest) (CompletionResult, error) {
	if f == nil {
		return CompletionResult{}, fmt.Errorf("memory completer function is nil")
	}
	return f(ctx, req)
}
