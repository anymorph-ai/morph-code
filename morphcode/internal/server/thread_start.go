package server

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func (s *Server) threadHarnessSettings(memberID string, th model.Thread) model.HarnessConfig {
	cfg := s.LoadHarnessSettings(memberID, th.ProjectID)
	if th.HarnessEngine != "" {
		if cfg.ProviderHarnesses == nil {
			cfg.ProviderHarnesses = defaultProviderHarnesses()
		}
		cfg.ProviderHarnesses[string(th.HarnessProvider)] = th.HarnessEngine
	}
	return cfg
}

// Bind only the turn's execution choices. Never copy the source session, history,
// environment, workspace or credentials into the independent thread.
func (s *Server) newThreadStarter(req harness.TurnRequest) agent.ThreadStarter {
	accessMode := req.AccessMode.Normalized()
	if req.ThreadID == "" || req.MemberID == "" || req.IsStaff || req.IsInternalMemory || req.Unattended || accessMode == model.AccessPlan {
		return nil
	}
	memberID, modelID, effort := req.MemberID, req.ModelID, req.ReasoningEffort
	if req.AutoDecision != nil && req.AutoDecision.ModelID != "" {
		modelID = req.AutoDecision.ModelID
	}
	parentHarnesses := req.ProviderHarnesses
	return func(ctx context.Context, in agent.ThreadStartInput) (string, error) {
		proj, err := s.threadStartProject(memberID, in.Project)
		if err != nil {
			return "", err
		}
		if in.Model != "" || in.Effort != "" {
			opt, err := s.threadStartModel(ctx, memberID, firstNonEmpty(in.Model, modelID))
			if err != nil {
				return "", err
			}
			in.Model = opt.ID
			if in.Effort != "" && !slices.Contains(opt.Efforts, in.Effort) {
				return "", fmt.Errorf("%s does not support effort %s; supported: %v", opt.ID, in.Effort, opt.Efforts)
			}
			if in.Effort == "" && len(opt.Efforts) > 0 {
				in.Effort = effort.Nearest(opt.Efforts)
			}
		}
		in.Model = firstNonEmpty(in.Model, modelID)
		in.Effort = firstNonEmpty(in.Effort, effort, model.EffortMedium)
		targetProvider, _ := s.resolveModelProvider(in.Model, in.Prompt)
		if in.Harness == "" && !isAutoModel(in.Model) && in.Model != model.ModelOrchestrator {
			provider, _ := s.resolveModelProvider(modelID, "")
			if targetProvider == provider {
				in.Harness = parentHarnesses[string(provider)]
				// Match selectAdapter when a configured Claude/Codex CLI isn't installed.
				if in.Harness == model.HarnessEngineNative && provider != model.ProviderAgy && !s.orch.NativeCLIAvailable(provider) {
					in.Harness = model.HarnessEngineMorphcode
				}
			}
		}
		th := model.Thread{
			MemberID: memberID, ProjectID: proj.ID, Title: in.Title, TitleLocked: in.Title != "",
			Model: in.Model, Provider: targetProvider, ReasoningEffort: in.Effort,
			ExecutionTarget: proj.DefaultTarget.Normalized(), AccessMode: accessMode,
		}
		if in.Harness != "" {
			if isAutoModel(in.Model) || in.Model == model.ModelOrchestrator {
				return "", fmt.Errorf("choose a concrete model to specify a harness")
			}
			if targetProvider == model.ProviderAgy && in.Harness != model.HarnessEngineNative {
				return "", fmt.Errorf("agy requires the native harness")
			}
			if in.Harness == model.HarnessEngineNative && !s.orch.NativeCLIAvailable(targetProvider) {
				return "", fmt.Errorf("native CLI unavailable for %s", targetProvider)
			}
			th.HarnessProvider, th.HarnessEngine = targetProvider, in.Harness
		}
		return s.launchThread(ctx, proj, th, in.Prompt)
	}
}

func (s *Server) threadStartProject(memberID, name string) (model.Project, error) {
	var matches []model.Project
	var choices []string
	for _, p := range s.listMemberProjects(memberID) {
		if !s.recordOwnedBy(p.MemberID, memberID) {
			continue
		}
		if p.ID == name {
			return p, nil
		}
		if strings.EqualFold(p.Name, name) {
			matches = append(matches, p)
		}
		choices = append(choices, fmt.Sprintf("%q (%s)", p.Name, p.ID))
	}
	if len(matches) == 1 {
		return matches[0], nil
	}
	if len(matches) > 1 {
		var ids []string
		for _, p := range matches {
			ids = append(ids, p.ID)
		}
		return model.Project{}, fmt.Errorf("ambiguous project %q; ask which ID to use: %s", name, strings.Join(ids, ", "))
	}
	return model.Project{}, fmt.Errorf("project %q not found on this daemon; available projects: %s", name, strings.Join(choices, ", "))
}

func (s *Server) threadStartModel(ctx context.Context, memberID, name string) (model.ModelOption, error) {
	var matches []model.ModelOption
	var ids []string
	for _, opt := range s.buildAvailableModels(ctx, memberID) {
		if strings.EqualFold(opt.ID, name) {
			matches = []model.ModelOption{opt}
			break
		}
		if strings.EqualFold(opt.Name, name) {
			matches = append(matches, opt)
		}
		if opt.Available {
			ids = append(ids, opt.ID)
		}
	}
	if len(matches) != 1 {
		return model.ModelOption{}, fmt.Errorf("unknown or ambiguous model %q; available IDs: %s", name, strings.Join(ids, ", "))
	}
	if !matches[0].Available {
		return model.ModelOption{}, fmt.Errorf("%s unavailable: %s", matches[0].ID, matches[0].UnavailableReason)
	}
	return matches[0], nil
}

func (s *Server) launchThread(ctx context.Context, proj model.Project, th model.Thread, prompt string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	th, err := s.createThread(ctx, proj, th, "")
	if err != nil {
		return "", err
	}
	if th.WorktreePath != "" {
		s.runWorktreeCreateHooks(proj, th)
	}
	link := model.ThreadLink(th.ID)
	lt, ok := s.reserveTurnForMember(th.ID, th.MemberID)
	if !ok {
		return "", fmt.Errorf("created %s but could not start: %w", link, errThreadBusy)
	}
	started, err := s.startTurn(lt, th, th.MemberID, model.PromptInput{Prompt: prompt})
	if err != nil {
		return "", fmt.Errorf("created %s but could not start: %w", link, err)
	}
	if started.approval == nil {
		go started.run()
	}
	result, err := json.Marshal(map[string]any{
		"thread_id": th.ID, "link": link, "status": started.thread.Status,
		"project": proj.Name, "project_id": proj.ID,
		"model": th.Model, "effort": th.ReasoningEffort,
	})
	return string(result), err
}
