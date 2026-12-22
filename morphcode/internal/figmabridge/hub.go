package figmabridge

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	// BridgeWSPath is the WebSocket endpoint the Figma Desktop plugin connects to.
	BridgeWSPath = "/v1/figma/bridge/ws"
	// BridgeTokenPrefix identifies persistent per-install Figma bridge tokens.
	BridgeTokenPrefix = "mfb1_"
	// AnyMemberWildcard marks a local-daemon session usable by the local member regardless of member ID label.
	AnyMemberWildcard = "*"

	helloTimeout      = 10 * time.Second
	keepaliveInterval = 25 * time.Second
	defaultRPCTimeout = 60 * time.Second
)

// PageInfo describes one Figma page reported by the connected plugin.
type PageInfo struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// SessionInfo describes one live Figma Desktop plugin connection.
type SessionInfo struct {
	SessionID      string     `json:"sessionId"`
	MemberID       string     `json:"memberId"`
	FileKey        string     `json:"fileKey,omitempty"`
	FileName       string     `json:"fileName"`
	EditorType     string     `json:"editorType,omitempty"`
	CurrentPage    PageInfo   `json:"currentPage"`
	Pages          []PageInfo `json:"pages,omitempty"`
	SelectionCount int        `json:"selectionCount"`
	PluginVersion  string     `json:"pluginVersion,omitempty"`
	ConnectedAt    time.Time  `json:"connectedAt"`
	LastSeenAt     time.Time  `json:"lastSeenAt"`
}

// AuthFunc authenticates a Figma plugin WebSocket hello message.
// It returns the authorized member ID (or AnyMemberWildcard for local single-user mode) and ok=true.
type AuthFunc func(token string, requestedMemberID string) (memberID string, ok bool)

type rpcResult struct {
	result json.RawMessage
	err    error
}

type pluginSession struct {
	mu      sync.Mutex
	info    SessionInfo
	ws      *ServerConn
	pending map[string]chan rpcResult
	closed  bool
}

func (ps *pluginSession) snapshot() SessionInfo {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	cp := ps.info
	if len(ps.info.Pages) > 0 {
		cp.Pages = append([]PageInfo(nil), ps.info.Pages...)
	}
	return cp
}

func (ps *pluginSession) updateState(fileKey, fileName string, cur PageInfo, pages []PageInfo, selectionCount *int) {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	if strings.TrimSpace(fileKey) != "" {
		ps.info.FileKey = strings.TrimSpace(fileKey)
	}
	if strings.TrimSpace(fileName) != "" {
		ps.info.FileName = strings.TrimSpace(fileName)
	}
	if cur.ID != "" || cur.Name != "" {
		ps.info.CurrentPage = cur
	}
	if pages != nil {
		ps.info.Pages = append([]PageInfo(nil), pages...)
	}
	if selectionCount != nil {
		ps.info.SelectionCount = *selectionCount
	}
	ps.info.LastSeenAt = time.Now().UTC()
}

func (ps *pluginSession) failAllPending(err error) {
	ps.mu.Lock()
	if ps.closed {
		ps.mu.Unlock()
		return
	}
	ps.closed = true
	pending := ps.pending
	ps.pending = nil
	ps.mu.Unlock()

	for _, ch := range pending {
		select {
		case ch <- rpcResult{err: err}:
		default:
		}
	}
}

// Hub manages live Figma Desktop plugin WebSocket sessions and dispatches RPC calls from MCP tools.
type Hub struct {
	mu            sync.RWMutex
	sessions      map[string]*pluginSession
	authFn        AuthFunc
	serverVersion string
}

// NewHub constructs a Figma bridge hub using authFn to authenticate incoming plugin connections.
func NewHub(serverVersion string, authFn AuthFunc) *Hub {
	return &Hub{
		sessions:      make(map[string]*pluginSession),
		authFn:        authFn,
		serverVersion: serverVersion,
	}
}

// LoadOrCreateToken reads or creates a persistent 0600 bridge token under dataRoot.
func LoadOrCreateToken(dataRoot string) (string, error) {
	if strings.TrimSpace(dataRoot) == "" {
		return "", errors.New("dataRoot is required")
	}
	if err := os.MkdirAll(dataRoot, 0o700); err != nil {
		return "", err
	}
	path := filepath.Join(dataRoot, "figma-bridge-token")
	if raw, err := os.ReadFile(path); err == nil {
		if tok := strings.TrimSpace(string(raw)); strings.HasPrefix(tok, BridgeTokenPrefix) && len(tok) >= len(BridgeTokenPrefix)+32 {
			return tok, nil
		}
	}
	var b [24]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	tok := BridgeTokenPrefix + hex.EncodeToString(b[:])
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(tok+"\n"), 0o600); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return "", err
	}
	return tok, nil
}

// ConstantTimeTokenMatch compares two tokens safely.
func ConstantTimeTokenMatch(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}

// IsAllowedOrigin restricts WebSocket upgrades to Figma plugin sandbox iframes (Origin: null),
// figma.com, loopback dev pages, or non-browser clients with no Origin header.
func IsAllowedOrigin(origin string) bool {
	o := strings.TrimSpace(origin)
	if o == "" || o == "null" {
		return true
	}
	u, err := url.Parse(o)
	if err != nil {
		return false
	}
	host := strings.ToLower(u.Hostname())
	switch host {
	case "figma.com", "www.figma.com", "localhost", "127.0.0.1", "::1":
		return true
	}
	return strings.HasSuffix(host, ".figma.com")
}

type wsEnvelope struct {
	Type           string          `json:"type"`
	ID             string          `json:"id,omitempty"`
	Token          string          `json:"token,omitempty"`
	MemberID       string          `json:"memberId,omitempty"`
	FileKey        string          `json:"fileKey,omitempty"`
	FileName       string          `json:"fileName,omitempty"`
	EditorType     string          `json:"editorType,omitempty"`
	CurrentPage    PageInfo        `json:"currentPage,omitempty"`
	Pages          []PageInfo      `json:"pages,omitempty"`
	SelectionCount *int            `json:"selectionCount,omitempty"`
	PluginVersion  string          `json:"pluginVersion,omitempty"`
	OK             bool            `json:"ok,omitempty"`
	Result         json.RawMessage `json:"result,omitempty"`
	Error          string          `json:"error,omitempty"`
}

// HandleWebSocket upgrades and runs the lifecycle of one Figma Desktop plugin WebSocket connection.
func (h *Hub) HandleWebSocket(w http.ResponseWriter, r *http.Request) {
	if !IsAllowedOrigin(r.Header.Get("Origin")) {
		http.Error(w, `{"error":"forbidden_origin"}`, http.StatusForbidden)
		return
	}

	ws, err := AcceptWS(w, r)
	if err != nil {
		return
	}
	defer func() { _ = ws.Close(1000, "") }()

	// Wait for the initial hello frame carrying authentication and file metadata.
	ws.SetReadTimeout(helloTimeout)
	_, rawHello, err := ws.ReadMessage()
	if err != nil {
		return
	}
	var hello wsEnvelope
	if err := json.Unmarshal(rawHello, &hello); err != nil || hello.Type != "hello" {
		_ = writeWSJSON(ws, map[string]any{"type": "error", "error": "expected hello message"})
		_ = ws.Close(1008, "expected hello")
		return
	}

	memberID := ""
	ok := false
	if h.authFn != nil {
		memberID, ok = h.authFn(strings.TrimSpace(hello.Token), strings.TrimSpace(hello.MemberID))
	}
	if !ok {
		_ = writeWSJSON(ws, map[string]any{"type": "error", "error": "unauthorized"})
		_ = ws.Close(4001, "unauthorized")
		return
	}

	sessionID := randomID("fgs")
	now := time.Now().UTC()
	selCount := 0
	if hello.SelectionCount != nil {
		selCount = *hello.SelectionCount
	}
	fileName := strings.TrimSpace(hello.FileName)
	if fileName == "" {
		fileName = "Untitled"
	}

	ps := &pluginSession{
		info: SessionInfo{
			SessionID:      sessionID,
			MemberID:       memberID,
			FileKey:        strings.TrimSpace(hello.FileKey),
			FileName:       fileName,
			EditorType:     strings.TrimSpace(hello.EditorType),
			CurrentPage:    hello.CurrentPage,
			Pages:          append([]PageInfo(nil), hello.Pages...),
			SelectionCount: selCount,
			PluginVersion:  strings.TrimSpace(hello.PluginVersion),
			ConnectedAt:    now,
			LastSeenAt:     now,
		},
		ws:      ws,
		pending: make(map[string]chan rpcResult),
	}

	h.register(ps)
	defer h.unregister(ps)

	if err := writeWSJSON(ws, map[string]any{
		"type":          "welcome",
		"sessionId":     sessionID,
		"memberId":      memberID,
		"serverVersion": h.serverVersion,
	}); err != nil {
		return
	}

	ws.SetReadTimeout(defaultWSReadTimeout)
	stopPing := make(chan struct{})
	go func() {
		ticker := time.NewTicker(keepaliveInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				if err := ws.WritePing([]byte("hb")); err != nil {
					return
				}
			case <-stopPing:
				return
			}
		}
	}()
	defer close(stopPing)

	for {
		_, raw, err := ws.ReadMessage()
		if err != nil {
			return
		}
		var env wsEnvelope
		if err := json.Unmarshal(raw, &env); err != nil {
			continue
		}
		ps.mu.Lock()
		ps.info.LastSeenAt = time.Now().UTC()
		ps.mu.Unlock()

		switch env.Type {
		case "ping":
			_ = writeWSJSON(ws, map[string]any{"type": "pong", "id": env.ID})
		case "state":
			ps.updateState(env.FileKey, env.FileName, env.CurrentPage, env.Pages, env.SelectionCount)
		case "response":
			if env.ID == "" {
				continue
			}
			ps.mu.Lock()
			ch := ps.pending[env.ID]
			delete(ps.pending, env.ID)
			ps.mu.Unlock()
			if ch == nil {
				continue
			}
			if env.OK {
				res := env.Result
				if len(res) == 0 {
					res = json.RawMessage("null")
				}
				ch <- rpcResult{result: res}
			} else {
				errMsg := strings.TrimSpace(env.Error)
				if errMsg == "" {
					errMsg = "figma plugin error"
				}
				ch <- rpcResult{err: errors.New(errMsg)}
			}
		}
	}
}

func (h *Hub) register(ps *pluginSession) {
	h.mu.Lock()
	h.sessions[ps.info.SessionID] = ps
	h.mu.Unlock()
}

func (h *Hub) unregister(ps *pluginSession) {
	h.mu.Lock()
	delete(h.sessions, ps.info.SessionID)
	h.mu.Unlock()
	ps.failAllPending(errors.New("figma plugin disconnected"))
}

func sessionVisibleToMember(sessionMember, callerMember string) bool {
	if sessionMember == AnyMemberWildcard || callerMember == AnyMemberWildcard {
		return true
	}
	return strings.EqualFold(strings.TrimSpace(sessionMember), strings.TrimSpace(callerMember))
}

// ListSessions returns all connected Figma sessions visible to memberID, most recently seen first.
func (h *Hub) ListSessions(memberID string) []SessionInfo {
	h.mu.RLock()
	out := make([]SessionInfo, 0, len(h.sessions))
	for _, ps := range h.sessions {
		snap := ps.snapshot()
		if sessionVisibleToMember(snap.MemberID, memberID) {
			out = append(out, snap)
		}
	}
	h.mu.RUnlock()

	sort.Slice(out, func(i, j int) bool {
		if !out[i].LastSeenAt.Equal(out[j].LastSeenAt) {
			return out[i].LastSeenAt.After(out[j].LastSeenAt)
		}
		return out[i].SessionID < out[j].SessionID
	})
	return out
}

// Call dispatches an RPC command to a connected Figma plugin session and awaits its JSON response.
func (h *Hub) Call(ctx context.Context, memberID, sessionID, method string, params any) (json.RawMessage, error) {
	ps, err := h.resolveSession(memberID, sessionID)
	if err != nil {
		return nil, err
	}

	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, defaultRPCTimeout)
		defer cancel()
	}

	reqID := randomID("rpc")
	ch := make(chan rpcResult, 1)

	ps.mu.Lock()
	if ps.closed {
		ps.mu.Unlock()
		return nil, errors.New("figma plugin session closed")
	}
	ps.pending[reqID] = ch
	ps.mu.Unlock()

	payload := map[string]any{
		"type":   "request",
		"id":     reqID,
		"method": method,
		"params": params,
	}
	if err := writeWSJSON(ps.ws, payload); err != nil {
		ps.mu.Lock()
		delete(ps.pending, reqID)
		ps.mu.Unlock()
		return nil, fmt.Errorf("send figma rpc %s: %w", method, err)
	}

	select {
	case res := <-ch:
		return res.result, res.err
	case <-ctx.Done():
		ps.mu.Lock()
		delete(ps.pending, reqID)
		ps.mu.Unlock()
		return nil, fmt.Errorf("figma rpc %s: %w", method, ctx.Err())
	}
}

func (h *Hub) resolveSession(memberID, sessionID string) (*pluginSession, error) {
	h.mu.RLock()
	defer h.mu.RUnlock()

	if trimmed := strings.TrimSpace(sessionID); trimmed != "" {
		ps, ok := h.sessions[trimmed]
		if !ok || !sessionVisibleToMember(ps.snapshot().MemberID, memberID) {
			return nil, fmt.Errorf("figma session %q not found or not connected", trimmed)
		}
		return ps, nil
	}

	var best *pluginSession
	var bestSeen time.Time
	for _, ps := range h.sessions {
		snap := ps.snapshot()
		if !sessionVisibleToMember(snap.MemberID, memberID) {
			continue
		}
		if best == nil || snap.LastSeenAt.After(bestSeen) {
			best = ps
			bestSeen = snap.LastSeenAt
		}
	}
	if best == nil {
		return nil, errors.New("no Figma Desktop plugin is connected. Open the target file in Figma Desktop and run Plugins -> Development -> Morph Figma Bridge")
	}
	return best, nil
}

func writeWSJSON(ws *ServerConn, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return ws.WriteText(b)
}

func randomID(prefix string) string {
	var b [12]byte
	_, _ = rand.Read(b[:])
	return prefix + "_" + hex.EncodeToString(b[:])
}
