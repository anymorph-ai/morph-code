package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// Persistent cross-repo thread groups (ENG-7627), strictly scoped to the requesting member.
// Every write wakes the member's GET /v1/code/events stream with a generic `changed` event.

const (
	threadGroupMaxBodyBytes = 64 << 10
	threadGroupMaxThreadIDs = 500
)

func (s *Server) registerThreadGroupRoutes() {
	s.mux.HandleFunc("GET /v1/code/thread-groups", s.auth(s.handleListThreadGroups))
	s.mux.HandleFunc("POST /v1/code/thread-groups", s.auth(s.handleCreateThreadGroup))
	s.mux.HandleFunc("PATCH /v1/code/thread-groups/{id}", s.auth(s.handleUpdateThreadGroup))
	s.mux.HandleFunc("DELETE /v1/code/thread-groups/{id}", s.auth(s.handleDeleteThreadGroup))
	s.mux.HandleFunc("PUT /v1/code/thread-groups/{id}/threads/{threadId}", s.auth(s.handleAssignThreadToGroup))
	s.mux.HandleFunc("DELETE /v1/code/thread-groups/{id}/threads/{threadId}", s.auth(s.handleRemoveThreadFromGroup))
}

type threadGroupCreateInput struct {
	Name      string   `json:"name"`
	ThreadIDs []string `json:"threadIds"`
}

type threadGroupPatchInput struct {
	Name      *string `json:"name"`
	SortOrder *int    `json:"sortOrder"`
	Collapsed *bool   `json:"collapsed"`
}

func threadGroupStoreStatus(err error) int {
	if errors.Is(err, store.ErrNotFound) {
		return http.StatusNotFound
	}
	return http.StatusInternalServerError
}

// ownedThreadGroup loads the {id} group and writes a 404 when it is missing or belongs to another member.
func (s *Server) ownedThreadGroup(w http.ResponseWriter, r *http.Request) (model.ThreadGroup, string, bool) {
	memberID := memberFromReq(r)
	g, err := s.store.GetThreadGroup(strings.TrimSpace(r.PathValue("id")))
	if err != nil || !s.recordOwnedBy(g.MemberID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_group_not_found"})
		return model.ThreadGroup{}, memberID, false
	}
	return g, memberID, true
}

// threadOwnedBy reports whether threadID exists and belongs to memberID.
func (s *Server) threadOwnedBy(threadID, memberID string) bool {
	if threadID == "" {
		return false
	}
	th, err := s.store.GetThread(threadID)
	return err == nil && s.recordOwnedBy(th.MemberID, memberID)
}

func (s *Server) threadGroupsETag(memberID string) string {
	memberGen, globalGen := s.store.ThreadGroupsGeneration(memberID)
	return fmt.Sprintf(`W/"tg-%d-%d-%x"`, memberGen, globalGen, s.stateScopeHash(memberID, 0))
}

func (s *Server) handleListThreadGroups(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	etag := s.threadGroupsETag(memberID)
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	groups, err := s.store.ListThreadGroups(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"groups": groups})
}

func (s *Server) handleCreateThreadGroup(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	var in threadGroupCreateInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, threadGroupMaxBodyBytes)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	name, err := model.NormalizeThreadGroupName(in.Name)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if len(in.ThreadIDs) > threadGroupMaxThreadIDs {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "too_many_threads"})
		return
	}
	threadIDs := make([]string, 0, len(in.ThreadIDs))
	seen := make(map[string]bool, len(in.ThreadIDs))
	for _, raw := range in.ThreadIDs {
		tid := strings.TrimSpace(raw)
		if seen[tid] {
			continue
		}
		if !s.threadOwnedBy(tid, memberID) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
			return
		}
		seen[tid] = true
		threadIDs = append(threadIDs, tid)
	}
	g, err := s.store.CreateThreadGroup(model.ThreadGroup{MemberID: memberID, Name: name, ThreadIDs: threadIDs})
	if err != nil {
		writeJSON(w, threadGroupStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"group": g})
}

func (s *Server) handleUpdateThreadGroup(w http.ResponseWriter, r *http.Request) {
	g, _, ok := s.ownedThreadGroup(w, r)
	if !ok {
		return
	}
	var in threadGroupPatchInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, threadGroupMaxBodyBytes)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if in.Name != nil {
		name, err := model.NormalizeThreadGroupName(*in.Name)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		g.Name = name
	}
	if in.SortOrder != nil {
		g.SortOrder = *in.SortOrder
	}
	if in.Collapsed != nil {
		g.Collapsed = *in.Collapsed
	}
	updated, err := s.store.UpdateThreadGroup(g)
	if err != nil {
		writeJSON(w, threadGroupStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"group": updated})
}

func (s *Server) handleDeleteThreadGroup(w http.ResponseWriter, r *http.Request) {
	g, _, ok := s.ownedThreadGroup(w, r)
	if !ok {
		return
	}
	if err := s.store.DeleteThreadGroup(g.ID); err != nil {
		writeJSON(w, threadGroupStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": g.ID})
}

func (s *Server) handleAssignThreadToGroup(w http.ResponseWriter, r *http.Request) {
	g, memberID, ok := s.ownedThreadGroup(w, r)
	if !ok {
		return
	}
	threadID := strings.TrimSpace(r.PathValue("threadId"))
	if !s.threadOwnedBy(threadID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	updated, err := s.store.AssignThreadToGroup(g.ID, threadID, "")
	if err != nil {
		writeJSON(w, threadGroupStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"group": updated})
}

func (s *Server) handleRemoveThreadFromGroup(w http.ResponseWriter, r *http.Request) {
	g, _, ok := s.ownedThreadGroup(w, r)
	if !ok {
		return
	}
	updated, err := s.store.RemoveThreadFromGroup(g.ID, strings.TrimSpace(r.PathValue("threadId")))
	if err != nil {
		writeJSON(w, threadGroupStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"group": updated})
}
