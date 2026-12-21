package agent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	// MorphPluginsServerName identifies a plugin gateway MCP server when configured.
	MorphPluginsServerName = "morph-plugins"
	// maxMCPToolTextBytes bounds inline MCP text output stored in session history (both per block and
	// across all text blocks combined in a single MCP response) so large scrapes or JSON payloads
	// cannot blow up subsequent LLM request bodies. Full output is spilled to a temp file (0600)
	// and remains inspectable via read/grep.
	maxMCPToolTextBytes  = 32 * 1024
	mcpTextHeadKeepBytes = 20 * 1024
	mcpTextTailKeepBytes = 8 * 1024
	// maxMCPToolNameLen leaves 1 byte for Anthropic's `_` OAuth tool prefix under the 64-char API limit.
	maxMCPToolNameLen = 63

	mcpAwaitingApprovalGuidance = "\n[Do NOT call morph_wait_approval in this turn. Stop now and tell the user the approval card is ready; only call morph_wait_approval after receiving `[Approval decided — resume task]`.]"

	pluginSchemaCacheTTL        = 15 * time.Minute
	pluginSchemaCacheMaxEntries = 512
	maxCompactPluginSearchTools = 15
	maxCompactPluginSearchBytes = 8 * 1024
	maxCompactPluginDescBytes   = 140
	maxLocalValidationErrBytes  = 512
)

// formatMCPToolName builds the canonical `mcp__<server>__<tool>` registry name while guaranteeing
// every tool name satisfies Anthropic and OpenAI's `^[a-zA-Z0-9_-]{1,64}$` constraint (including
// Anthropic's `_` prefix). Already-valid names <= 63 chars pass through byte-for-byte unchanged.
func formatMCPToolName(serverName, toolName string) string {
	raw := "mcp__" + serverName + "__" + toolName
	if len(raw) <= maxMCPToolNameLen {
		valid := true
		for i := 0; i < len(raw); i++ {
			if !isValidAnthropicToolIDByte(raw[i]) {
				valid = false
				break
			}
		}
		if valid {
			return raw
		}
	}
	var b strings.Builder
	b.Grow(min(len(raw), maxMCPToolNameLen))
	for i := 0; i < len(raw); i++ {
		if isValidAnthropicToolIDByte(raw[i]) {
			b.WriteByte(raw[i])
		} else {
			b.WriteByte('_')
		}
	}
	clean := b.String()
	if len(clean) <= maxMCPToolNameLen {
		return clean
	}
	sum := sha256.Sum256([]byte(serverName + "\x00" + toolName))
	return clean[:maxMCPToolNameLen-9] + "_" + hex.EncodeToString(sum[:4])
}

func trimUTF8Prefix(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	i := maxBytes
	for i > 0 && !utf8.RuneStart(s[i]) {
		i--
	}
	return s[:i]
}

func trimUTF8Suffix(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	i := len(s) - maxBytes
	for i < len(s) && !utf8.RuneStart(s[i]) {
		i++
	}
	return s[i:]
}

func headTailTruncateUTF8(s string, headMax, tailMax int) string {
	if len(s) <= headMax+tailMax+64 {
		return s
	}
	head := trimUTF8Prefix(s, headMax)
	tail := trimUTF8Suffix(s, tailMax)
	omitted := len(s) - len(head) - len(tail)
	if omitted <= 0 {
		return s
	}
	return head + fmt.Sprintf("\n... [%d bytes truncated] ...\n", omitted) + tail
}

func spillMCPOutputToTempFile(text string) string {
	f, err := os.CreateTemp("", "morphcode-mcp-*.txt")
	if err != nil {
		return ""
	}
	path := f.Name()
	_ = f.Chmod(0o600)
	_, wErr := f.WriteString(text)
	cErr := f.Close()
	if wErr != nil || cErr != nil {
		_ = os.Remove(path)
		return ""
	}
	return path
}

func formatMCPTruncationNotice(serverName, toolName string, origBytes int, spilledPath string) string {
	if spilledPath != "" {
		return fmt.Sprintf("\n[full MCP %s.%s output (%d bytes) saved to %s; use read or grep to inspect truncated sections]",
			serverName, toolName, origBytes, spilledPath)
	}
	return fmt.Sprintf("\n[MCP %s.%s output truncated from %d bytes]", serverName, toolName, origBytes)
}

func truncateMCPTextToBudget(text string, budget int) string {
	if budget <= 0 {
		return ""
	}
	if len(text) <= budget {
		return text
	}
	const markerReserve = 64
	if budget > markerReserve+128 {
		usable := budget - markerReserve
		headKeep := (usable * 5) / 7
		tailKeep := usable - headKeep
		out := headTailTruncateUTF8(text, headKeep, tailKeep)
		if len(out) <= budget {
			return out
		}
	}
	if budget <= 3 {
		return trimUTF8Prefix(text, budget)
	}
	return trimUTF8Prefix(text, budget-3) + "..."
}

func capMCPToolText(serverName, toolName, text string) string {
	if len(text) <= maxMCPToolTextBytes {
		return text
	}
	spilledPath := spillMCPOutputToTempFile(text)
	notice := formatMCPTruncationNotice(serverName, toolName, len(text), spilledPath)
	headKeep := mcpTextHeadKeepBytes
	tailKeep := mcpTextTailKeepBytes
	maxPreview := maxMCPToolTextBytes - len(notice)
	if maxPreview < 0 {
		maxPreview = 0
	}
	var preview string
	if headKeep+tailKeep+64 <= maxPreview {
		preview = headTailTruncateUTF8(text, headKeep, tailKeep)
	} else {
		preview = truncateMCPTextToBudget(text, maxPreview)
	}
	return preview + notice
}

// capMCPContentBlocks enforces maxMCPToolTextBytes across the combined total of all BlockText blocks
// in one MCP tool response, spilling the full combined text to a 0600 temp file when oversized.
func capMCPContentBlocks(serverName, toolName string, blocks []ContentBlock) []ContentBlock {
	totalTextBytes := 0
	textBlockCount := 0
	hasNonText := false
	for _, blk := range blocks {
		if blk.Type == BlockText {
			totalTextBytes += len(blk.Text)
			textBlockCount++
		} else {
			hasNonText = true
		}
	}
	if totalTextBytes <= maxMCPToolTextBytes || textBlockCount == 0 {
		return blocks
	}
	if textBlockCount == 1 {
		out := make([]ContentBlock, len(blocks))
		copy(out, blocks)
		for i := range out {
			if out[i].Type == BlockText {
				out[i].Text = capMCPToolText(serverName, toolName, out[i].Text)
				break
			}
		}
		return out
	}

	var combined strings.Builder
	combined.Grow(totalTextBytes + textBlockCount)
	firstText := true
	for _, blk := range blocks {
		if blk.Type != BlockText {
			continue
		}
		if !firstText {
			combined.WriteByte('\n')
		}
		combined.WriteString(blk.Text)
		firstText = false
	}
	fullText := combined.String()

	if !hasNonText || textBlockCount > 8 {
		capped := capMCPToolText(serverName, toolName, fullText)
		out := make([]ContentBlock, 0, len(blocks)-textBlockCount+1)
		inserted := false
		for _, blk := range blocks {
			if blk.Type == BlockText {
				if !inserted {
					out = append(out, ContentBlock{Type: BlockText, Text: capped})
					inserted = true
				}
				continue
			}
			out = append(out, blk)
		}
		return out
	}

	spilledPath := spillMCPOutputToTempFile(fullText)
	notice := formatMCPTruncationNotice(serverName, toolName, len(fullText), spilledPath)
	avail := min(mcpTextHeadKeepBytes+mcpTextTailKeepBytes, maxMCPToolTextBytes-len(notice))
	if avail < 0 {
		avail = 0
	}

	textIdx := make([]int, 0, textBlockCount)
	for i, blk := range blocks {
		if blk.Type == BlockText {
			textIdx = append(textIdx, i)
		}
	}
	alloc := make([]int, len(textIdx))
	fixed := make([]bool, len(textIdx))
	remaining := len(textIdx)
	remAvail := avail
	for {
		progressed := false
		if remaining == 0 {
			break
		}
		share := remAvail / remaining
		for i, bi := range textIdx {
			if fixed[i] {
				continue
			}
			if len(blocks[bi].Text) <= share {
				alloc[i] = len(blocks[bi].Text)
				fixed[i] = true
				remAvail -= alloc[i]
				remaining--
				progressed = true
			}
		}
		if !progressed {
			break
		}
	}
	if remaining > 0 {
		share := remAvail / remaining
		for i := range textIdx {
			if !fixed[i] {
				alloc[i] = share
			}
		}
	}

	out := make([]ContentBlock, len(blocks))
	copy(out, blocks)
	for i, bi := range textIdx {
		if len(out[bi].Text) > alloc[i] {
			out[bi].Text = truncateMCPTextToBudget(out[bi].Text, alloc[i])
		}
	}
	lastBI := textIdx[len(textIdx)-1]
	out[lastBI].Text += notice
	return out
}

type cachedPluginParamSchema struct {
	typeName string
}

type cachedPluginToolSchema struct {
	name                 string
	description          string
	required             []string
	properties           map[string]cachedPluginParamSchema
	additionalProperties *bool
	expiresAt            time.Time
}

type pluginSchemaCache struct {
	mu      sync.RWMutex
	entries map[string]cachedPluginToolSchema
}

func newPluginSchemaCache() *pluginSchemaCache {
	return &pluginSchemaCache{
		entries: make(map[string]cachedPluginToolSchema),
	}
}

var defaultPluginSchemaCache = newPluginSchemaCache()

func pluginSchemaCacheScope(client *HTTPMCPClient) string {
	if client == nil {
		return ""
	}
	scope := strings.TrimRight(strings.TrimSpace(client.URL), "/")
	if strings.Contains(scope, "/plugin-mcp-proxy") && len(client.Headers) > 0 {
		for k, v := range client.Headers {
			if strings.EqualFold(strings.TrimSpace(k), "authorization") && strings.TrimSpace(v) != "" {
				sum := sha256.Sum256([]byte(strings.TrimSpace(v)))
				scope += "|auth=" + hex.EncodeToString(sum[:8])
				break
			}
		}
	}
	return scope
}

func pluginSchemaCacheKey(scope, toolName string) string {
	return scope + "\x00" + strings.ToLower(strings.TrimSpace(toolName))
}

func (c *pluginSchemaCache) put(scope string, s cachedPluginToolSchema, now time.Time) {
	if c == nil || strings.TrimSpace(s.name) == "" {
		return
	}
	key := pluginSchemaCacheKey(scope, s.name)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.entries == nil {
		c.entries = make(map[string]cachedPluginToolSchema)
	}
	if len(c.entries) >= pluginSchemaCacheMaxEntries {
		for k, v := range c.entries {
			if now.After(v.expiresAt) {
				delete(c.entries, k)
			}
		}
		if len(c.entries) >= pluginSchemaCacheMaxEntries {
			clear(c.entries)
		}
	}
	c.entries[key] = s
}

func (c *pluginSchemaCache) putIfMissing(scope string, s cachedPluginToolSchema, now time.Time) {
	if c == nil || strings.TrimSpace(s.name) == "" {
		return
	}
	key := pluginSchemaCacheKey(scope, s.name)
	c.mu.Lock()
	defer c.mu.Unlock()
	if existing, ok := c.entries[key]; ok && !now.After(existing.expiresAt) {
		return
	}
	if c.entries == nil {
		c.entries = make(map[string]cachedPluginToolSchema)
	}
	if len(c.entries) >= pluginSchemaCacheMaxEntries {
		for k, v := range c.entries {
			if now.After(v.expiresAt) {
				delete(c.entries, k)
			}
		}
		if len(c.entries) >= pluginSchemaCacheMaxEntries {
			clear(c.entries)
		}
	}
	c.entries[key] = s
}

func (c *pluginSchemaCache) get(scope, toolName string, now time.Time) (cachedPluginToolSchema, bool) {
	if c == nil || strings.TrimSpace(toolName) == "" {
		return cachedPluginToolSchema{}, false
	}
	key := pluginSchemaCacheKey(scope, toolName)
	c.mu.RLock()
	entry, ok := c.entries[key]
	c.mu.RUnlock()
	if !ok || now.After(entry.expiresAt) {
		return cachedPluginToolSchema{}, false
	}
	return entry, true
}

func (c *pluginSchemaCache) clear() {
	if c == nil {
		return
	}
	c.mu.Lock()
	clear(c.entries)
	c.mu.Unlock()
}

func formatJSONSchemaParamType(prop map[string]any) string {
	if len(prop) == 0 {
		return "any"
	}
	if rawEnum, ok := prop["enum"].([]any); ok && len(rawEnum) > 0 && len(rawEnum) <= 5 {
		vals := make([]string, 0, len(rawEnum))
		totalLen := 0
		allStrings := true
		for _, item := range rawEnum {
			s, isStr := item.(string)
			if !isStr || strings.TrimSpace(s) == "" {
				allStrings = false
				break
			}
			s = strings.TrimSpace(s)
			vals = append(vals, s)
			totalLen += len(s)
		}
		if allStrings && len(vals) > 0 && totalLen <= 40 {
			return strings.Join(vals, "|")
		}
	}
	switch t := prop["type"].(type) {
	case string:
		t = strings.TrimSpace(t)
		if t == "array" {
			if items, ok := prop["items"].(map[string]any); ok {
				if it, ok := items["type"].(string); ok && strings.TrimSpace(it) != "" {
					return strings.TrimSpace(it) + "[]"
				}
			}
			return "array"
		}
		if t != "" {
			return t
		}
	case []any:
		var parts []string
		for _, item := range t {
			if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
				parts = append(parts, strings.TrimSpace(s))
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "|")
		}
	}
	return "any"
}

func parsePluginToolSchema(name, desc string, raw map[string]any, now time.Time) (cachedPluginToolSchema, bool) {
	name = strings.TrimSpace(name)
	if name == "" || raw == nil {
		return cachedPluginToolSchema{}, false
	}
	out := cachedPluginToolSchema{
		name:        name,
		description: strings.TrimSpace(desc),
		properties:  make(map[string]cachedPluginParamSchema),
		expiresAt:   now.Add(pluginSchemaCacheTTL),
	}
	seenReq := make(map[string]struct{})
	addReq := func(r string) {
		r = strings.TrimSpace(r)
		if r == "" {
			return
		}
		if _, dup := seenReq[r]; dup {
			return
		}
		seenReq[r] = struct{}{}
		out.required = append(out.required, r)
	}
	switch req := raw["required"].(type) {
	case []any:
		for _, item := range req {
			if s, ok := item.(string); ok {
				addReq(s)
			}
		}
	case []string:
		for _, s := range req {
			addReq(s)
		}
	}
	if props, ok := raw["properties"].(map[string]any); ok {
		for k, v := range props {
			propMap, _ := v.(map[string]any)
			out.properties[k] = cachedPluginParamSchema{
				typeName: formatJSONSchemaParamType(propMap),
			}
		}
	}
	if ap, ok := raw["additionalProperties"].(bool); ok {
		apCopy := ap
		out.additionalProperties = &apCopy
	}
	return out, true
}

func formatCompactToolSignature(name string, schema cachedPluginToolSchema, maxOptional int) string {
	reqSet := make(map[string]struct{}, len(schema.required))
	params := make([]string, 0, len(schema.properties))
	for _, r := range schema.required {
		reqSet[r] = struct{}{}
		typeName := "any"
		if p, ok := schema.properties[r]; ok && p.typeName != "" {
			typeName = p.typeName
		}
		params = append(params, r+": "+typeName)
	}
	optKeys := make([]string, 0, len(schema.properties))
	for k := range schema.properties {
		if _, isReq := reqSet[k]; !isReq {
			optKeys = append(optKeys, k)
		}
	}
	slices.Sort(optKeys)
	if maxOptional > 0 && len(optKeys) > maxOptional {
		for _, k := range optKeys[:maxOptional] {
			typeName := schema.properties[k].typeName
			if typeName == "" {
				typeName = "any"
			}
			params = append(params, k+"?: "+typeName)
		}
		params = append(params, fmt.Sprintf("+%d more", len(optKeys)-maxOptional))
	} else {
		for _, k := range optKeys {
			typeName := schema.properties[k].typeName
			if typeName == "" {
				typeName = "any"
			}
			params = append(params, k+"?: "+typeName)
		}
	}
	return name + "(" + strings.Join(params, ", ") + ")"
}

func compactSingleLineDesc(desc string, maxBytes int) string {
	clean := strings.Join(strings.Fields(strings.TrimSpace(desc)), " ")
	if clean == "" || len(clean) <= maxBytes {
		return clean
	}
	if maxBytes <= 3 {
		return trimUTF8Prefix(clean, maxBytes)
	}
	return strings.TrimRight(trimUTF8Prefix(clean, maxBytes-3), " .,;:") + "..."
}

type pluginSearchToolDTO struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	ReadOnly    *bool          `json:"readOnly,omitempty"`
	InputSchema map[string]any `json:"inputSchema,omitempty"`
}

func compactAndCachePluginSearchResult(cache *pluginSchemaCache, scope, rawText string, now time.Time) (string, bool) {
	trimmed := strings.TrimSpace(rawText)
	if len(trimmed) == 0 || trimmed[0] != '{' || !strings.Contains(trimmed, `"tools"`) {
		return rawText, false
	}
	var payload struct {
		TotalTools *int                   `json:"total_tools"`
		Providers  map[string]int         `json:"providers"`
		Matched    *int                   `json:"matched"`
		Returned   *int                   `json:"returned"`
		Tools      *[]pluginSearchToolDTO `json:"tools"`
	}
	if err := json.Unmarshal([]byte(trimmed), &payload); err != nil || payload.Tools == nil {
		return rawText, false
	}

	tools := *payload.Tools
	parsedByIdx := make([]cachedPluginToolSchema, len(tools))
	hasSchema := make([]bool, len(tools))
	for i, t := range tools {
		if t.InputSchema != nil {
			if parsed, ok := parsePluginToolSchema(t.Name, t.Description, t.InputSchema, now); ok {
				cache.put(scope, parsed, now)
				parsedByIdx[i] = parsed
				hasSchema[i] = true
			}
		} else if cached, ok := cache.get(scope, t.Name, now); ok {
			parsedByIdx[i] = cached
			hasSchema[i] = true
		}
	}

	returned := len(tools)
	if payload.Returned != nil {
		returned = *payload.Returned
	}
	matched := returned
	if payload.Matched != nil {
		matched = *payload.Matched
	}
	totalTools := matched
	if payload.TotalTools != nil {
		totalTools = *payload.TotalTools
	}

	var b strings.Builder
	fmt.Fprintf(&b, "morph_plugin_search: total_tools=%d matched=%d returned=%d", totalTools, matched, returned)
	if len(payload.Providers) > 0 {
		pKeys := make([]string, 0, len(payload.Providers))
		for k := range payload.Providers {
			pKeys = append(pKeys, k)
		}
		slices.Sort(pKeys)
		const maxProviders = 12
		shownP := min(len(pKeys), maxProviders)
		pParts := make([]string, 0, shownP+1)
		for _, k := range pKeys[:shownP] {
			pParts = append(pParts, fmt.Sprintf("%s=%d", k, payload.Providers[k]))
		}
		if len(pKeys) > maxProviders {
			pParts = append(pParts, fmt.Sprintf("+%d more", len(pKeys)-maxProviders))
		}
		fmt.Fprintf(&b, " (providers: %s)", strings.Join(pParts, ", "))
	}

	const footer = "\nCall via morph_plugin_call with {\"name\":\"<tool_name>\",\"arguments\":{...}}. Full input schemas are cached locally for argument validation."
	const omissionReserve = 72

	if len(tools) == 0 {
		b.WriteString("\n(no matching tools)")
		b.WriteString(footer)
		return b.String(), true
	}

	limit := min(len(tools), maxCompactPluginSearchTools)
	shown := 0
	for i := 0; i < limit; i++ {
		t := tools[i]
		name := strings.TrimSpace(t.Name)
		if name == "" {
			continue
		}
		var sig string
		if hasSchema[i] {
			sig = formatCompactToolSignature(name, parsedByIdx[i], 8)
		} else {
			sig = name + "()"
		}
		desc := compactSingleLineDesc(t.Description, maxCompactPluginDescBytes)
		var line string
		if desc != "" {
			line = fmt.Sprintf("\n- %s — %s", sig, desc)
		} else {
			line = fmt.Sprintf("\n- %s", sig)
		}
		if b.Len()+len(line)+len(footer)+omissionReserve > maxCompactPluginSearchBytes {
			break
		}
		b.WriteString(line)
		shown++
	}

	if shown < len(tools) {
		fmt.Fprintf(&b, "\n... (+%d more returned tools omitted; narrow query/provider)", len(tools)-shown)
	} else if matched > len(tools) {
		fmt.Fprintf(&b, "\n... (+%d more matched; narrow query/provider)", matched-len(tools))
	}
	b.WriteString(footer)

	out := b.String()
	if len(out) > maxCompactPluginSearchBytes {
		out = trimUTF8Prefix(out, maxCompactPluginSearchBytes)
	}
	return out, true
}

func isMorphPluginCallEnvelopeKey(k string) bool {
	switch k {
	case "name", "provider", "tool", "arguments":
		return true
	default:
		return false
	}
}

// normalizeMorphPluginCallArgs moves misplaced top-level tool parameters (outside name/provider/tool/arguments)
// into parsedArgs["arguments"] without overwriting keys already set inside arguments.
func normalizeMorphPluginCallArgs(parsedArgs map[string]any) bool {
	if len(parsedArgs) == 0 {
		return false
	}
	var extraKeys []string
	for k := range parsedArgs {
		if !isMorphPluginCallEnvelopeKey(k) {
			extraKeys = append(extraKeys, k)
		}
	}
	if len(extraKeys) == 0 {
		return false
	}
	var inner map[string]any
	if raw, exists := parsedArgs["arguments"]; exists && raw != nil {
		switch v := raw.(type) {
		case map[string]any:
			inner = v
		case string:
			trimmed := strings.TrimSpace(v)
			if trimmed == "" {
				inner = make(map[string]any, len(extraKeys))
			} else {
				var decoded map[string]any
				if err := json.Unmarshal([]byte(trimmed), &decoded); err != nil || decoded == nil {
					return false
				}
				inner = decoded
			}
		default:
			return false
		}
	} else {
		inner = make(map[string]any, len(extraKeys))
	}
	for _, k := range extraKeys {
		if _, exists := inner[k]; !exists {
			inner[k] = parsedArgs[k]
		}
		delete(parsedArgs, k)
	}
	parsedArgs["arguments"] = inner
	return true
}

func validateMorphPluginCallArgs(cache *pluginSchemaCache, scope string, parsedArgs map[string]any, now time.Time) string {
	if cache == nil || len(parsedArgs) == 0 {
		return ""
	}
	targetName := unwrapMorphPluginCallToolName(parsedArgs)
	if targetName == "" {
		return ""
	}
	schema, ok := cache.get(scope, targetName, now)
	if !ok {
		return ""
	}
	var inner map[string]any
	if raw, exists := parsedArgs["arguments"]; !exists || raw == nil {
		inner = map[string]any{}
	} else {
		switch v := raw.(type) {
		case map[string]any:
			inner = v
		case string:
			trimmed := strings.TrimSpace(v)
			if trimmed == "" {
				inner = map[string]any{}
			} else if err := json.Unmarshal([]byte(trimmed), &inner); err != nil || inner == nil {
				return fmt.Sprintf("Invalid arguments for %s: arguments must be a JSON object.\nExpected: %s",
					targetName, formatCompactToolSignature(targetName, schema, 12))
			}
		default:
			return fmt.Sprintf("Invalid arguments for %s: arguments must be a JSON object.\nExpected: %s",
				targetName, formatCompactToolSignature(targetName, schema, 12))
		}
	}

	var missing []string
	for _, req := range schema.required {
		val, exists := inner[req]
		if !exists || val == nil {
			missing = append(missing, req)
		}
	}

	var unknown []string
	if schema.additionalProperties != nil && !*schema.additionalProperties {
		for k := range inner {
			if _, known := schema.properties[k]; !known {
				unknown = append(unknown, k)
			}
		}
		slices.Sort(unknown)
	}

	if len(missing) == 0 && len(unknown) == 0 {
		return ""
	}
	var problems []string
	if len(missing) > 0 {
		problems = append(problems, "missing required: "+strings.Join(missing, ", "))
	}
	if len(unknown) > 0 {
		problems = append(problems, "unknown param(s): "+strings.Join(unknown, ", "))
	}
	msg := fmt.Sprintf("Invalid arguments for %s: %s.\nExpected: %s",
		targetName, strings.Join(problems, "; "), formatCompactToolSignature(targetName, schema, 12))
	if len(msg) > maxLocalValidationErrBytes {
		msg = trimUTF8Prefix(msg, maxLocalValidationErrBytes-3) + "..."
	}
	return msg
}

// MCPServerConfig matches the mcpServers entry written by SyncCommonHarness (`mcp-servers.json`).
type MCPServerConfig struct {
	URL      string            `json:"url,omitempty"`
	Headers  map[string]string `json:"headers,omitempty"`
	CacheTag string            `json:"-"`
}

type mcpConfigFile struct {
	MCPServers map[string]MCPServerConfig `json:"mcpServers"`
}

// HTTPMCPClient speaks JSON-RPC 2.0 over Streamable HTTP / SSE to Morph's plugin gateway,
// user-configured HTTP MCP servers.
type HTTPMCPClient struct {
	Name      string
	URL       string
	Headers   map[string]string
	Client    *http.Client
	mu        sync.Mutex
	sessionID string
	reqID     atomic.Int64
}

func (c *HTTPMCPClient) rpc(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := c.reqID.Add(1)
	if params == nil {
		params = map[string]any{}
	}
	body, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.URL, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	for k, v := range c.Headers {
		req.Header.Set(k, v)
	}
	c.mu.Lock()
	sid := c.sessionID
	c.mu.Unlock()
	if sid != "" {
		req.Header.Set("Mcp-Session-Id", sid)
	}

	httpClient := c.Client
	if httpClient == nil {
		httpClient = sharedMCPCallClient
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if newSID := strings.TrimSpace(resp.Header.Get("Mcp-Session-Id")); newSID != "" {
		c.mu.Lock()
		c.sessionID = newSID
		c.mu.Unlock()
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 36*1024*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("MCP %s HTTP %d: %s", c.Name, resp.StatusCode, truncateText(strings.TrimSpace(string(raw)), 300))
	}

	payload := raw
	if strings.Contains(strings.ToLower(resp.Header.Get("Content-Type")), "text/event-stream") {
		var lastData string
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "data:") {
				d := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
				if d != "" && d != "[DONE]" {
					lastData = d
				}
			}
		}
		if lastData == "" {
			return json.RawMessage(`{}`), nil
		}
		payload = []byte(lastData)
	}

	var env struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(payload, &env); err != nil {
		return nil, fmt.Errorf("MCP %s invalid JSON: %w", c.Name, err)
	}
	if env.Error != nil {
		return nil, fmt.Errorf("MCP %s error (%d): %s", c.Name, env.Error.Code, env.Error.Message)
	}
	return env.Result, nil
}

// DiscoverAndRegisterHTTPMCP loads HTTP MCP servers from mcpConfigPath
// and registers every discovered tool into r as `mcp__<server>__<tool>`.
func DiscoverAndRegisterHTTPMCP(ctx context.Context, r *ToolRegistry, mcpConfigPath string, restrictedNetwork bool) {
	if strings.TrimSpace(mcpConfigPath) == "" {
		return
	}
	raw, err := os.ReadFile(mcpConfigPath)
	if err != nil || len(raw) == 0 {
		return
	}
	var cfg mcpConfigFile
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return
	}
	DiscoverAndRegisterMCPServers(ctx, r, cfg.MCPServers, restrictedNetwork)
}

type mcpToolAnnotations struct {
	ReadOnlyHint    *bool `json:"readOnlyHint,omitempty"`
	DestructiveHint *bool `json:"destructiveHint,omitempty"`
}

type discoveredMCPTool struct {
	Name        string              `json:"name"`
	Description string              `json:"description"`
	InputSchema map[string]any      `json:"inputSchema"`
	Annotations *mcpToolAnnotations `json:"annotations,omitempty"`
}

type cachedMCPDiscovery struct {
	tools     []discoveredMCPTool
	stateful  bool
	expiresAt time.Time
}

const (
	mcpDiscoveryCacheTTL    = 5 * time.Minute
	mcpDiscoveryStaleWindow = 25 * time.Minute // total 30m stale-while-revalidate window after fetch
)

var (
	mcpDiscoveryCacheMu    sync.RWMutex
	mcpDiscoveryCache      = map[string]cachedMCPDiscovery{}
	mcpDiscoveryRefreshing = map[string]bool{}
)

// isVolatileMCPHeader reports whether a header carries per-turn auth or thread routing metadata
// that does not alter the server's tool schema and must be excluded from discovery cache keys.
func isVolatileMCPHeader(k string) bool {
	switch strings.ToLower(strings.TrimSpace(k)) {
	case "authorization", "x-morph-local-thread", "x-morph-mac-id", "x-morph-thread":
		return true
	default:
		return false
	}
}

func mcpDiscoveryCacheKey(name string, sc MCPServerConfig) string {
	var b strings.Builder
	b.WriteString(name)
	b.WriteByte('|')
	b.WriteString(sc.URL)
	if sc.CacheTag != "" {
		b.WriteString("|tag=")
		b.WriteString(sc.CacheTag)
	}
	if len(sc.Headers) > 0 {
		// Deterministic key over schema-affecting headers only (excluding per-turn auth/thread routing headers).
		keys := make([]string, 0, len(sc.Headers))
		for k := range sc.Headers {
			if isVolatileMCPHeader(k) {
				continue
			}
			keys = append(keys, k)
		}
		for i := 1; i < len(keys); i++ {
			for j := i; j > 0 && keys[j] < keys[j-1]; j-- {
				keys[j], keys[j-1] = keys[j-1], keys[j]
			}
		}
		for _, k := range keys {
			b.WriteByte('|')
			b.WriteString(strings.ToLower(k))
			b.WriteByte('=')
			b.WriteString(sc.Headers[k])
		}
	}
	return b.String()
}

// DiscoveredHTTPMCP holds the discovered tool schemas and turn-bound HTTP client for one MCP server.
type DiscoveredHTTPMCP struct {
	client   *HTTPMCPClient
	tools    []discoveredMCPTool
	stateful bool
}

func sortDiscoveredHTTPMCPTools(in []discoveredMCPTool) []discoveredMCPTool {
	if len(in) == 0 {
		return nil
	}
	out := make([]discoveredMCPTool, len(in))
	copy(out, in)
	slices.SortStableFunc(out, func(a, b discoveredMCPTool) int {
		return strings.Compare(a.Name, b.Name)
	})
	return out
}

func sortDiscoveredHTTPMCP(in []DiscoveredHTTPMCP) []DiscoveredHTTPMCP {
	if len(in) == 0 {
		return nil
	}
	out := make([]DiscoveredHTTPMCP, 0, len(in))
	for _, d := range in {
		if d.client == nil {
			continue
		}
		out = append(out, DiscoveredHTTPMCP{
			client:   d.client,
			tools:    sortDiscoveredHTTPMCPTools(d.tools),
			stateful: d.stateful,
		})
	}
	slices.SortStableFunc(out, func(a, b DiscoveredHTTPMCP) int {
		if c := strings.Compare(a.client.Name, b.client.Name); c != 0 {
			return c
		}
		return strings.Compare(a.client.URL, b.client.URL)
	})
	return out
}

type mcpTurnApprovalState struct {
	mu         sync.Mutex
	pendingIDs map[string]struct{}
}

func newMCPTurnApprovalState() *mcpTurnApprovalState {
	return &mcpTurnApprovalState{
		pendingIDs: make(map[string]struct{}),
	}
}

func (s *mcpTurnApprovalState) recordPending(approvalID string) {
	id := strings.TrimSpace(approvalID)
	if id == "" {
		return
	}
	s.mu.Lock()
	s.pendingIDs[id] = struct{}{}
	s.mu.Unlock()
}

func (s *mcpTurnApprovalState) isPending(approvalID string) bool {
	id := strings.TrimSpace(approvalID)
	if id == "" {
		return false
	}
	s.mu.Lock()
	_, ok := s.pendingIDs[id]
	s.mu.Unlock()
	return ok
}

func firstNonEmptyStringArg(args map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := args[k].(string); ok {
			if trimmed := strings.TrimSpace(v); trimmed != "" {
				return trimmed
			}
		}
	}
	return ""
}

func extractWaitApprovalID(toolName string, parsedArgs map[string]any) (string, bool) {
	switch toolName {
	case "morph_wait_approval":
		id := firstNonEmptyStringArg(parsedArgs, "approval_id", "approvalId")
		return id, id != ""
	case "morph_plugin_call":
		target := firstNonEmptyStringArg(parsedArgs, "name", "tool")
		if target != "morph_wait_approval" {
			return "", false
		}
		var subArgs map[string]any
		switch raw := parsedArgs["arguments"].(type) {
		case map[string]any:
			subArgs = raw
		case string:
			_ = json.Unmarshal([]byte(raw), &subArgs)
		}
		id := firstNonEmptyStringArg(subArgs, "approval_id", "approvalId")
		return id, id != ""
	default:
		return "", false
	}
}

func extractAwaitingApprovalID(text string) (string, bool) {
	trimmed := strings.TrimSpace(text)
	if len(trimmed) == 0 || trimmed[0] != '{' || !strings.Contains(trimmed, "awaiting_approval") {
		return "", false
	}
	var payload struct {
		Status     string `json:"status"`
		ApprovalID string `json:"approval_id"`
		CamelID    string `json:"approvalId"`
	}
	if err := json.Unmarshal([]byte(trimmed), &payload); err != nil {
		return "", false
	}
	if !strings.EqualFold(strings.TrimSpace(payload.Status), "awaiting_approval") {
		return "", false
	}
	id := strings.TrimSpace(payload.ApprovalID)
	if id == "" {
		id = strings.TrimSpace(payload.CamelID)
	}
	if id == "" {
		return "", false
	}
	return id, true
}

func appendAwaitingApprovalGuidance(text string) string {
	if strings.Contains(text, "[Approval decided — resume task]") {
		return text
	}
	return text + mcpAwaitingApprovalGuidance
}

func formatSameTurnWaitApprovalShortCircuit(approvalID string) string {
	payload, _ := json.Marshal(map[string]any{
		"status":      "awaiting_approval",
		"approval_id": approvalID,
		"next":        "This approval card was just created in the current turn and is waiting for the user's decision. Do NOT call morph_wait_approval again in this turn. End your turn now and tell the user the approval card is ready; only call morph_wait_approval after receiving `[Approval decided — resume task]`.",
	})
	return string(payload)
}

func (c *HTTPMCPClient) ensureSession(ctx context.Context) error {
	c.mu.Lock()
	hasSID := c.sessionID != ""
	c.mu.Unlock()
	if hasSID {
		return nil
	}
	_, err := c.rpc(ctx, "initialize", map[string]any{
		"protocolVersion": "2024-11-05",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "morphcode", "version": "0.3.0"},
	})
	return err
}

func cloneHeaderMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func fetchHTTPMCPDiscovery(ctx context.Context, name string, sc MCPServerConfig, key string) (*HTTPMCPClient, []discoveredMCPTool, bool) {
	discCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	cl := &HTTPMCPClient{Name: name, URL: sc.URL, Headers: sc.Headers, Client: sharedMCPDiscoverClient}
	// Fast path for stateless Streamable HTTP MCP gateways (morph-plugins, morph-web, morph-code):
	// skip the extra initialize round-trip and fall back to initialize -> tools/list only if rejected.
	resRaw, err := cl.rpc(discCtx, "tools/list", map[string]any{})
	stateful := false
	if err != nil {
		_, _ = cl.rpc(discCtx, "initialize", map[string]any{
			"protocolVersion": "2024-11-05",
			"capabilities":    map[string]any{},
			"clientInfo":      map[string]any{"name": "morphcode", "version": "0.3.0"},
		})
		resRaw, err = cl.rpc(discCtx, "tools/list", map[string]any{})
		if err != nil {
			return nil, nil, false
		}
		stateful = true
	}
	cl.mu.Lock()
	if cl.sessionID != "" {
		stateful = true
	}
	cl.mu.Unlock()

	var listed struct {
		Tools []discoveredMCPTool `json:"tools"`
	}
	if json.Unmarshal(resRaw, &listed) != nil || len(listed.Tools) == 0 {
		return nil, nil, false
	}
	sortedTools := sortDiscoveredHTTPMCPTools(listed.Tools)
	cl.Client = sharedMCPCallClient
	mcpDiscoveryCacheMu.Lock()
	if len(mcpDiscoveryCache) > 64 {
		clear(mcpDiscoveryCache)
	}
	mcpDiscoveryCache[key] = cachedMCPDiscovery{
		tools:     sortedTools,
		stateful:  stateful,
		expiresAt: time.Now().Add(mcpDiscoveryCacheTTL),
	}
	mcpDiscoveryCacheMu.Unlock()
	return cl, sortedTools, stateful
}

func triggerBackgroundMCPDiscoveryRefresh(name string, sc MCPServerConfig, key string) {
	mcpDiscoveryCacheMu.Lock()
	if mcpDiscoveryRefreshing[key] {
		mcpDiscoveryCacheMu.Unlock()
		return
	}
	mcpDiscoveryRefreshing[key] = true
	mcpDiscoveryCacheMu.Unlock()

	// Copy headers so the background goroutine never races with caller mutations.
	bgCfg := MCPServerConfig{
		URL:      sc.URL,
		CacheTag: sc.CacheTag,
		Headers:  cloneHeaderMap(sc.Headers),
	}
	go func() {
		defer func() {
			mcpDiscoveryCacheMu.Lock()
			delete(mcpDiscoveryRefreshing, key)
			mcpDiscoveryCacheMu.Unlock()
		}()
		fetchHTTPMCPDiscovery(context.Background(), name, bgCfg, key)
	}()
}

// DiscoverHTTPMCPServers connects to an in-memory map of HTTP MCP servers in parallel without mutating any
// ToolRegistry, so callers can run HTTP and Stdio MCP discovery concurrently before registering tools.
// Discovered tool schemas are cached fresh for 5 minutes and served stale-while-revalidate for an
// additional 25 minutes (refreshing asynchronously in the background) so turn-start TTFT never stalls
// on periodic schema expiration. Every turn receives a fresh HTTPMCPClient with that turn's exact headers.
func DiscoverHTTPMCPServers(ctx context.Context, servers map[string]MCPServerConfig, restrictedNetwork bool) []DiscoveredHTTPMCP {
	if len(servers) == 0 {
		return nil
	}

	var wg sync.WaitGroup
	var mu sync.Mutex
	var results []DiscoveredHTTPMCP
	now := time.Now()

	for serverName, srv := range servers {
		if strings.TrimSpace(srv.URL) == "" {
			continue
		}
		if restrictedNetwork && (serverName == "morph-web" || serverName == "morph-code" || strings.Contains(strings.ToLower(serverName), "web") || serverName == "browser") {
			continue
		}
		cacheKey := mcpDiscoveryCacheKey(serverName, srv)
		mcpDiscoveryCacheMu.RLock()
		cached, hit := mcpDiscoveryCache[cacheKey]
		mcpDiscoveryCacheMu.RUnlock()
		if hit && len(cached.tools) > 0 {
			if now.Before(cached.expiresAt) {
				// Fresh hit: bind a fresh client with this turn's exact headers.
				cl := &HTTPMCPClient{Name: serverName, URL: srv.URL, Headers: srv.Headers, Client: sharedMCPCallClient}
				mu.Lock()
				results = append(results, DiscoveredHTTPMCP{client: cl, tools: cached.tools, stateful: cached.stateful})
				mu.Unlock()
				continue
			}
			if now.Before(cached.expiresAt.Add(mcpDiscoveryStaleWindow)) {
				// Stale-while-revalidate hit: return immediately and refresh asynchronously in background.
				triggerBackgroundMCPDiscoveryRefresh(serverName, srv, cacheKey)
				cl := &HTTPMCPClient{Name: serverName, URL: srv.URL, Headers: srv.Headers, Client: sharedMCPCallClient}
				mu.Lock()
				results = append(results, DiscoveredHTTPMCP{client: cl, tools: cached.tools, stateful: cached.stateful})
				mu.Unlock()
				continue
			}
		}

		wg.Add(1)
		go func(name string, sc MCPServerConfig, key string) {
			defer wg.Done()
			cl, tools, stateful := fetchHTTPMCPDiscovery(ctx, name, sc, key)
			if cl == nil || len(tools) == 0 {
				return
			}
			mu.Lock()
			results = append(results, DiscoveredHTTPMCP{client: cl, tools: tools, stateful: stateful})
			mu.Unlock()
		}(serverName, srv, cacheKey)
	}
	wg.Wait()
	return sortDiscoveredHTTPMCP(results)
}

// RegisterHTTPMCPTools registers previously discovered HTTP MCP tools into r in deterministic order
// without mutating caller slices.
func RegisterHTTPMCPTools(r *ToolRegistry, results []DiscoveredHTTPMCP) {
	sorted := sortDiscoveredHTTPMCP(results)
	turnApprovals := newMCPTurnApprovalState()
	schemaCache := defaultPluginSchemaCache
	now := time.Now()
	for _, d := range sorted {
		srvName := d.client.Name
		client := d.client
		stateful := d.stateful
		schemaScope := pluginSchemaCacheScope(client)
		for _, t := range d.tools {
			if t.Name == "" {
				continue
			}
			fullName := formatMCPToolName(srvName, t.Name)
			toolName := t.Name
			desc := strings.TrimSpace(t.Description)
			if desc == "" {
				desc = fmt.Sprintf("MCP tool %s from %s", toolName, srvName)
			}
			schema := t.InputSchema
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			if srvName == MorphPluginsServerName && toolName != "morph_plugin_search" && toolName != "morph_plugin_call" && t.InputSchema != nil {
				if parsed, ok := parsePluginToolSchema(toolName, desc, t.InputSchema, now); ok &&
					(len(parsed.required) > 0 || len(parsed.properties) > 0 || parsed.additionalProperties != nil) {
					schemaCache.putIfMissing(schemaScope, parsed, now)
				}
			}
			kind := classifyMCPToolKind(srvName, toolName)
			readOnly := resolveMCPToolReadOnly(srvName, toolName, t.Annotations)

			r.Register(ToolDef{
				Name:        fullName,
				Description: desc,
				Parameters:  schema,
				ReadOnly:    readOnly,
				Mutating:    !readOnly,
				Kind:        kind,
			}, func(callCtx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
				var parsedArgs map[string]any
				if len(rawArgs) > 0 {
					_ = json.Unmarshal(rawArgs, &parsedArgs)
				}
				if parsedArgs == nil {
					parsedArgs = map[string]any{}
				}
				if srvName == MorphPluginsServerName && toolName == "morph_plugin_call" {
					normalizeMorphPluginCallArgs(parsedArgs)
				}
				if waitID, ok := extractWaitApprovalID(toolName, parsedArgs); ok && turnApprovals.isPending(waitID) {
					return toolOK(formatSameTurnWaitApprovalShortCircuit(waitID))
				}
				if srvName == MorphPluginsServerName && toolName == "morph_plugin_call" {
					if errMsg := validateMorphPluginCallArgs(schemaCache, schemaScope, parsedArgs, time.Now()); errMsg != "" {
						return toolErr("%s", errMsg)
					}
				}
				if srvName == MorphPluginsServerName {
					if err := resolvePluginAttachmentPaths(toolName, parsedArgs, env.WorkspacePath); err != nil {
						return toolErr("MCP %s.%s: %v", srvName, toolName, err)
					}
				}
				if stateful {
					_ = client.ensureSession(callCtx)
				}
				resRaw, err := client.rpc(callCtx, "tools/call", map[string]any{
					"name":      toolName,
					"arguments": parsedArgs,
				})
				if err != nil && !stateful && (strings.Contains(err.Error(), "HTTP 400") || strings.Contains(err.Error(), "HTTP 404")) {
					if client.ensureSession(callCtx) == nil {
						resRaw, err = client.rpc(callCtx, "tools/call", map[string]any{
							"name":      toolName,
							"arguments": parsedArgs,
						})
					}
				}
				if err != nil {
					return toolErr("MCP %s.%s failed: %v", srvName, toolName, err)
				}
				var callRes struct {
					IsError bool `json:"isError"`
					Content []struct {
						Type     string `json:"type"`
						Text     string `json:"text"`
						Data     string `json:"data"`
						MimeType string `json:"mimeType"`
					} `json:"content"`
				}
				if err := json.Unmarshal(resRaw, &callRes); err != nil {
					return toolOK(capMCPToolText(srvName, toolName, string(resRaw)))
				}
				var blocks []ContentBlock
				for _, item := range callRes.Content {
					switch item.Type {
					case "image":
						if item.Data != "" {
							blocks = append(blocks, ContentBlock{Type: BlockImage, MimeType: item.MimeType, Data: item.Data})
						}
					default:
						if item.Text != "" {
							text := item.Text
							if srvName == MorphPluginsServerName {
								text, _ = MaterializePluginAttachmentDownloadsInRoots(text, env.WorkspacePath, "", nil)
								if !callRes.IsError && toolName == "morph_plugin_search" {
									text, _ = compactAndCachePluginSearchResult(schemaCache, schemaScope, text, time.Now())
								}
							}
							if !callRes.IsError {
								if approvalID, ok := extractAwaitingApprovalID(text); ok {
									turnApprovals.recordPending(approvalID)
									text = appendAwaitingApprovalGuidance(text)
								}
							}
							blocks = append(blocks, ContentBlock{Type: BlockText, Text: text})
						}
					}
				}
				if len(blocks) == 0 {
					blocks = []ContentBlock{{Type: BlockText, Text: string(resRaw)}}
				}
				blocks = capMCPContentBlocks(srvName, toolName, blocks)
				return ToolOutput{Blocks: blocks, IsError: callRes.IsError}
			})
		}
	}
}

// DiscoverAndRegisterMCPServers connects to an in-memory map of HTTP MCP servers in parallel
// and registers every discovered tool into r as `mcp__<server>__<tool>`.
func DiscoverAndRegisterMCPServers(ctx context.Context, r *ToolRegistry, servers map[string]MCPServerConfig, restrictedNetwork bool) {
	RegisterHTTPMCPTools(r, DiscoverHTTPMCPServers(ctx, servers, restrictedNetwork))
}

func classifyMCPToolKind(serverName, toolName string) string {
	lower := strings.ToLower(serverName + "__" + toolName)
	if strings.Contains(lower, "web_search") || strings.Contains(lower, "web_fetch") || strings.Contains(lower, "web_scrape") {
		return model.ToolKindWeb
	}
	if strings.Contains(lower, "browser") || strings.Contains(lower, "preview_") {
		return model.ToolKindBrowser
	}
	return model.ToolKindOther
}

func resolveMCPToolReadOnly(serverName, toolName string, ann *mcpToolAnnotations) bool {
	if serverName == MorphPluginsServerName {
		// The compact dispatcher and approval waiter can invoke writes regardless of their annotations.
		if toolName == "morph_plugin_call" || toolName == "morph_wait_approval" {
			return false
		}
	}
	if ann != nil {
		if ann.DestructiveHint != nil && *ann.DestructiveHint {
			return false
		}
		if ann.ReadOnlyHint != nil {
			return *ann.ReadOnlyHint
		}
	}
	return isReadOnlyMCPTool(serverName, toolName)
}

func splitToolTokens(name string) []string {
	return strings.FieldsFunc(strings.ToLower(strings.TrimSpace(name)), func(r rune) bool {
		return r == '_' || r == '-' || r == '.' || r == ':'
	})
}

func isReadOnlyMCPTool(serverName, toolName string) bool {
	if strings.Contains(strings.ToLower(serverName), "web") {
		return true
	}
	return isStrictlyReadOnlyPluginTarget(toolName)
}

// isStrictlyReadOnlyPluginTarget conservatively checks whether a dynamic morph_plugin_call target
// is safe to run in parallel with other read-only calls (must match a read-only token and contain
// no mutating action tokens).
func isStrictlyReadOnlyPluginTarget(targetName string) bool {
	tokens := splitToolTokens(targetName)
	if len(tokens) == 0 {
		return false
	}
	hasReadToken := false
	for _, tok := range tokens {
		switch tok {
		case "create", "update", "delete", "remove", "send", "post", "write", "edit",
			"merge", "close", "draft", "reply", "comment", "archive", "assign",
			"publish", "deploy", "run", "execute", "trigger", "revoke", "cancel",
			"move", "link", "unlink", "upload", "invite", "save", "upsert", "set",
			"add", "put", "patch", "mutate", "destroy", "rerun":
			return false
		case "get", "list", "read", "search", "fetch", "find", "check", "status", "snapshot", "query", "scrape":
			hasReadToken = true
		}
	}
	return hasReadToken
}
