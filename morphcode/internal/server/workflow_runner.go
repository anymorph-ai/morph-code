package server

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"slices"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

// startWorkflowRunAsync runs a workflow run in the background. At most one runner works on a run at a time.
func (s *Server) startWorkflowRunAsync(runID string) {
	s.workflowMu.Lock()
	defer s.workflowMu.Unlock()
	if _, running := s.workflowCancels[runID]; running {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.workflowCancels[runID] = cancel
	go s.executeWorkflowRun(ctx, runID)
}

// cancelWorkflowRunExecution stops the runner of a run and the turn it runs on its thread.
func (s *Server) cancelWorkflowRunExecution(runID, threadID string) {
	s.workflowMu.Lock()
	if cancel, ok := s.workflowCancels[runID]; ok {
		cancel()
		delete(s.workflowCancels, runID)
	}
	s.workflowMu.Unlock()
	if threadID != "" {
		if lt := s.turnFor(threadID); lt != nil {
			lt.cancel()
		}
	}
}

// cancelWorkflowRunsForWorkflow stops every unfinished run of a workflow.
func (s *Server) cancelWorkflowRunsForWorkflow(workflowID string) {
	wf, err := s.store.GetWorkflow(workflowID)
	if err != nil {
		return
	}
	for _, r := range s.store.ListWorkflowRuns(wf.MemberID, workflowID, "", false, 200) {
		if !r.Status.IsTerminal() {
			s.cancelWorkflowRunExecution(r.ID, r.ThreadID)
		}
	}
}

// ResumeWorkflowRuns restarts the runs left queued or running when the daemon stopped. Runs waiting for a
// human answer stay parked until they are signalled.
func (s *Server) ResumeWorkflowRuns() {
	for _, run := range s.store.ListResumableWorkflowRuns() {
		s.startWorkflowRunAsync(run.ID)
	}
}

// executeWorkflowRun advances a run step by step, checkpointing after each one. It exits at an ask step so no
// goroutine waits on a human; the signal starts a new runner.
func (s *Server) executeWorkflowRun(ctx context.Context, runID string) {
	parked := false
	defer func() {
		// A cancelled ctx means cancelWorkflowRunExecution already removed this runner's handle under the lock,
		// and any handle now stored belongs to a newer runner.
		s.workflowMu.Lock()
		owned := ctx.Err() == nil
		if owned {
			if cancel, ok := s.workflowCancels[runID]; ok {
				cancel()
				delete(s.workflowCancels, runID)
			}
		}
		s.workflowMu.Unlock()
		// A signal that lands while this runner is still exiting finds its handle and does not start a runner,
		// so pick the run up again here.
		if owned && parked {
			if run, err := s.store.GetWorkflowRun(runID); err == nil &&
				(run.Status == model.WorkflowRunQueued || run.Status == model.WorkflowRunRunning) {
				s.startWorkflowRunAsync(runID)
			}
		}
	}()
	for {
		if ctx.Err() != nil {
			return
		}
		run, err := s.store.GetWorkflowRun(runID)
		if err != nil || run.Status.IsTerminal() {
			return
		}
		if run.Status == model.WorkflowRunWaitingInput {
			parked = true
			return
		}
		wf, err := s.store.GetWorkflow(run.WorkflowID)
		if err != nil {
			return
		}
		if run.CurrentStepIndex >= len(wf.Steps) {
			s.updateLiveWorkflowRun(runID, wf.Steps, func(r *model.WorkflowRun) {
				r.Status = model.WorkflowRunCompleted
				r.PendingAsk = nil
			})
			return
		}
		idx := run.CurrentStepIndex
		step := wf.Steps[idx]
		switch step.Kind {
		case model.WorkflowStepAsk:
			s.updateLiveWorkflowRun(runID, wf.Steps, func(r *model.WorkflowRun) {
				now := workflowNow()
				r.Status = model.WorkflowRunWaitingInput
				r.PendingAsk = &model.WorkflowPendingAsk{
					StepID:        step.ID,
					StepIndex:     idx,
					Title:         step.QuestionTitle,
					Detail:        step.QuestionDetail,
					Choices:       slices.Clone(step.Choices),
					RequireReason: step.RequireReason,
					AskedAt:       now,
				}
				r.StepStates[idx].Status = "waiting_input"
				if r.StepStates[idx].StartedAt == "" {
					r.StepStates[idx].StartedAt = now
				}
			})
			parked = true
			return
		case model.WorkflowStepPrompt:
			if !s.runWorkflowPromptStep(ctx, run, wf, idx) {
				return
			}
		default:
			s.failWorkflowStep(runID, wf.Steps, idx, "unknown step kind "+string(step.Kind))
			return
		}
	}
}

// runWorkflowPromptStep runs one prompt step as a turn on the run's thread and checkpoints its reply. It
// reports whether the runner should go on to the next step.
func (s *Server) runWorkflowPromptStep(ctx context.Context, run model.WorkflowRun, wf model.WorkflowDefinition, idx int) bool {
	step := wf.Steps[idx]
	prompt := renderWorkflowPrompt(step.Prompt, run, idx)
	if !s.updateLiveWorkflowRun(run.ID, wf.Steps, func(r *model.WorkflowRun) {
		r.Status = model.WorkflowRunRunning
		r.PendingAsk = nil
		r.StepStates[idx].Status = "running"
		r.StepStates[idx].Error = ""
		r.StepStates[idx].StartedAt = workflowNow()
	}) {
		return false
	}
	proj, err := s.store.GetProject(wf.ProjectID)
	if err != nil {
		s.failWorkflowStep(run.ID, wf.Steps, idx, "project "+wf.ProjectID+" no longer exists")
		return false
	}
	modelID := firstNonEmpty(step.Model, proj.DefaultModel)
	target := proj.DefaultTarget
	accessMode := firstNonEmpty(step.AccessMode, model.AccessDefaultPermissions)
	effort := firstNonEmpty(step.ReasoningEffort, model.EffortMedium)

	var th model.Thread
	if run.ThreadID != "" {
		if th, err = s.store.GetThread(run.ThreadID); err != nil {
			s.failWorkflowStep(run.ID, wf.Steps, idx, "thread "+run.ThreadID+" no longer exists")
			return false
		}
	} else {
		provider, _ := router.ResolveModelProvider(modelID, prompt)
		th, err = s.createThread(s.langContext(wf.MemberID), proj, model.Thread{
			ProjectID:       proj.ID,
			MemberID:        wf.MemberID,
			Title:           wf.Name,
			Model:           modelID,
			Provider:        provider,
			ExecutionTarget: target,
			AccessMode:      accessMode,
			ReasoningEffort: effort,
		}, "")
		if err != nil {
			s.failWorkflowStep(run.ID, wf.Steps, idx, err.Error())
			return false
		}
		if !s.updateLiveWorkflowRun(run.ID, wf.Steps, func(r *model.WorkflowRun) { r.ThreadID = th.ID }) {
			return false
		}
	}
	if ctx.Err() != nil {
		s.cancelWorkflowStep(run.ID, wf.Steps, idx)
		return false
	}

	lt, ok := s.reserveTurnForMember(th.ID, wf.MemberID)
	if !ok {
		s.failWorkflowStep(run.ID, wf.Steps, idx, "thread busy")
		return false
	}
	started, err := s.startTurn(lt, th, wf.MemberID, model.PromptInput{
		Prompt:          prompt,
		Model:           modelID,
		ExecutionTarget: target,
		AccessMode:      accessMode,
		ReasoningEffort: effort,
	})
	if err != nil {
		s.failWorkflowStep(run.ID, wf.Steps, idx, err.Error())
		return false
	}
	if started.approval != nil {
		s.failWorkflowStep(run.ID, wf.Steps, idx, "step requires interactive approval")
		return false
	}
	turnDone := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			lt.cancel()
		case <-turnDone:
		}
	}()
	started.run()
	close(turnDone)

	if ctx.Err() != nil {
		s.cancelWorkflowStep(run.ID, wf.Steps, idx)
		return false
	}
	th, err = s.store.GetThread(th.ID)
	if err != nil {
		s.failWorkflowStep(run.ID, wf.Steps, idx, "thread no longer exists")
		return false
	}
	msgs := s.store.ListMessages(th.ID)
	if th.Status == model.ThreadError {
		msg := "turn failed"
		if n := len(msgs); n > 0 {
			if text := strings.TrimSpace(msgs[n-1].Content); text != "" {
				msg = text
			}
		}
		s.failWorkflowStep(run.ID, wf.Steps, idx, msg)
		return false
	}
	output := ""
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" {
			output = strings.TrimSpace(msgs[i].Content)
			break
		}
	}
	return s.updateLiveWorkflowRun(run.ID, wf.Steps, func(r *model.WorkflowRun) {
		st := &r.StepStates[idx]
		st.Status = "completed"
		st.Output = output
		st.CompletedAt = workflowNow()
		r.CurrentStepIndex = idx + 1
		if r.CurrentStepIndex >= len(wf.Steps) {
			r.Status = model.WorkflowRunCompleted
		}
	})
}

// updateLiveWorkflowRun applies mut to a run that has not finished, with a state for every step. It reports
// whether the run was updated; a finished or deleted run is left as it is.
func (s *Server) updateLiveWorkflowRun(runID string, steps []model.WorkflowStep, mut func(*model.WorkflowRun)) bool {
	_, err := s.store.UpdateWorkflowRun(runID, func(r *model.WorkflowRun) error {
		if r.Status.IsTerminal() {
			return errWorkflowRunTerminal
		}
		ensureWorkflowStepStates(r, steps)
		mut(r)
		return nil
	})
	if err != nil && !errors.Is(err, errWorkflowRunTerminal) {
		log.Printf("workflow run %s: checkpoint: %v", runID, err)
	}
	return err == nil
}

// failWorkflowStep marks the step and its run failed with msg.
func (s *Server) failWorkflowStep(runID string, steps []model.WorkflowStep, idx int, msg string) {
	s.updateLiveWorkflowRun(runID, steps, func(r *model.WorkflowRun) {
		now := workflowNow()
		if idx >= 0 && idx < len(r.StepStates) {
			st := &r.StepStates[idx]
			st.Status = "failed"
			st.Error = msg
			st.CompletedAt = now
		}
		r.Status = model.WorkflowRunFailed
		r.Error = msg
		r.PendingAsk = nil
		r.CompletedAt = now
	})
}

// cancelWorkflowStep marks the step and its run cancelled.
func (s *Server) cancelWorkflowStep(runID string, steps []model.WorkflowStep, idx int) {
	s.updateLiveWorkflowRun(runID, steps, func(r *model.WorkflowRun) {
		now := workflowNow()
		if idx >= 0 && idx < len(r.StepStates) {
			st := &r.StepStates[idx]
			if st.Status != "completed" && st.Status != "failed" {
				st.Status = "cancelled"
				st.CompletedAt = now
			}
		}
		r.Status = model.WorkflowRunCancelled
		r.PendingAsk = nil
		r.CompletedAt = now
	})
}

// ensureWorkflowStepStates gives the run a state for every step of the definition, for runs created before
// the definition gained steps.
func ensureWorkflowStepStates(r *model.WorkflowRun, steps []model.WorkflowStep) {
	for i := len(r.StepStates); i < len(steps); i++ {
		st := steps[i]
		r.StepStates = append(r.StepStates, model.WorkflowStepState{StepID: st.ID, StepIndex: i, Kind: st.Kind, Name: st.Name, Status: "pending"})
	}
}

// renderWorkflowPrompt fills a prompt step's placeholders from the run's trigger and earlier steps.
func renderWorkflowPrompt(prompt string, run model.WorkflowRun, idx int) string {
	var previousOutput, signalChoice, signalReason string
	foundOutput, foundSignal := false, false
	for i := min(idx, len(run.StepStates)) - 1; i >= 0 && !(foundOutput && foundSignal); i-- {
		st := run.StepStates[i]
		if st.Status != "completed" {
			continue
		}
		switch {
		case st.Kind == model.WorkflowStepPrompt && !foundOutput:
			previousOutput, foundOutput = st.Output, true
		case st.Kind == model.WorkflowStepAsk && !foundSignal:
			signalChoice, signalReason, foundSignal = st.SignalChoice, st.SignalReason, true
		}
	}
	return strings.NewReplacer(
		"{{payload}}", run.PayloadJSON,
		"{{input}}", workflowPayloadInput(run.PayloadJSON),
		"{{subjectUrl}}", run.SubjectURL,
		"{{previousOutput}}", previousOutput,
		"{{signalChoice}}", signalChoice,
		"{{signalReason}}", signalReason,
	).Replace(prompt)
}

// workflowPayloadInput is the payload's string "input" field, or the whole payload when it has none.
func workflowPayloadInput(payload string) string {
	var obj map[string]any
	if json.Unmarshal([]byte(payload), &obj) == nil {
		if v, ok := obj["input"].(string); ok {
			return v
		}
	}
	return payload
}
