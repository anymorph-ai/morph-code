package model

import "slices"

// WorkflowTriggerType says how a workflow run starts.
type WorkflowTriggerType string

const (
	WorkflowTriggerManual  WorkflowTriggerType = "manual"
	WorkflowTriggerWebhook WorkflowTriggerType = "webhook"
)

// WorkflowStepKind says what a workflow step does: run an agent prompt or wait for a human answer.
type WorkflowStepKind string

const (
	WorkflowStepPrompt WorkflowStepKind = "prompt"
	WorkflowStepAsk    WorkflowStepKind = "ask"
)

// WorkflowRunStatus is the lifecycle state of a checkpointed workflow run.
type WorkflowRunStatus string

const (
	WorkflowRunQueued       WorkflowRunStatus = "queued"
	WorkflowRunRunning      WorkflowRunStatus = "running"
	WorkflowRunWaitingInput WorkflowRunStatus = "waiting_input"
	WorkflowRunCompleted    WorkflowRunStatus = "completed"
	WorkflowRunFailed       WorkflowRunStatus = "failed"
	WorkflowRunCancelled    WorkflowRunStatus = "cancelled"
)

// IsTerminal reports whether a run in this status will never advance again.
func (s WorkflowRunStatus) IsTerminal() bool {
	switch s {
	case WorkflowRunCompleted, WorkflowRunFailed, WorkflowRunCancelled:
		return true
	}
	return false
}

// WorkflowStep is one ordered step of a workflow definition.
type WorkflowStep struct {
	ID              string           `json:"id"`
	Name            string           `json:"name,omitempty"`
	Kind            WorkflowStepKind `json:"kind"`
	Prompt          string           `json:"prompt,omitempty"`
	Model           string           `json:"model,omitempty"`
	AccessMode      AccessMode       `json:"accessMode,omitempty"`
	ReasoningEffort ReasoningEffort  `json:"reasoningEffort,omitempty"`
	QuestionTitle   string           `json:"questionTitle,omitempty"`
	QuestionDetail  string           `json:"questionDetail,omitempty"`
	Choices         []string         `json:"choices,omitempty"`
	RequireReason   bool             `json:"requireReason,omitempty"`
}

// WorkflowDefinition is a member's reusable, ordered list of steps started manually or by a webhook.
type WorkflowDefinition struct {
	ID           string              `json:"id"`
	MemberID     string              `json:"memberId"`
	OrgID        string              `json:"orgId,omitempty"`
	ProjectID    string              `json:"projectId"`
	Name         string              `json:"name"`
	Description  string              `json:"description,omitempty"`
	Enabled      bool                `json:"enabled"`
	TriggerType  WorkflowTriggerType `json:"triggerType"`
	WebhookToken string              `json:"webhookToken,omitempty"`
	Tags         []string            `json:"tags,omitempty"`
	Steps        []WorkflowStep      `json:"steps"`
	CreatedAt    string              `json:"createdAt"`
	UpdatedAt    string              `json:"updatedAt"`
}

// WorkflowPendingAsk is the question a run is waiting on at an ask step.
type WorkflowPendingAsk struct {
	StepID        string   `json:"stepId"`
	StepIndex     int      `json:"stepIndex"`
	Title         string   `json:"title"`
	Detail        string   `json:"detail,omitempty"`
	Choices       []string `json:"choices,omitempty"`
	RequireReason bool     `json:"requireReason,omitempty"`
	AskedAt       string   `json:"askedAt"`
}

// WorkflowStepState is the checkpointed result of one step in a run.
type WorkflowStepState struct {
	StepID       string           `json:"stepId"`
	StepIndex    int              `json:"stepIndex"`
	Kind         WorkflowStepKind `json:"kind"`
	Name         string           `json:"name,omitempty"`
	Status       string           `json:"status"`
	Output       string           `json:"output,omitempty"`
	SignalChoice string           `json:"signalChoice,omitempty"`
	SignalReason string           `json:"signalReason,omitempty"`
	Error        string           `json:"error,omitempty"`
	StartedAt    string           `json:"startedAt,omitempty"`
	CompletedAt  string           `json:"completedAt,omitempty"`
}

// WorkflowRun is one checkpointed execution of a workflow definition.
type WorkflowRun struct {
	ID               string              `json:"id"`
	WorkflowID       string              `json:"workflowId"`
	MemberID         string              `json:"memberId"`
	OrgID            string              `json:"orgId,omitempty"`
	ProjectID        string              `json:"projectId"`
	Trigger          string              `json:"trigger"`
	Status           WorkflowRunStatus   `json:"status"`
	CurrentStepIndex int                 `json:"currentStepIndex"`
	StepStates       []WorkflowStepState `json:"stepStates"`
	ThreadID         string              `json:"threadId,omitempty"`
	SubjectURL       string              `json:"subjectUrl,omitempty"`
	Tags             []string            `json:"tags,omitempty"`
	DeliveryKey      string              `json:"deliveryKey,omitempty"`
	PayloadJSON      string              `json:"payloadJson,omitempty"`
	PendingAsk       *WorkflowPendingAsk `json:"pendingAsk,omitempty"`
	Error            string              `json:"error,omitempty"`
	CreatedAt        string              `json:"createdAt"`
	UpdatedAt        string              `json:"updatedAt"`
	CompletedAt      string              `json:"completedAt,omitempty"`
}

// CopyWorkflowDefinition returns a deep copy that shares no slices with wf.
func CopyWorkflowDefinition(wf WorkflowDefinition) WorkflowDefinition {
	out := wf
	out.Tags = slices.Clone(wf.Tags)
	out.Steps = make([]WorkflowStep, len(wf.Steps))
	for i, st := range wf.Steps {
		st.Choices = slices.Clone(st.Choices)
		out.Steps[i] = st
	}
	return out
}

// CopyWorkflowRun returns a deep copy that shares no slices or pointers with run.
func CopyWorkflowRun(run WorkflowRun) WorkflowRun {
	out := run
	out.Tags = slices.Clone(run.Tags)
	out.StepStates = slices.Clone(run.StepStates)
	if out.StepStates == nil {
		out.StepStates = []WorkflowStepState{}
	}
	if run.PendingAsk != nil {
		ask := *run.PendingAsk
		ask.Choices = slices.Clone(run.PendingAsk.Choices)
		out.PendingAsk = &ask
	}
	return out
}
