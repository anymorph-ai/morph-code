package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func mcpConfigFingerprint(path string) string {
	if strings.TrimSpace(path) == "" {
		return ""
	}
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) == 0 {
		return ""
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:8])
}

// pluginApprovalMaxWait caps how long one approval wait lasts.
const pluginApprovalMaxWait = 45 * time.Second

// attachPlugins records the local mcp.json fingerprint on the turn request so warm sessions reload on changes.
func (s *Server) attachPlugins(req *harness.TurnRequest) {
	if mcpHash := mcpConfigFingerprint(req.MCPConfigPath); mcpHash != "" {
		req.PluginsRevision = "mcp:" + mcpHash
	}
}

func (s *Server) titleService(_, _ string) (string, string, error) {
	return "", "", nil
}

func (s *Server) handleListPlugins(w http.ResponseWriter, r *http.Request) {
	plugins := s.store.ListPlugins(memberFromReq(r))
	if plugins == nil {
		plugins = []model.PluginConnection{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"plugins": plugins})
}

func (s *Server) handleUpsertPlugin(w http.ResponseWriter, r *http.Request) {
	var body model.PluginConnection
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Provider) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_plugin"})
		return
	}
	saved := s.store.UpsertPlugin(memberFromReq(r), body)
	writeJSON(w, http.StatusOK, map[string]any{"plugin": saved})
}

func (s *Server) handleSyncHarness(w http.ResponseWriter, r *http.Request) {
	var body struct {
		AgentsMDSource string                  `json:"agentsMdSource"`
		SkillsSource   string                  `json:"skillsSource"`
		MCPServers     []harness.MCPServerSpec `json:"mcpServers"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	res, err := harness.SyncCommonHarness(harness.HarnessSyncInput{
		MemberID:       memberFromReq(r),
		DataRoot:       s.opts.DataRoot,
		AgentsMDSource: body.AgentsMDSource,
		SkillsSource:   body.SkillsSource,
		MCPServers:     body.MCPServers,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"synced": res})
}

func (s *Server) handleCreatePluginApproval(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	th, err := s.store.GetThread(r.PathValue("id"))
	if err != nil || (th.MemberID != "" && th.MemberID != memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		ActionKind  string `json:"actionKind"`
		Title       string `json:"title"`
		Summary     string `json:"summary"`
		Payload     string `json:"payload"`
		WaitSeconds int    `json:"waitSeconds"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.ActionKind) == "" || strings.TrimSpace(body.Title) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_plugin_approval"})
		return
	}
	// Only an earlier plugin approval of the same kind covers the whole thread. Allowing every tool in the thread
	// does not let an agent move the member's mail or chat into shared tools.
	if allowed, ok := s.store.ThreadWideApprovalFor(th.ID, body.ActionKind); ok {
		writeJSON(w, http.StatusOK, map[string]any{"approval": allowed, "decision": model.ApprovalAllowThread})
		return
	}
	// Full access runs everything a member could allow for the whole thread without a card. Kinds that must be
	// confirmed every time, such as payments and messages to other people, still ask. The decided record keeps the
	// action in the thread's approval history.
	if th.AccessMode == model.AccessFullAccess && model.AllowsThreadWideApproval(body.ActionKind) {
		allowed, err := s.store.CreateApproval(model.Approval{
			ThreadID:       th.ID,
			ProjectID:      th.ProjectID,
			MemberID:       memberID,
			Target:         model.TargetCloud,
			ActionKind:     body.ActionKind,
			Title:          body.Title,
			Summary:        body.Summary,
			Payload:        body.Payload,
			Status:         model.ApprovalAllowOnce,
			DecisionReason: "full_access",
			DecidedBy:      memberID,
			DecidedAt:      time.Now().UTC().Format(time.RFC3339),
		})
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"approval": allowed, "decision": model.ApprovalAllowOnce})
		return
	}
	apr, err := s.store.CreateApproval(model.Approval{
		ThreadID:   th.ID,
		ProjectID:  th.ProjectID,
		MemberID:   memberID,
		Target:     model.TargetCloud,
		ActionKind: body.ActionKind,
		Title:      body.Title,
		Summary:    body.Summary,
		Payload:    body.Payload,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	decisions := s.watchApproval(apr.ID)
	defer s.unwatchApproval(apr.ID, decisions)
	s.publish(model.StreamEvent{
		Type:     "approval_required",
		ThreadID: th.ID,
		Block: &model.TurnBlock{
			ID:                 "blk-apr-" + apr.ID,
			Kind:               model.BlockLocalApproval,
			Title:              apr.Title,
			Content:            apr.Summary,
			Status:             string(apr.Status),
			ApprovalID:         apr.ID,
			ActionKind:         apr.ActionKind,
			AllowThreadAllowed: apr.AllowThreadAllowed,
		},
		Approval:  &apr,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
	decision := awaitApproval(r.Context(), decisions, body.WaitSeconds)
	writeJSON(w, http.StatusOK, map[string]any{"approval": apr, "decision": decision})
}

// handleWaitApproval waits up to waitSeconds for the member to decide an approval and returns the decision, which is
// "pending" while they have not answered.
func (s *Server) handleWaitApproval(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var body struct {
		WaitSeconds int `json:"waitSeconds"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	// Watch before reading the stored decision, so a decision that lands in between still wakes this request.
	decisions := s.watchApproval(id)
	defer s.unwatchApproval(id, decisions)
	apr, err := s.store.GetApproval(id)
	if err != nil || (apr.MemberID != "" && apr.MemberID != memberFromReq(r)) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "approval_not_found"})
		return
	}
	decision := apr.Status
	if decision == model.ApprovalPending {
		decision = awaitApproval(r.Context(), decisions, body.WaitSeconds)
	}
	writeJSON(w, http.StatusOK, map[string]any{"decision": decision})
}

// watchApproval registers the channel handleDecideApproval wakes when the member decides approval id.
func (s *Server) watchApproval(id string) chan model.ApprovalDecision {
	decisions := make(chan model.ApprovalDecision, 1)
	s.aprMu.Lock()
	s.pendingApr[id] = decisions
	s.aprMu.Unlock()
	return decisions
}

func (s *Server) unwatchApproval(id string, decisions chan model.ApprovalDecision) {
	s.aprMu.Lock()
	if s.pendingApr[id] == decisions {
		delete(s.pendingApr, id)
	}
	s.aprMu.Unlock()
}

func awaitApproval(ctx context.Context, decisions <-chan model.ApprovalDecision, waitSeconds int) model.ApprovalDecision {
	wait := min(time.Duration(max(waitSeconds, 0))*time.Second, pluginApprovalMaxWait)
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case decision := <-decisions:
		return decision
	case <-timer.C:
	case <-ctx.Done():
	}
	return model.ApprovalPending
}
