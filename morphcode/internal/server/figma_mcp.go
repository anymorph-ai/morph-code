package server

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/figmabridge"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type activeFigmaTurn struct {
	threadID      string
	memberID      string
	workspacePath string
	readOnly      bool
}

func (s *Server) initFigmaBridge() {
	s.figmaHub = figmabridge.NewHub(Version, s.authenticateFigmaBridge)
	if strings.TrimSpace(s.opts.DataRoot) != "" {
		if tok, err := figmabridge.LoadOrCreateToken(s.opts.DataRoot); err != nil {
			log.Printf("figma-bridge: load/create local token: %v", err)
		} else {
			s.figmaTokenMu.Lock()
			s.figmaLocalToken = tok
			s.figmaTokenMu.Unlock()
		}
	}
}

func (s *Server) figmaMCPURL() string {
	base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/")
	if base == "" {
		return ""
	}
	return base + harness.FigmaMCPPath
}

func (s *Server) figmaBridgeWSURL(r *http.Request) string {
	if s.opts.LocalOnly {
		base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/")
		if base == "" {
			base = "http://localhost:4411"
		}
		// Figma Desktop devAllowedDomains accepts localhost, not literal 127.0.0.1.
		base = strings.Replace(base, "://127.0.0.1", "://localhost", 1)
		if strings.HasPrefix(base, "https://") {
			return "wss://" + strings.TrimPrefix(base, "https://") + figmabridge.BridgeWSPath
		}
		return "ws://" + strings.TrimPrefix(base, "http://") + figmabridge.BridgeWSPath
	}
	if r != nil && strings.TrimSpace(r.Host) != "" {
		scheme := "wss"
		if r.TLS == nil && !strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") && isLoopbackHost(r.Host) {
			scheme = "ws"
		}
		return scheme + "://" + strings.TrimSpace(r.Host) + figmabridge.BridgeWSPath
	}
	return "ws://localhost:4411" + figmabridge.BridgeWSPath
}

func (s *Server) loadOrCreateMemberFigmaToken(memberID string, rotate bool) (string, error) {
	if s.opts.LocalOnly {
		if !rotate {
			s.figmaTokenMu.RLock()
			existing := s.figmaLocalToken
			s.figmaTokenMu.RUnlock()
			if existing != "" {
				return existing, nil
			}
		}
		if rotate && strings.TrimSpace(s.opts.DataRoot) != "" {
			_ = os.Remove(filepath.Join(s.opts.DataRoot, "figma-bridge-token"))
		}
		tok, err := figmabridge.LoadOrCreateToken(s.opts.DataRoot)
		if err != nil {
			return "", err
		}
		s.figmaTokenMu.Lock()
		s.figmaLocalToken = tok
		s.figmaTokenMu.Unlock()
		return tok, nil
	}

	root := s.memberRoot(memberID)
	if rotate {
		_ = os.Remove(filepath.Join(root, "figma-bridge-token"))
	}
	tok, err := figmabridge.LoadOrCreateToken(root)
	if err != nil {
		return "", err
	}
	normMember := strings.ToLower(strings.TrimSpace(memberID))
	if normMember == "" {
		normMember = "default"
	}
	s.figmaTokenMu.Lock()
	if s.figmaMemberTokens == nil {
		s.figmaMemberTokens = make(map[string]string)
	}
	s.figmaMemberTokens[normMember] = tok
	s.figmaTokenMu.Unlock()
	return tok, nil
}

func (s *Server) authenticateFigmaBridge(token, requestedMemberID string) (string, bool) {
	tok := strings.TrimSpace(token)
	if tok == "" {
		return "", false
	}

	if s.opts.LocalOnly {
		s.figmaTokenMu.RLock()
		localTok := s.figmaLocalToken
		s.figmaTokenMu.RUnlock()
		if figmabridge.ConstantTimeTokenMatch(tok, localTok) {
			return figmabridge.AnyMemberWildcard, true
		}
		if s.opts.APIToken != "" && figmabridge.ConstantTimeTokenMatch(tok, s.opts.APIToken) {
			return figmabridge.AnyMemberWildcard, true
		}
		return "", false
	}

	// Check cached per-member persistent bridge tokens (`mfb1_...`).
	s.figmaTokenMu.RLock()
	for m, cached := range s.figmaMemberTokens {
		if figmabridge.ConstantTimeTokenMatch(tok, cached) {
			s.figmaTokenMu.RUnlock()
			return m, true
		}
	}
	s.figmaTokenMu.RUnlock()

	// Fallback: check on-disk per-member token for requestedMemberID (after daemon restart).
	if cleanMember := strings.ToLower(strings.TrimSpace(requestedMemberID)); cleanMember != "" {
		path := filepath.Join(s.memberRoot(cleanMember), "figma-bridge-token")
		if raw, err := os.ReadFile(path); err == nil {
			diskTok := strings.TrimSpace(string(raw))
			if figmabridge.ConstantTimeTokenMatch(tok, diskTok) {
				s.figmaTokenMu.Lock()
				if s.figmaMemberTokens == nil {
					s.figmaMemberTokens = make(map[string]string)
				}
				s.figmaMemberTokens[cleanMember] = diskTok
				s.figmaTokenMu.Unlock()
				return cleanMember, true
			}
		}
	}

	// Allow master APIToken on Cloud only when caller explicitly declares a non-empty memberId.
	if s.opts.APIToken != "" && figmabridge.ConstantTimeTokenMatch(tok, s.opts.APIToken) {
		if cleanMember := strings.ToLower(strings.TrimSpace(requestedMemberID)); cleanMember != "" {
			return cleanMember, true
		}
	}

	return "", false
}

// attachFigmaMCP binds a per-thread loopback bearer token so agy, claude, codex, and pi can call `morph-figma`.
func (s *Server) attachFigmaMCP(req *harness.TurnRequest) func() {
	url := s.figmaMCPURL()
	if s.figmaHub == nil || url == "" || req == nil || req.ThreadID == "" || req.IsStaff || req.IsInternalMemory {
		return func() {}
	}

	s.figmaTurnMu.Lock()
	if s.figmaThreadTokens == nil {
		s.figmaThreadTokens = make(map[string]string)
	}
	if s.figmaTurns == nil {
		s.figmaTurns = make(map[string]activeFigmaTurn)
	}
	token := s.figmaThreadTokens[req.ThreadID]
	if token == "" {
		var b [24]byte
		_, _ = rand.Read(b[:])
		token = "mf1_" + hex.EncodeToString(b[:])
		s.figmaThreadTokens[req.ThreadID] = token
	}
	req.FigmaMCPURL = url
	req.FigmaMCPToken = token
	snap := activeFigmaTurn{
		threadID:      req.ThreadID,
		memberID:      req.MemberID,
		workspacePath: req.WorkspacePath,
		readOnly:      req.AccessMode == model.AccessPlan,
	}
	s.figmaTurns[token] = snap
	s.figmaTurnMu.Unlock()

	return func() {
		s.figmaTurnMu.Lock()
		if cur, ok := s.figmaTurns[token]; ok && cur.threadID == snap.threadID {
			delete(s.figmaTurns, token)
		}
		s.figmaTurnMu.Unlock()
	}
}

func (s *Server) evictFigmaThreadToken(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	s.figmaTurnMu.Lock()
	if tok, ok := s.figmaThreadTokens[threadID]; ok {
		delete(s.figmaThreadTokens, threadID)
		delete(s.figmaTurns, tok)
	}
	s.figmaTurnMu.Unlock()
}

func (s *Server) lookupFigmaTurn(r *http.Request) (activeFigmaTurn, bool) {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return activeFigmaTurn{}, false
	}
	token := strings.TrimSpace(auth[len("bearer "):])
	if token == "" {
		return activeFigmaTurn{}, false
	}
	s.figmaTurnMu.RLock()
	active, ok := s.figmaTurns[token]
	s.figmaTurnMu.RUnlock()
	if !ok {
		return activeFigmaTurn{}, false
	}
	return active, true
}

func (s *Server) handleFigmaBridgeWS(w http.ResponseWriter, r *http.Request) {
	if s.figmaHub == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "figma_bridge_unavailable"})
		return
	}
	s.figmaHub.HandleWebSocket(w, r)
}

func (s *Server) handleFigmaMCP(w http.ResponseWriter, r *http.Request) {
	if !isDirectLocalCall(r) {
		http.Error(w, `{"error":"figma_mcp_local_only"}`, http.StatusForbidden)
		return
	}
	active, ok := s.lookupFigmaTurn(r)
	if !ok {
		http.Error(w, `{"error":"invalid_figma_token"}`, http.StatusUnauthorized)
		return
	}
	ro := active.readOnly || strings.TrimSpace(r.Header.Get(harness.FigmaMCPReadOnlyHeader)) == "1"
	s.figmaHub.ServeMCP(w, r, figmabridge.TurnContext{
		MemberID:      active.memberID,
		ThreadID:      active.threadID,
		WorkspacePath: active.workspacePath,
		ReadOnly:      ro,
		BridgeWSURL:   s.figmaBridgeWSURL(nil),
	}, Version)
}

func (s *Server) handleFigmaStatus(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	sessions := []figmabridge.SessionInfo{}
	if s.figmaHub != nil {
		sessions = s.figmaHub.ListSessions(memberID)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"connected":   len(sessions) > 0,
		"sessions":    sessions,
		"bridgeWsUrl": s.figmaBridgeWSURL(r),
	})
}

func (s *Server) handleFigmaBridgeToken(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	var body struct {
		Rotate bool `json:"rotate"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body)
	tok, err := s.loadOrCreateMemberFigmaToken(memberID, body.Rotate)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "figma_token_failed", "message": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"token":       tok,
		"memberId":    memberID,
		"bridgeWsUrl": s.figmaBridgeWSURL(r),
	})
}

func (s *Server) handleFigmaCall(w http.ResponseWriter, r *http.Request) {
	if s.figmaHub == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "figma_bridge_unavailable"})
		return
	}
	var body struct {
		Tool          string          `json:"tool"`
		Arguments     json.RawMessage `json:"arguments"`
		WorkspacePath string          `json:"workspacePath"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2<<20)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json", "message": err.Error()})
		return
	}
	toolName := strings.TrimSpace(body.Tool)
	if toolName == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing_tool"})
		return
	}
	text, isErr := s.figmaHub.CallTool(r.Context(), figmabridge.TurnContext{
		MemberID:      memberFromReq(r),
		WorkspacePath: strings.TrimSpace(body.WorkspacePath),
		ReadOnly:      false,
		BridgeWSURL:   s.figmaBridgeWSURL(r),
	}, toolName, body.Arguments)
	status := http.StatusOK
	if isErr {
		status = http.StatusUnprocessableEntity
	}
	writeJSON(w, status, map[string]any{
		"ok":     !isErr,
		"result": text,
	})
}
