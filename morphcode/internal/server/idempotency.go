package server

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	idempotencyHeader         = "X-Morph-Idempotency-Key"
	standardIdempotencyHeader = "Idempotency-Key"
	// idempotencyTTL covers offline outbox retries that flush minutes after the first attempt.
	idempotencyTTL          = 30 * time.Minute
	idempotencyMaxEntries   = 2048
	maxIdempotencyBodyBytes = 4 * 1024 * 1024
	maxIdempotencyPeekBytes = 10 * 1024 * 1024

	errIdempotencyHeadersMismatch = "idempotency key headers do not match"
	errIdempotencyBodyMismatch    = "idempotency key header does not match clientMessageId"
	errIdempotencyInvalidKey      = "idempotency key contains control characters"
)

type idempotencyEntry struct {
	done      chan struct{}
	ready     bool
	status    int
	headers   http.Header
	body      []byte
	expiresAt time.Time
}

type idempotencyCache struct {
	mu      sync.Mutex
	entries map[string]*idempotencyEntry
	now     func() time.Time
}

func newIdempotencyCache() *idempotencyCache {
	return &idempotencyCache{
		entries: make(map[string]*idempotencyEntry),
		now:     time.Now,
	}
}

func (c *idempotencyCache) evictLocked(now time.Time) {
	for k, e := range c.entries {
		if e.ready && !now.Before(e.expiresAt) {
			delete(c.entries, k)
		}
	}
	for len(c.entries) >= idempotencyMaxEntries {
		var oldestKey string
		var oldestTime time.Time
		found := false
		for k, e := range c.entries {
			if !e.ready {
				continue
			}
			if !found || e.expiresAt.Before(oldestTime) {
				oldestKey = k
				oldestTime = e.expiresAt
				found = true
			}
		}
		if !found {
			break
		}
		delete(c.entries, oldestKey)
	}
}

func normalizeIdempotencyKey(raw string) string {
	key := strings.TrimSpace(raw)
	if key == "" {
		return ""
	}
	if len(key) > 256 {
		sum := sha256.Sum256([]byte(key))
		return "sha256:" + hex.EncodeToString(sum[:])
	}
	return key
}

// hasIdempotencyControlChars reports whether a raw key contains ASCII control characters (incl. DEL).
func hasIdempotencyControlChars(raw string) bool {
	for _, r := range raw {
		if r < 0x20 || r == 0x7f {
			return true
		}
	}
	return false
}

// extractClientMessageID peeks the JSON body for `clientMessageId` and returns the raw value, restoring r.Body.
func extractClientMessageID(r *http.Request) string {
	if r.Body == nil {
		return ""
	}
	if r.ContentLength > maxIdempotencyPeekBytes {
		return ""
	}
	orig := r.Body
	prefix, err := io.ReadAll(io.LimitReader(orig, maxIdempotencyPeekBytes+1))
	if err != nil || len(prefix) > maxIdempotencyPeekBytes {
		r.Body = struct {
			io.Reader
			io.Closer
		}{
			Reader: io.MultiReader(bytes.NewReader(prefix), orig),
			Closer: orig,
		}
		return ""
	}
	_ = orig.Close()
	r.Body = io.NopCloser(bytes.NewReader(prefix))
	var envelope struct {
		ClientMessageID string `json:"clientMessageId"`
	}
	if json.Unmarshal(prefix, &envelope) != nil {
		return ""
	}
	return envelope.ClientMessageID
}

// resolveIdempotencyKey picks the request's idempotency key from `X-Morph-Idempotency-Key`, the standard
// `Idempotency-Key` header, and (optionally) the JSON body `clientMessageId`. Conflicting or malformed keys
// return a non-empty error message instead of silently preferring one source.
func resolveIdempotencyKey(r *http.Request, checkBodyClientMessageID bool) (string, string) {
	sources := []string{r.Header.Get(idempotencyHeader), r.Header.Get(standardIdempotencyHeader)}
	if checkBodyClientMessageID {
		sources = append(sources, extractClientMessageID(r))
	}
	for _, raw := range sources {
		if hasIdempotencyControlChars(raw) {
			return "", errIdempotencyInvalidKey
		}
	}
	morphKey := normalizeIdempotencyKey(sources[0])
	stdKey := normalizeIdempotencyKey(sources[1])
	if morphKey != "" && stdKey != "" && morphKey != stdKey {
		return "", errIdempotencyHeadersMismatch
	}
	headerKey := morphKey
	if headerKey == "" {
		headerKey = stdKey
	}
	if !checkBodyClientMessageID {
		return headerKey, ""
	}
	bodyKey := normalizeIdempotencyKey(sources[2])
	if headerKey != "" && bodyKey != "" && headerKey != bodyKey {
		return "", errIdempotencyBodyMismatch
	}
	if headerKey != "" {
		return headerKey, ""
	}
	return bodyKey, ""
}

type idempotencyRecorder struct {
	http.ResponseWriter
	wroteHeader bool
	status      int
	headers     http.Header
	buf         bytes.Buffer
	overflow    bool
}

func (rec *idempotencyRecorder) Unwrap() http.ResponseWriter {
	return rec.ResponseWriter
}

func (rec *idempotencyRecorder) WriteHeader(status int) {
	if rec.wroteHeader {
		return
	}
	rec.wroteHeader = true
	rec.status = status
	rec.headers = rec.ResponseWriter.Header().Clone()
	rec.ResponseWriter.WriteHeader(status)
}

func (rec *idempotencyRecorder) Write(p []byte) (int, error) {
	if !rec.wroteHeader {
		rec.WriteHeader(http.StatusOK)
	}
	if !rec.overflow {
		if rec.buf.Len()+len(p) <= maxIdempotencyBodyBytes {
			_, _ = rec.buf.Write(p)
		} else {
			rec.overflow = true
			rec.buf.Reset()
		}
	}
	return rec.ResponseWriter.Write(p)
}

func (s *Server) withIdempotency(checkBodyClientMessageID bool, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.idempotency == nil {
			next(w, r)
			return
		}
		key, keyErr := resolveIdempotencyKey(r, checkBodyClientMessageID)
		if keyErr != "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": keyErr})
			return
		}
		if key == "" {
			next(w, r)
			return
		}
		cacheKey := memberFromReq(r) + "\x00" + r.Method + "\x00" + r.URL.Path + "\x00" + key

		var entry *idempotencyEntry
		for {
			now := s.idempotency.now()
			s.idempotency.mu.Lock()
			existing, ok := s.idempotency.entries[cacheKey]
			if ok && (!existing.ready || now.Before(existing.expiresAt)) {
				s.idempotency.mu.Unlock()
				select {
				case <-existing.done:
				case <-r.Context().Done():
					return
				}
				if existing.ready {
					dst := w.Header()
					for hk, vals := range existing.headers {
						cp := make([]string, len(vals))
						copy(cp, vals)
						dst[hk] = cp
					}
					w.WriteHeader(existing.status)
					_, _ = w.Write(existing.body)
					return
				}
				continue
			}
			s.idempotency.evictLocked(now)
			entry = &idempotencyEntry{done: make(chan struct{})}
			s.idempotency.entries[cacheKey] = entry
			s.idempotency.mu.Unlock()
			break
		}

		rec := &idempotencyRecorder{ResponseWriter: w}
		completed := false
		defer func() {
			s.idempotency.mu.Lock()
			if completed && rec.wroteHeader && rec.status > 0 && rec.status < http.StatusInternalServerError && rec.status != http.StatusRequestTimeout && rec.status != http.StatusTooManyRequests && !rec.overflow {
				entry.status = rec.status
				entry.headers = rec.headers
				entry.body = append([]byte(nil), rec.buf.Bytes()...)
				entry.expiresAt = s.idempotency.now().Add(idempotencyTTL)
				entry.ready = true
			} else if s.idempotency.entries[cacheKey] == entry {
				delete(s.idempotency.entries, cacheKey)
			}
			close(entry.done)
			s.idempotency.mu.Unlock()
		}()

		next(rec, r)
		completed = true
	}
}
