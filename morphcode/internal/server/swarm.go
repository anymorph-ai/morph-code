package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	swarmStatusWorking = "working"
	swarmStatusWaiting = "waiting"
	swarmStatusFailed  = "failed"
	swarmStatusKilled  = "killed"

	maxSwarmBoardMessages = 200
)

var (
	swarmNameRe    = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,23}$`)
	swarmMentionRe = regexp.MustCompile(`@([a-z0-9][a-z0-9_-]{0,23})`)
)

// SwarmState holds the coordinator thread's native Morph Swarm roster and shared message board.
type SwarmState struct {
	ThreadID  string         `json:"threadId"`
	MemberID  string         `json:"memberId"`
	Title     string         `json:"title,omitempty"`
	Goal      string         `json:"goal,omitempty"`
	Workers   []*SwarmWorker `json:"workers"`
	Board     []SwarmMessage `json:"board"`
	CreatedAt string         `json:"createdAt"`
	UpdatedAt string         `json:"updatedAt"`
}

// SwarmWorker represents one spawned worker thread in a Swarm.
type SwarmWorker struct {
	Name          string                `json:"name"`
	ThreadID      string                `json:"threadId"`
	Model         string                `json:"model,omitempty"`
	Effort        model.ReasoningEffort `json:"effort,omitempty"`
	Workspace     string                `json:"workspace"` // "inherit" or "worktree"
	WorktreePath  string                `json:"worktreePath,omitempty"`
	Branch        string                `json:"branch,omitempty"`
	Status        string                `json:"status"` // working, waiting, failed, killed
	Brief         string                `json:"brief,omitempty"`
	LatestSummary string                `json:"latestSummary,omitempty"`
	CreatedAt     string                `json:"createdAt"`
	UpdatedAt     string                `json:"updatedAt"`
}

// SwarmMessage is a single post on the Swarm's shared message board.
type SwarmMessage struct {
	ID        string   `json:"id"`
	From      string   `json:"from"`
	Mentions  []string `json:"mentions,omitempty"`
	Body      string   `json:"body"`
	Timestamp string   `json:"timestamp"`
}

type swarmWorkerSpec struct {
	Name       string
	Brief      string
	Tasks      []string
	Workspace  string // "inherit", "worktree", "share", "branch"
	Model      string
	Effort     model.ReasoningEffort
	AccessMode model.AccessMode
	BaseBranch string
}

type swarmManager struct {
	mu                  sync.RWMutex
	swarms              map[string]*SwarmState
	workerToCoordinator map[string]string
	workerNames         map[string]string
	waiters             map[string]chan struct{}
	seq                 int64
}

func newSwarmManager() *swarmManager {
	return &swarmManager{
		swarms:              make(map[string]*SwarmState),
		workerToCoordinator: make(map[string]string),
		workerNames:         make(map[string]string),
		waiters:             make(map[string]chan struct{}),
	}
}

func (s *Server) swarmStore() *swarmManager {
	if s.swarms == nil {
		s.swarms = newSwarmManager()
	}
	return s.swarms
}

func (s *Server) swarmDiskPath(coordinatorThreadID string) string {
	dataDir := strings.TrimSpace(s.opts.DataRoot)
	if dataDir == "" {
		return ""
	}
	safe := strings.ReplaceAll(strings.TrimSpace(coordinatorThreadID), "/", "_")
	if safe == "" {
		return ""
	}
	return filepath.Join(dataDir, "swarms", safe+".json")
}

func (s *Server) saveSwarmLocked(st *SwarmState) {
	path := s.swarmDiskPath(st.ThreadID)
	if path == "" {
		return
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return
	}
	raw, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return
	}
	_ = os.Rename(tmp, path)
}

func (s *Server) loadSwarmFromDiskLocked(coordinatorThreadID string) *SwarmState {
	path := s.swarmDiskPath(coordinatorThreadID)
	if path == "" {
		return nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var st SwarmState
	if err := json.Unmarshal(raw, &st); err != nil || st.ThreadID == "" {
		return nil
	}
	if st.Workers == nil {
		st.Workers = []*SwarmWorker{}
	}
	if st.Board == nil {
		st.Board = []SwarmMessage{}
	}
	mgr := s.swarmStore()
	mgr.swarms[st.ThreadID] = &st
	for _, w := range st.Workers {
		if w != nil && w.ThreadID != "" {
			mgr.workerToCoordinator[w.ThreadID] = st.ThreadID
			mgr.workerNames[w.ThreadID] = w.Name
		}
	}
	return &st
}

func cloneSwarmState(st *SwarmState) *SwarmState {
	if st == nil {
		return nil
	}
	cp := *st
	cp.Workers = make([]*SwarmWorker, len(st.Workers))
	for i, w := range st.Workers {
		if w != nil {
			wc := *w
			cp.Workers[i] = &wc
		}
	}
	cp.Board = make([]SwarmMessage, len(st.Board))
	for i, m := range st.Board {
		mc := m
		if len(m.Mentions) > 0 {
			mc.Mentions = append([]string(nil), m.Mentions...)
		}
		cp.Board[i] = mc
	}
	return &cp
}

func (s *Server) getSwarmSnapshot(threadID string) *SwarmState {
	mgr := s.swarmStore()
	mgr.mu.Lock()
	defer mgr.mu.Unlock()
	coordID := threadID
	if parent, ok := mgr.workerToCoordinator[threadID]; ok {
		coordID = parent
	}
	st, ok := mgr.swarms[coordID]
	if !ok {
		st = s.loadSwarmFromDiskLocked(coordID)
	}
	return cloneSwarmState(st)
}

func (s *Server) hasActiveSwarm(threadID string) bool {
	mgr := s.swarmStore()
	mgr.mu.Lock()
	defer mgr.mu.Unlock()
	if _, isWorker := mgr.workerToCoordinator[threadID]; isWorker {
		return true
	}
	if _, ok := mgr.swarms[threadID]; ok {
		return true
	}
	return s.loadSwarmFromDiskLocked(threadID) != nil
}

func (s *Server) swarmIdentityForThread(threadID string) (coordinatorThreadID, actorName string, isWorker bool) {
	mgr := s.swarmStore()
	mgr.mu.RLock()
	defer mgr.mu.RUnlock()
	if parent, ok := mgr.workerToCoordinator[threadID]; ok {
		return parent, mgr.workerNames[threadID], true
	}
	return threadID, "coordinator", false
}

func (s *Server) ensureSwarmLocked(coordinatorThreadID, memberID string) *SwarmState {
	mgr := s.swarmStore()
	if st, ok := mgr.swarms[coordinatorThreadID]; ok {
		return st
	}
	if st := s.loadSwarmFromDiskLocked(coordinatorThreadID); st != nil {
		return st
	}
	now := time.Now().UTC().Format(time.RFC3339)
	st := &SwarmState{
		ThreadID:  coordinatorThreadID,
		MemberID:  memberID,
		Workers:   []*SwarmWorker{},
		Board:     []SwarmMessage{},
		CreatedAt: now,
		UpdatedAt: now,
	}
	mgr.swarms[coordinatorThreadID] = st
	s.saveSwarmLocked(st)
	return st
}

func (s *Server) notifySwarmWaitersLocked(coordinatorThreadID string) {
	mgr := s.swarmStore()
	if ch, ok := mgr.waiters[coordinatorThreadID]; ok {
		close(ch)
		delete(mgr.waiters, coordinatorThreadID)
	}
}

func (s *Server) broadcastSwarmUpdated(coordinatorThreadID string) {
	s.broadcast(model.StreamEvent{
		Type:      "swarm_updated",
		ThreadID:  coordinatorThreadID,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
}

func validateSwarmWorkerName(name string) (string, error) {
	n := strings.ToLower(strings.TrimSpace(name))
	if !swarmNameRe.MatchString(n) {
		return "", fmt.Errorf("invalid worker name %q: use lowercase a-z, 0-9, -, _ (max 24 chars)", name)
	}
	if n == "all" || n == "coordinator" || strings.HasPrefix(n, "coordinator-") || n == "system" {
		return "", fmt.Errorf("reserved worker name %q", n)
	}
	return n, nil
}

func parseSwarmMentions(body string) []string {
	matches := swarmMentionRe.FindAllStringSubmatch(body, -1)
	if len(matches) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(matches))
	out := make([]string, 0, len(matches))
	for _, m := range matches {
		if len(m) < 2 {
			continue
		}
		name := strings.ToLower(m[1])
		if !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	return out
}

func normalizeSwarmWorkspace(ws string) string {
	switch strings.ToLower(strings.TrimSpace(ws)) {
	case "worktree", "share", "branch", "isolated":
		return "worktree"
	default:
		return "inherit"
	}
}

func (s *Server) setSwarmTitle(coordinatorThreadID, memberID, title, goal string) *SwarmState {
	mgr := s.swarmStore()
	mgr.mu.Lock()
	st := s.ensureSwarmLocked(coordinatorThreadID, memberID)
	if t := strings.TrimSpace(title); t != "" {
		st.Title = t
	}
	if g := strings.TrimSpace(goal); g != "" {
		st.Goal = g
	}
	st.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	s.saveSwarmLocked(st)
	snap := cloneSwarmState(st)
	mgr.mu.Unlock()
	s.broadcastSwarmUpdated(coordinatorThreadID)
	return snap
}

func (s *Server) appendSwarmMessageLocked(st *SwarmState, from, body string) SwarmMessage {
	mgr := s.swarmStore()
	mgr.seq++
	now := time.Now().UTC().Format(time.RFC3339)
	msg := SwarmMessage{
		ID:        fmt.Sprintf("swm-%d-%d", time.Now().UnixNano(), mgr.seq),
		From:      from,
		Mentions:  parseSwarmMentions(body),
		Body:      strings.TrimSpace(body),
		Timestamp: now,
	}
	st.Board = append(st.Board, msg)
	if len(st.Board) > maxSwarmBoardMessages {
		st.Board = st.Board[len(st.Board)-maxSwarmBoardMessages:]
	}
	st.UpdatedAt = now
	s.saveSwarmLocked(st)
	return msg
}

func (s *Server) addSwarmWorkers(ctx context.Context, coordinatorThreadID, memberID string, spec swarmWorkerSpec) ([]*SwarmWorker, error) {
	parent, err := s.store.GetThread(coordinatorThreadID)
	if err != nil {
		return nil, fmt.Errorf("coordinator thread not found")
	}
	proj, err := s.store.GetProject(parent.ProjectID)
	if err != nil {
		return nil, fmt.Errorf("project not found")
	}
	baseName, err := validateSwarmWorkerName(spec.Name)
	if err != nil {
		return nil, err
	}
	brief := strings.TrimSpace(spec.Brief)
	if brief == "" {
		return nil, fmt.Errorf("brief is required")
	}

	type spawnItem struct {
		name  string
		brief string
	}
	var items []spawnItem
	if len(spec.Tasks) > 0 {
		for i, task := range spec.Tasks {
			shardedName := fmt.Sprintf("%s-%d", baseName, i+1)
			validName, err := validateSwarmWorkerName(shardedName)
			if err != nil {
				return nil, err
			}
			taskBrief := brief
			if t := strings.TrimSpace(task); t != "" {
				taskBrief = fmt.Sprintf("%s\n\nAssigned slice:\n%s", brief, t)
			}
			items = append(items, spawnItem{name: validName, brief: taskBrief})
		}
	} else {
		items = append(items, spawnItem{name: baseName, brief: brief})
	}

	wsMode := normalizeSwarmWorkspace(spec.Workspace)
	modelID := strings.TrimSpace(spec.Model)
	if modelID == "" {
		modelID = parent.Model
	}
	effort := spec.Effort
	if effort == "" {
		effort = parent.ReasoningEffort
	}
	accessMode := spec.AccessMode
	if accessMode == "" {
		accessMode = parent.AccessMode
	}

	mgr := s.swarmStore()
	mgr.mu.Lock()
	st := s.ensureSwarmLocked(coordinatorThreadID, memberID)
	for _, it := range items {
		for _, existing := range st.Workers {
			if existing.Name == it.name && existing.Status != swarmStatusKilled {
				mgr.mu.Unlock()
				return nil, fmt.Errorf("worker %q already exists in this swarm", it.name)
			}
		}
	}
	mgr.mu.Unlock()

	created := make([]*SwarmWorker, 0, len(items))
	for _, it := range items {
		childID := store.NewThreadID()
		provider, _ := s.resolveModelProvider(modelID, it.brief)
		childSpec := model.Thread{
			ID:              childID,
			ProjectID:       proj.ID,
			MemberID:        memberID,
			ParentThreadID:  parent.ID,
			Title:           fmt.Sprintf("swarm: %s", it.name),
			Model:           modelID,
			Provider:        provider,
			ExecutionTarget: parent.ExecutionTarget,
			AccessMode:      accessMode,
			ReasoningEffort: effort,
			TitleStyle:      parent.TitleStyle,
			TitleFormat:     parent.TitleFormat,
		}
		if wsMode == "worktree" && proj.WorkspacePath != "" {
			short := childID
			if len(short) > 6 {
				short = short[len(short)-6:]
			}
			branch := fmt.Sprintf("morph/swarm-%s-%s", it.name, short)
			wtPath, wtErr := gitops.CreateWorktree(ctx, proj.WorkspacePath, branch, strings.TrimSpace(spec.BaseBranch))
			if wtErr != nil {
				return created, fmt.Errorf("create worktree for %s: %w", it.name, wtErr)
			}
			childSpec.WorktreePath = wtPath
			childSpec.Branch = branch
			childSpec.BaseBranch = strings.TrimSpace(spec.BaseBranch)
		}

		child, err := s.createThread(ctx, proj, childSpec, strings.TrimSpace(spec.BaseBranch))
		if err != nil {
			return created, fmt.Errorf("create worker thread %s: %w", it.name, err)
		}

		now := time.Now().UTC().Format(time.RFC3339)
		worker := &SwarmWorker{
			Name:         it.name,
			ThreadID:     child.ID,
			Model:        modelID,
			Effort:       effort,
			Workspace:    wsMode,
			WorktreePath: child.WorktreePath,
			Branch:       child.Branch,
			Status:       swarmStatusWorking,
			Brief:        it.brief,
			CreatedAt:    now,
			UpdatedAt:    now,
		}

		mgr.mu.Lock()
		st := s.ensureSwarmLocked(coordinatorThreadID, memberID)
		st.Workers = append(st.Workers, worker)
		mgr.workerToCoordinator[child.ID] = coordinatorThreadID
		mgr.workerNames[child.ID] = it.name
		s.appendSwarmMessageLocked(st, "coordinator", fmt.Sprintf("@%s %s", it.name, it.brief))
		s.notifySwarmWaitersLocked(coordinatorThreadID)
		mgr.mu.Unlock()

		workerPrompt := fmt.Sprintf(
			"<morph_swarm_worker name=%q coordinator_thread=%q workspace=%q branch=%q>\n"+
				"You are worker '%s' in a Morph Swarm. Focus strictly on your assigned scope.\n"+
				"You can call swarm_board_read / swarm_board_post / swarm_status to coordinate with teammates if needed.\n"+
				"When finished, return a clear, concise summary of findings, changes, files touched, and verification results.\n"+
				"</morph_swarm_worker>\n\n%s",
			it.name, coordinatorThreadID, wsMode, child.Branch, it.name, it.brief,
		)

		lt, reserved := s.reserveTurnForMember(child.ID, memberID)
		if !reserved {
			s.markSwarmWorkerDone(coordinatorThreadID, it.name, swarmStatusFailed, "worker thread busy")
			return created, fmt.Errorf("worker thread %s busy", it.name)
		}
		started, err := s.startTurn(lt, child, memberID, model.PromptInput{
			Prompt:          workerPrompt,
			Model:           modelID,
			ExecutionTarget: child.ExecutionTarget,
			AccessMode:      accessMode,
			ReasoningEffort: effort,
		})
		if err != nil {
			s.markSwarmWorkerDone(coordinatorThreadID, it.name, swarmStatusFailed, err.Error())
			return created, fmt.Errorf("start worker %s: %w", it.name, err)
		}

		wc := *worker
		created = append(created, &wc)
		s.broadcastSwarmUpdated(coordinatorThreadID)

		if started.run != nil {
			wName := it.name
			wThreadID := child.ID
			go func() {
				started.run()
				s.finishSwarmWorkerTurn(coordinatorThreadID, wName, wThreadID)
			}()
		} else {
			s.finishSwarmWorkerTurn(coordinatorThreadID, it.name, child.ID)
		}
	}
	return created, nil
}

func (s *Server) finishSwarmWorkerTurn(coordinatorThreadID, workerName, workerThreadID string) {
	th, err := s.store.GetThread(workerThreadID)
	status := swarmStatusWaiting
	if err != nil || th.Status == model.ThreadError {
		status = swarmStatusFailed
	}
	memberID := th.MemberID
	if memberID == "" {
		if coord, cErr := s.store.GetThread(coordinatorThreadID); cErr == nil {
			memberID = coord.MemberID
		}
	}
	ctx := s.langContext(memberID)
	summary := latestThreadSummary(s.store.ListMessages(workerThreadID))
	if summary == "" {
		if status == swarmStatusFailed {
			summary = i18n.T(ctx, "작업 실행 중 오류가 발생했습니다.", "An error occurred while running the task.")
		} else {
			summary = i18n.T(ctx, "(완료)", "(Completed)")
		}
	}
	s.markSwarmWorkerDone(coordinatorThreadID, workerName, status, summary)
}

func (s *Server) markSwarmWorkerDone(coordinatorThreadID, workerName, status, summary string) {
	mgr := s.swarmStore()
	mgr.mu.Lock()
	st, ok := mgr.swarms[coordinatorThreadID]
	if !ok {
		mgr.mu.Unlock()
		return
	}
	var target *SwarmWorker
	for _, w := range st.Workers {
		if w.Name == workerName {
			target = w
			break
		}
	}
	if target == nil || target.Status == swarmStatusKilled {
		mgr.mu.Unlock()
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	target.Status = status
	target.LatestSummary = summary
	target.UpdatedAt = now
	s.appendSwarmMessageLocked(st, workerName, fmt.Sprintf("@coordinator [%s] %s", status, summary))
	s.notifySwarmWaitersLocked(coordinatorThreadID)
	mgr.mu.Unlock()
	s.broadcastSwarmUpdated(coordinatorThreadID)
}

func (s *Server) postSwarmBoard(coordinatorThreadID, memberID, from, body string) (SwarmMessage, []string, error) {
	trimmed := strings.TrimSpace(body)
	if trimmed == "" {
		return SwarmMessage{}, nil, fmt.Errorf("message body is required")
	}
	mgr := s.swarmStore()
	mgr.mu.Lock()
	st := s.ensureSwarmLocked(coordinatorThreadID, memberID)
	msg := s.appendSwarmMessageLocked(st, from, trimmed)

	var wakeTargets []*SwarmWorker
	mentionAll := false
	for _, m := range msg.Mentions {
		if m == "all" {
			mentionAll = true
			break
		}
	}
	for _, w := range st.Workers {
		if w.Status != swarmStatusWaiting || w.Name == from {
			continue
		}
		matched := mentionAll
		if !matched {
			for _, m := range msg.Mentions {
				if m == w.Name {
					matched = true
					break
				}
			}
		}
		if matched {
			w.Status = swarmStatusWorking
			w.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
			wc := *w
			wakeTargets = append(wakeTargets, &wc)
		}
	}
	if len(wakeTargets) > 0 {
		s.saveSwarmLocked(st)
		s.notifySwarmWaitersLocked(coordinatorThreadID)
	}
	mgr.mu.Unlock()
	s.broadcastSwarmUpdated(coordinatorThreadID)

	woken := make([]string, 0, len(wakeTargets))
	for _, wt := range wakeTargets {
		th, err := s.store.GetThread(wt.ThreadID)
		if err != nil {
			s.markSwarmWorkerDone(coordinatorThreadID, wt.Name, swarmStatusFailed, err.Error())
			continue
		}
		lt, reserved := s.reserveTurnForMember(th.ID, memberID)
		if !reserved {
			s.markSwarmWorkerDone(coordinatorThreadID, wt.Name, swarmStatusWaiting, wt.LatestSummary)
			continue
		}
		followUp := fmt.Sprintf("[Swarm Board from %s]\n%s", from, trimmed)
		started, err := s.startTurn(lt, th, memberID, model.PromptInput{
			Prompt:          followUp,
			Model:           th.Model,
			ExecutionTarget: th.ExecutionTarget,
			AccessMode:      th.AccessMode,
			ReasoningEffort: th.ReasoningEffort,
		})
		if err != nil {
			s.markSwarmWorkerDone(coordinatorThreadID, wt.Name, swarmStatusFailed, err.Error())
			continue
		}
		woken = append(woken, wt.Name)
		if started.run != nil {
			wName := wt.Name
			wThreadID := th.ID
			go func() {
				started.run()
				s.finishSwarmWorkerTurn(coordinatorThreadID, wName, wThreadID)
			}()
		} else {
			s.finishSwarmWorkerTurn(coordinatorThreadID, wt.Name, th.ID)
		}
	}
	return msg, woken, nil
}

func (s *Server) waitSwarmWorkers(ctx context.Context, coordinatorThreadID string, names []string, timeout time.Duration) (*SwarmState, bool) {
	if timeout <= 0 {
		timeout = 90 * time.Second
	}
	if timeout > 180*time.Second {
		timeout = 180 * time.Second
	}
	wantSet := make(map[string]bool, len(names))
	for _, n := range names {
		if low := strings.ToLower(strings.TrimSpace(n)); low != "" {
			wantSet[low] = true
		}
	}

	deadline := time.NewTimer(timeout)
	defer deadline.Stop()

	mgr := s.swarmStore()
	for {
		mgr.mu.Lock()
		st, ok := mgr.swarms[coordinatorThreadID]
		if !ok {
			st = s.loadSwarmFromDiskLocked(coordinatorThreadID)
		}
		if st == nil {
			mgr.mu.Unlock()
			return nil, false
		}
		anyWorking := false
		for _, w := range st.Workers {
			if len(wantSet) > 0 && !wantSet[w.Name] {
				continue
			}
			if w.Status == swarmStatusWorking {
				anyWorking = true
				break
			}
		}
		if !anyWorking {
			snap := cloneSwarmState(st)
			mgr.mu.Unlock()
			return snap, false
		}
		ch, ok := mgr.waiters[coordinatorThreadID]
		if !ok {
			ch = make(chan struct{})
			mgr.waiters[coordinatorThreadID] = ch
		}
		mgr.mu.Unlock()

		select {
		case <-ch:
		case <-deadline.C:
			return s.getSwarmSnapshot(coordinatorThreadID), true
		case <-ctx.Done():
			return s.getSwarmSnapshot(coordinatorThreadID), true
		}
	}
}

func (s *Server) killSwarmWorker(ctx context.Context, coordinatorThreadID, name string, removeWorktree bool) (*SwarmWorker, error) {
	low := strings.ToLower(strings.TrimSpace(name))
	mgr := s.swarmStore()
	mgr.mu.Lock()
	st, ok := mgr.swarms[coordinatorThreadID]
	if !ok {
		st = s.loadSwarmFromDiskLocked(coordinatorThreadID)
	}
	if st == nil {
		mgr.mu.Unlock()
		return nil, fmt.Errorf("no active swarm for thread")
	}
	var target *SwarmWorker
	for _, w := range st.Workers {
		if w.Name == low {
			target = w
			break
		}
	}
	if target == nil {
		mgr.mu.Unlock()
		return nil, fmt.Errorf("worker %q not found", name)
	}
	threadID := target.ThreadID
	wtPath := target.WorktreePath
	branch := target.Branch
	target.Status = swarmStatusKilled
	target.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	s.appendSwarmMessageLocked(st, "system", fmt.Sprintf("worker %s killed", target.Name))
	s.notifySwarmWaitersLocked(coordinatorThreadID)
	snap := *target
	mgr.mu.Unlock()

	if lt := s.turnFor(threadID); lt != nil {
		lt.cancel()
	}
	if removeWorktree && wtPath != "" {
		if parent, err := s.store.GetThread(coordinatorThreadID); err == nil {
			if proj, err := s.store.GetProject(parent.ProjectID); err == nil && proj.WorkspacePath != "" {
				_ = gitops.RemoveWorktree(ctx, proj.WorkspacePath, wtPath, branch, false, true)
			}
		}
	}
	s.broadcastSwarmUpdated(coordinatorThreadID)
	return &snap, nil
}

// REST API handlers for Morph Mac & iOS UI

func (s *Server) handleGetThreadSwarm(w http.ResponseWriter, r *http.Request) {
	threadID := r.PathValue("id")
	if _, ok := s.memberThread(r, threadID); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	snap := s.getSwarmSnapshot(threadID)
	writeJSON(w, http.StatusOK, map[string]any{"swarm": snap})
}

func (s *Server) handleKillSwarmWorker(w http.ResponseWriter, r *http.Request) {
	threadID := r.PathValue("id")
	if _, ok := s.memberThread(r, threadID); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	name := r.PathValue("name")
	var body struct {
		RemoveWorktree bool `json:"removeWorktree"`
	}
	_ = decodeOptionalJSON(w, r, &body)
	worker, err := s.killSwarmWorker(r.Context(), threadID, name, body.RemoveWorktree)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"worker": worker})
}
