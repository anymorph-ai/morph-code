package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var (
	// ErrPrefixApprovalBlock rejects a prefix rule for an action that must be confirmed every time.
	ErrPrefixApprovalBlock = errors.New("sensitive action does not allow prefix approval")
	// ErrInvalidApprovalRule rejects a prefix rule that is empty or chains shell commands.
	ErrInvalidApprovalRule = errors.New("invalid approval rule prefix")
)

// approvalRulesFile holds members' saved command-prefix allowlist rules next to the state file.
const approvalRulesFile = "approval-rules.json"

// ruleShellMetaChars chain, substitute or redirect shell commands. A prefix rule never covers a command whose
// part after the prefix holds one, so "npm test" never allows "npm test; rm -rf /".
const ruleShellMetaChars = ";&|`$()<>\n\r"

// approvalRuleSet is one store's rules. It keeps its own lock and file, so rules never wait on the state file.
type approvalRuleSet struct {
	mu     sync.RWMutex
	path   string
	loaded bool
	rules  []model.ApprovalRule
}

// ruleSets maps each Store to its rule set; Store itself keeps only the workspace state.
var ruleSets sync.Map // *Store -> *approvalRuleSet

func (s *Store) approvalRules() *approvalRuleSet {
	if set, ok := ruleSets.Load(s); ok {
		return set.(*approvalRuleSet)
	}
	path := ""
	if s.filePath != "" {
		path = filepath.Join(filepath.Dir(s.filePath), approvalRulesFile)
	}
	set, _ := ruleSets.LoadOrStore(s, &approvalRuleSet{path: path})
	return set.(*approvalRuleSet)
}

// loadLocked reads the rules file once. A missing file is an empty list.
func (set *approvalRuleSet) loadLocked() {
	if set.loaded {
		return
	}
	set.loaded = true
	if set.path == "" {
		return
	}
	data, err := os.ReadFile(set.path)
	if err != nil || len(data) == 0 {
		return
	}
	var rules []model.ApprovalRule
	if json.Unmarshal(data, &rules) == nil {
		set.rules = rules
	}
}

func (set *approvalRuleSet) saveLocked() error {
	if set.path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(set.path), 0o700); err != nil {
		return err
	}
	rules := set.rules
	if rules == nil {
		rules = []model.ApprovalRule{}
	}
	data, err := json.Marshal(rules)
	if err != nil {
		return err
	}
	return writeFileAtomic(set.path, data)
}

// NormalizeRulePrefix is a command prefix with single spaces, as rules store and match it.
func NormalizeRulePrefix(prefix string) string {
	return strings.Join(strings.Fields(prefix), " ")
}

// ValidateApprovalRule reports why a rule cannot be saved: a sensitive action, or a prefix that is empty or
// chains shell commands.
func ValidateApprovalRule(rule model.ApprovalRule) error {
	if !model.AllowsPrefixApproval(rule.ActionKind) {
		return fmt.Errorf("%w: %s", ErrPrefixApprovalBlock, rule.ActionKind)
	}
	prefix := NormalizeRulePrefix(rule.Prefix)
	if prefix == "" {
		return fmt.Errorf("%w: empty prefix", ErrInvalidApprovalRule)
	}
	if strings.ContainsAny(prefix, ruleShellMetaChars) {
		return fmt.Errorf("%w: prefix contains shell control characters", ErrInvalidApprovalRule)
	}
	return nil
}

// ListApprovalRules returns the member's rules, newest first.
func (s *Store) ListApprovalRules(memberID string) []model.ApprovalRule {
	set := s.approvalRules()
	set.mu.Lock()
	set.loadLocked()
	out := make([]model.ApprovalRule, 0, len(set.rules))
	for _, r := range set.rules {
		if memberID == "" || r.MemberID == memberID {
			out = append(out, r)
		}
	}
	set.mu.Unlock()
	sort.SliceStable(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
	return out
}

// CreateApprovalRule saves a rule. The same member, project, action and prefix is saved once; saving it again
// returns the existing rule.
func (s *Store) CreateApprovalRule(rule model.ApprovalRule) (model.ApprovalRule, error) {
	if err := ValidateApprovalRule(rule); err != nil {
		return model.ApprovalRule{}, err
	}
	rule.Prefix = NormalizeRulePrefix(rule.Prefix)
	set := s.approvalRules()
	set.mu.Lock()
	defer set.mu.Unlock()
	set.loadLocked()
	for _, existing := range set.rules {
		if existing.MemberID == rule.MemberID && existing.ProjectID == rule.ProjectID &&
			existing.ActionKind == rule.ActionKind && existing.Prefix == rule.Prefix {
			return existing, nil
		}
	}
	if rule.ID == "" {
		rule.ID = nextID("crule")
	}
	if rule.CreatedAt == "" {
		rule.CreatedAt = nowISO()
	}
	set.rules = append(set.rules, rule)
	if err := set.saveLocked(); err != nil {
		set.rules = set.rules[:len(set.rules)-1]
		return model.ApprovalRule{}, err
	}
	return rule, nil
}

// DeleteApprovalRule removes one of the member's rules.
func (s *Store) DeleteApprovalRule(memberID, id string) error {
	set := s.approvalRules()
	set.mu.Lock()
	defer set.mu.Unlock()
	set.loadLocked()
	for i, r := range set.rules {
		if r.ID != id || (memberID != "" && r.MemberID != memberID) {
			continue
		}
		kept := append(append([]model.ApprovalRule(nil), set.rules[:i]...), set.rules[i+1:]...)
		prev := set.rules
		set.rules = kept
		if err := set.saveLocked(); err != nil {
			set.rules = prev
			return err
		}
		return nil
	}
	return ErrNotFound
}

// MatchesApprovalRule reports whether one of the member's rules allows a command in the project. A rule covers
// its project (or every project when it names none) and its action kind (or every non-sensitive kind when it
// names none). A sensitive action never matches.
func (s *Store) MatchesApprovalRule(memberID, projectID, actionKind, commandPreview string) bool {
	if !model.AllowsPrefixApproval(actionKind) {
		return false
	}
	command := NormalizeRulePrefix(commandPreview)
	if command == "" {
		return false
	}
	set := s.approvalRules()
	set.mu.Lock()
	defer set.mu.Unlock()
	set.loadLocked()
	for _, r := range set.rules {
		if r.MemberID != memberID {
			continue
		}
		if r.ProjectID != "" && r.ProjectID != projectID {
			continue
		}
		if r.ActionKind != "" && r.ActionKind != actionKind {
			continue
		}
		if CommandMatchesPrefix(r.Prefix, command) {
			return true
		}
	}
	return false
}

// CommandMatchesPrefix reports whether a command is the prefix itself, or the prefix followed by arguments on a
// token boundary with no shell control characters: "npm test" matches "npm test --watch" but neither "npm test2"
// nor "npm test; rm -rf /".
func CommandMatchesPrefix(prefix, command string) bool {
	prefix = NormalizeRulePrefix(prefix)
	command = NormalizeRulePrefix(command)
	if prefix == "" || command == "" || strings.ContainsAny(prefix, ruleShellMetaChars) {
		return false
	}
	if command == prefix {
		return true
	}
	if !strings.HasPrefix(command, prefix+" ") {
		return false
	}
	return !strings.ContainsAny(command[len(prefix):], ruleShellMetaChars)
}

// DecideApprovalWithReason decides an approval like DecideApproval and keeps the member's reason, such as the
// feedback on a denial, which the waiting agent then reads.
func (s *Store) DecideApprovalWithReason(id string, decision model.ApprovalDecision, decidedBy, reason string) (model.Approval, error) {
	if decision == model.ApprovalAllowPrefix {
		s.mu.RLock()
		a, ok := s.state.Approvals[id]
		kind := ""
		if ok {
			kind = a.ActionKind
		}
		s.mu.RUnlock()
		if !ok {
			return model.Approval{}, ErrNotFound
		}
		if !model.AllowsPrefixApproval(kind) {
			return model.Approval{}, fmt.Errorf("%w: %s", ErrPrefixApprovalBlock, kind)
		}
	}
	decided, err := s.DecideApproval(id, decision, decidedBy)
	if err != nil {
		return decided, err
	}
	reason = strings.TrimSpace(reason)
	if reason == "" {
		return decided, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if a, ok := s.state.Approvals[id]; ok {
		a.DecisionReason = reason
		decided = *a
		if err := s.upsertApprovalDirect(decided); err != nil {
			return model.Approval{}, err
		}
		s.signalChangedLocked()
	}
	return decided, nil
}
