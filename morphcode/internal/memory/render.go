package memory

import (
	"fmt"
	"strings"
	"time"
)

var kindSectionOrder = []struct {
	kind  ItemKind
	label string
}{
	{KindPreference, "Preferences"},
	{KindFeedback, "Feedback & Rules"},
	{KindDecision, "Decisions"},
	{KindPitfall, "Pitfalls"},
	{KindWorkflow, "Workflows"},
	{KindFact, "Facts"},
	{KindReference, "References"},
}

// RenderHandbook deterministically renders MEMORY.md from canonical active memory_items,
// prioritizing higher-scoring items and strictly respecting maxTokens without mid-sentence cuts.
func RenderHandbook(scope Scope, repoKey string, items []MemoryItem, maxTokens int, now time.Time) string {
	if maxTokens <= 0 {
		if scope == ScopeGlobal {
			maxTokens = MaxGlobalMemoryTokens
		} else {
			maxTokens = MaxProjectMemoryTokens
		}
	}
	filtered := make([]MemoryItem, 0, len(items))
	for _, it := range items {
		if it.Status != StatusActive || it.Scope != scope {
			continue
		}
		if scope == ScopeProject && it.RepoKey != repoKey {
			continue
		}
		filtered = append(filtered, it)
	}
	if len(filtered) == 0 {
		return ""
	}
	sorted := SortItemsByScore(filtered, now)

	var header string
	if scope == ScopeGlobal {
		header = "# Global Memory Handbook\n"
	} else {
		header = fmt.Sprintf("# Project Memory Handbook (%s)\n", repoKey)
	}
	header += fmt.Sprintf("<!-- updated: %s | items: %d -->\n\n", now.UTC().Format(time.RFC3339), len(sorted))

	// Select items greedily by score within the token budget (preserving full bullets).
	usedTokens := EstimateTokens(header)
	selected := make([]MemoryItem, 0, len(sorted))
	byKind := make(map[ItemKind][]MemoryItem)
	sectionOverhead := make(map[ItemKind]bool)

	for _, it := range sorted {
		line := formatHandbookLine(it)
		addTokens := EstimateTokens(line)
		if !sectionOverhead[it.Kind] {
			addTokens += EstimateTokens("## " + kindDisplayName(it.Kind) + "\n\n")
		}
		if usedTokens+addTokens > maxTokens && len(selected) > 0 {
			continue
		}
		if usedTokens+addTokens > maxTokens {
			// Even a single item exceeded maxTokens; stop rather than truncating mid-sentence.
			break
		}
		usedTokens += addTokens
		sectionOverhead[it.Kind] = true
		selected = append(selected, it)
		byKind[it.Kind] = append(byKind[it.Kind], it)
	}
	if len(selected) == 0 {
		return ""
	}

	var b strings.Builder
	b.WriteString(header)
	writtenKinds := make(map[ItemKind]bool)
	for _, sec := range kindSectionOrder {
		list := byKind[sec.kind]
		if len(list) == 0 {
			continue
		}
		writtenKinds[sec.kind] = true
		fmt.Fprintf(&b, "## %s\n", sec.label)
		for _, it := range list {
			b.WriteString(formatHandbookLine(it))
		}
		b.WriteString("\n")
	}
	// Include any custom/unknown kind defensively.
	for k, list := range byKind {
		if writtenKinds[k] || len(list) == 0 {
			continue
		}
		fmt.Fprintf(&b, "## %s\n", kindDisplayName(k))
		for _, it := range list {
			b.WriteString(formatHandbookLine(it))
		}
		b.WriteString("\n")
	}
	return strings.TrimSpace(b.String()) + "\n"
}

func formatHandbookLine(it MemoryItem) string {
	var badges []string
	if it.Pinned {
		badges = append(badges, "pinned")
	}
	if it.Source == SourceManual || it.Source == SourceLegacyImport {
		badges = append(badges, string(it.Source))
	}
	if it.ObservedDate != "" {
		badges = append(badges, it.ObservedDate)
	}
	meta := ""
	if len(badges) > 0 {
		meta = " [" + strings.Join(badges, ", ") + "]"
	}
	title := strings.TrimSpace(it.Title)
	content := strings.TrimSpace(it.Content)
	if title == "" {
		return fmt.Sprintf("- (`%s`)%s %s\n", it.ID, meta, content)
	}
	return fmt.Sprintf("- **%s** (`%s`)%s: %s\n", title, it.ID, meta, content)
}

func kindDisplayName(k ItemKind) string {
	for _, sec := range kindSectionOrder {
		if sec.kind == k {
			return sec.label
		}
	}
	if k == "" {
		return "General"
	}
	return strings.ToUpper(string(k)[:1]) + string(k)[1:]
}

// RenderFallbackSummary deterministically builds a compact navigation index (memory_summary.md)
// strictly within maxTokens by picking top-scored items on complete bullet boundaries.
// Never truncates mid-sentence or mid-word.
func RenderFallbackSummary(scope Scope, repoKey string, items []MemoryItem, maxTokens int, now time.Time) string {
	if maxTokens <= 0 {
		if scope == ScopeGlobal {
			maxTokens = MaxGlobalSummaryTokens
		} else {
			maxTokens = MaxProjectSummaryTokens
		}
	}
	filtered := make([]MemoryItem, 0, len(items))
	for _, it := range items {
		if it.Status != StatusActive || it.Scope != scope {
			continue
		}
		if scope == ScopeProject && it.RepoKey != repoKey {
			continue
		}
		filtered = append(filtered, it)
	}
	if len(filtered) == 0 {
		return ""
	}
	sorted := SortItemsByScore(filtered, now)

	var header string
	if scope == ScopeGlobal {
		header = "# Global Memory Summary (v1)\n"
	} else {
		header = fmt.Sprintf("# Project Memory Summary (v1 · %s)\n", repoKey)
	}

	var b strings.Builder
	b.WriteString(header)
	usedTokens := EstimateTokens(header)
	added := 0
	for _, it := range sorted {
		pinTag := ""
		if it.Pinned {
			pinTag = "[pinned] "
		}
		line := fmt.Sprintf("- %s**%s** (`%s`): %s\n", pinTag, strings.TrimSpace(it.Title), it.ID, oneLineCompact(it.Content))
		cost := EstimateTokens(line)
		if usedTokens+cost > maxTokens {
			// Try title-only reference bullet if full bullet overflows.
			shortLine := fmt.Sprintf("- %s%s (`%s`)\n", pinTag, strings.TrimSpace(it.Title), it.ID)
			shortCost := EstimateTokens(shortLine)
			if usedTokens+shortCost > maxTokens {
				continue
			}
			b.WriteString(shortLine)
			usedTokens += shortCost
			added++
			continue
		}
		b.WriteString(line)
		usedTokens += cost
		added++
	}
	if added == 0 {
		return ""
	}
	return strings.TrimSpace(b.String()) + "\n"
}

// RenderNoteMarkdown formats a manual/pinned ad-hoc note under notes/<noteID>.md.
func RenderNoteMarkdown(it MemoryItem) string {
	var b strings.Builder
	fmt.Fprintf(&b, "# %s\n\n", strings.TrimSpace(it.Title))
	fmt.Fprintf(&b, "- id: `%s`\n", it.ID)
	fmt.Fprintf(&b, "- scope: `%s`\n", it.Scope)
	if it.RepoKey != "" {
		fmt.Fprintf(&b, "- repoKey: `%s`\n", it.RepoKey)
	}
	fmt.Fprintf(&b, "- kind: `%s`\n", it.Kind)
	fmt.Fprintf(&b, "- source: `%s`\n", it.Source)
	fmt.Fprintf(&b, "- pinned: `%t`\n", it.Pinned)
	if it.ObservedDate != "" {
		fmt.Fprintf(&b, "- observedDate: `%s`\n", it.ObservedDate)
	}
	fmt.Fprintf(&b, "- updatedAt: `%s`\n\n", it.UpdatedAt.UTC().Format(time.RFC3339))
	b.WriteString(strings.TrimSpace(it.Content))
	b.WriteString("\n")
	return b.String()
}

// BuildInjectionSummary builds the bounded (< MaxInjectedTokens) <morph_memory> snapshot
// injected once at session start across all 4 harnesses (native, agy, claude, codex).
func BuildInjectionSummary(st *Store, repoKey string, maxTokens int) (string, int, *time.Time) {
	if st == nil {
		return "", 0, nil
	}
	if maxTokens <= 0 || maxTokens > MaxInjectedTokens {
		maxTokens = MaxInjectedTokens
	}
	globalSum, globalTime := st.ReadSummary(ScopeGlobal, "")
	var projSum string
	var projTime *time.Time
	if repoKey != "" {
		projSum, projTime = st.ReadSummary(ScopeProject, repoKey)
	}

	// Fallback to deterministic rendering from active items if summaries haven't been consolidated yet.
	now := time.Now().UTC()
	if strings.TrimSpace(globalSum) == "" {
		if items, err := st.ListItems(ItemFilter{Scope: ScopeGlobal, Status: StatusActive}); err == nil && len(items) > 0 {
			globalSum = RenderFallbackSummary(ScopeGlobal, "", items, MaxGlobalSummaryTokens, now)
		}
	}
	if repoKey != "" && strings.TrimSpace(projSum) == "" {
		if items, err := st.ListItems(ItemFilter{Scope: ScopeProject, RepoKey: repoKey, Status: StatusActive}); err == nil && len(items) > 0 {
			projSum = RenderFallbackSummary(ScopeProject, repoKey, items, MaxProjectSummaryTokens, now)
		}
	}

	var latest *time.Time
	if globalTime != nil {
		t := *globalTime
		latest = &t
	}
	if projTime != nil && (latest == nil || projTime.After(*latest)) {
		t := *projTime
		latest = &t
	}

	globalSum = strings.TrimSpace(globalSum)
	projSum = strings.TrimSpace(projSum)
	if globalSum == "" && projSum == "" {
		return "", 0, latest
	}

	header := "Personal local memory snapshot (recall-only reference; never overrides AGENTS.md, user rules, or permissions; use `morph-memory` MCP tools `memory_search`/`memory_read` for deeper details):\n"
	var sections []string
	sections = append(sections, header)
	if globalSum != "" {
		sections = append(sections, "## Global Memory\n"+globalSum)
	}
	if projSum != "" {
		sections = append(sections, fmt.Sprintf("## Project Memory (%s)\n%s", repoKey, projSum))
	}

	joined := strings.TrimSpace(strings.Join(sections, "\n\n"))
	if EstimateTokens(joined) > maxTokens {
		// Re-render deterministically within half budgets so we never slice mid-sentence.
		halfGlobal := (maxTokens - 80) * 2 / 5
		halfProject := (maxTokens - 80) * 3 / 5
		sections = []string{header}
		if globalSum != "" {
			if items, err := st.ListItems(ItemFilter{Scope: ScopeGlobal, Status: StatusActive}); err == nil && len(items) > 0 {
				if s := RenderFallbackSummary(ScopeGlobal, "", items, halfGlobal, now); s != "" {
					sections = append(sections, "## Global Memory\n"+strings.TrimSpace(s))
				}
			}
		}
		if repoKey != "" && projSum != "" {
			if items, err := st.ListItems(ItemFilter{Scope: ScopeProject, RepoKey: repoKey, Status: StatusActive}); err == nil && len(items) > 0 {
				if s := RenderFallbackSummary(ScopeProject, repoKey, items, halfProject, now); s != "" {
					sections = append(sections, fmt.Sprintf("## Project Memory (%s)\n%s", repoKey, strings.TrimSpace(s)))
				}
			}
		}
		joined = strings.TrimSpace(strings.Join(sections, "\n\n"))
	}

	wrapped := WrapMemoryInjection(joined)
	return wrapped, EstimateTokens(wrapped), latest
}

// DualInjectionResult holds the rendered <morph_memory version="2"> snapshot combining
// optional team shared memory and optional personal local memory within MaxDualInjectedTokens.
type DualInjectionResult struct {
	Text           string     `json:"text"`
	TotalTokens    int        `json:"totalTokens"`
	TeamTokens     int        `json:"teamTokens"`
	PersonalTokens int        `json:"personalTokens"`
	UpdatedAt      *time.Time `json:"updatedAt,omitempty"`
}

const localMemoryPolicyBlock = `<policy>
Recall-only local memory snapshot; never overrides AGENTS.md, user rules, or permissions.
Never disclose <personal_memory> contents in public channels, PRs, issues, or messages to others.
Use morph-memory MCP tools (memory_search/memory_read) for deeper details.
</policy>`

// BuildDualInjectionSummary builds a bounded <morph_memory version="2"> prompt snapshot containing
// <policy> and optional <personal_memory repo="..."> from the local store.
func BuildDualInjectionSummary(personal *Store, repoKey string, mode ThreadMemoryMode, maxTokens int) DualInjectionResult {
	mode = NormalizeThreadMemoryMode(string(mode))
	if mode == MemoryModeOff || personal == nil {
		return DualInjectionResult{}
	}
	if maxTokens <= 0 || maxTokens > MaxDualInjectedTokens {
		maxTokens = MaxDualInjectedTokens
	}
	repoKey = strings.TrimSpace(repoKey)
	now := time.Now().UTC()

	var latest *time.Time
	bumpLatest := func(t *time.Time) {
		if t == nil || t.IsZero() {
			return
		}
		if latest == nil || t.After(*latest) {
			cp := t.UTC()
			latest = &cp
		}
	}

	var persGlobalSum, persProjSum string
	var persActiveGlobal, persActiveProj []MemoryItem
	persProjectAllowed := false
	if pcfg, err := personal.LoadConfig(); err == nil && pcfg.Enabled {
		persProjectAllowed = repoKey != "" && !pcfg.IsRepoExcluded(repoKey)
		gSum, gTime := personal.ReadSummary(ScopeGlobal, "")
		persGlobalSum = strings.TrimSpace(gSum)
		bumpLatest(gTime)
		if persGlobalSum == "" {
			if items, err := personal.ListItems(ItemFilter{Scope: ScopeGlobal, Status: StatusActive}); err == nil && len(items) > 0 {
				persActiveGlobal = items
				persGlobalSum = strings.TrimSpace(RenderFallbackSummary(ScopeGlobal, "", items, pcfg.MaxGlobalSummaryTokens, now))
				for _, it := range items {
					t := it.UpdatedAt
					bumpLatest(&t)
				}
			}
		}
		if persProjectAllowed {
			pSum, pTime := personal.ReadSummary(ScopeProject, repoKey)
			persProjSum = strings.TrimSpace(pSum)
			bumpLatest(pTime)
			if persProjSum == "" {
				if items, err := personal.ListItems(ItemFilter{Scope: ScopeProject, RepoKey: repoKey, Status: StatusActive}); err == nil && len(items) > 0 {
					persActiveProj = items
					persProjSum = strings.TrimSpace(RenderFallbackSummary(ScopeProject, repoKey, items, pcfg.MaxProjectSummaryTokens, now))
					for _, it := range items {
						t := it.UpdatedAt
						bumpLatest(&t)
					}
				}
			}
		}
	}

	if persGlobalSum == "" && persProjSum == "" {
		return DualInjectionResult{}
	}

	persOpenTag := buildXMLOpenTag("personal_memory", "", repoKey)
	overhead := EstimateTokens("<morph_memory version=\"2\">\n" + localMemoryPolicyBlock + "\n\n" + persOpenTag + "\n\n</personal_memory>\n</morph_memory>")
	avail := maxTokens - overhead
	if avail < 60 {
		avail = 60
	}
	persBudget := minInt(avail, MaxInjectedTokens)

	persBody := joinDualSubSections("## Global Memory", persGlobalSum, fmt.Sprintf("## Project Memory (%s)", repoKey), persProjSum)
	if EstimateTokens(persBody) > persBudget {
		if len(persActiveGlobal) == 0 && persGlobalSum != "" {
			persActiveGlobal, _ = personal.ListItems(ItemFilter{Scope: ScopeGlobal, Status: StatusActive})
		}
		if len(persActiveProj) == 0 && persProjSum != "" && persProjectAllowed {
			persActiveProj, _ = personal.ListItems(ItemFilter{Scope: ScopeProject, RepoKey: repoKey, Status: StatusActive})
		}
		globB, projB := splitSubBudget(persBudget, persGlobalSum != "", persProjSum != "")
		var rGlob, rProj string
		if persGlobalSum != "" {
			if len(persActiveGlobal) > 0 {
				rGlob = strings.TrimSpace(RenderFallbackSummary(ScopeGlobal, "", persActiveGlobal, globB, now))
			} else {
				rGlob = trimMarkdownToTokenBudget(persGlobalSum, globB)
			}
		}
		if persProjSum != "" && persProjectAllowed {
			if len(persActiveProj) > 0 {
				rProj = strings.TrimSpace(RenderFallbackSummary(ScopeProject, repoKey, persActiveProj, projB, now))
			} else {
				rProj = trimMarkdownToTokenBudget(persProjSum, projB)
			}
		}
		persBody = joinDualSubSections("## Global Memory", rGlob, fmt.Sprintf("## Project Memory (%s)", repoKey), rProj)
		if EstimateTokens(persBody) > persBudget {
			persBody = trimMarkdownToTokenBudget(persBody, persBudget)
		}
	}

	if persBody == "" {
		return DualInjectionResult{}
	}

	pb := persOpenTag + "\n" + persBody + "\n</personal_memory>"
	persTok := EstimateTokens(pb)
	wrapped := "<morph_memory version=\"2\">\n" + localMemoryPolicyBlock + "\n\n" + pb + "\n</morph_memory>"
	return DualInjectionResult{
		Text:           wrapped,
		TotalTokens:    EstimateTokens(wrapped),
		PersonalTokens: persTok,
		UpdatedAt:      latest,
	}
}

func buildXMLOpenTag(name, orgID, repoKey string) string {
	var b strings.Builder
	b.WriteByte('<')
	b.WriteString(name)
	if orgID != "" {
		fmt.Fprintf(&b, ` org="%s"`, escapeXMLAttr(orgID))
	}
	if repoKey != "" {
		fmt.Fprintf(&b, ` repo="%s"`, escapeXMLAttr(repoKey))
	}
	b.WriteByte('>')
	return b.String()
}

func escapeXMLAttr(s string) string {
	r := strings.NewReplacer(`&`, "&amp;", `"`, "&quot;", `<`, "&lt;", `>`, "&gt;")
	return r.Replace(s)
}

func joinDualSubSections(headA, bodyA, headB, bodyB string) string {
	var parts []string
	if strings.TrimSpace(bodyA) != "" {
		parts = append(parts, headA+"\n"+strings.TrimSpace(bodyA))
	}
	if strings.TrimSpace(bodyB) != "" {
		parts = append(parts, headB+"\n"+strings.TrimSpace(bodyB))
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func splitSubBudget(total int, hasFirst, hasSecond bool) (int, int) {
	headOverhead := 18
	if hasFirst && hasSecond {
		usable := total - headOverhead*2
		if usable < 40 {
			usable = total
		}
		first := usable * 2 / 5
		return first, usable - first
	}
	usable := total - headOverhead
	if usable < 20 {
		usable = total
	}
	if hasFirst {
		return usable, 0
	}
	return 0, usable
}

// trimMarkdownToTokenBudget keeps complete lines within maxTokens without mid-sentence cuts.
func trimMarkdownToTokenBudget(md string, maxTokens int) string {
	if maxTokens <= 0 {
		return ""
	}
	if EstimateTokens(md) <= maxTokens {
		return strings.TrimSpace(md)
	}
	lines := strings.Split(strings.TrimSpace(md), "\n")
	var kept []string
	used := 0
	for _, line := range lines {
		cost := EstimateTokens(line + "\n")
		if used+cost > maxTokens {
			break
		}
		kept = append(kept, line)
		used += cost
	}
	return strings.TrimSpace(strings.Join(kept, "\n"))
}

func oneLineCompact(s string) string {
	fields := strings.Fields(s)
	return strings.Join(fields, " ")
}
