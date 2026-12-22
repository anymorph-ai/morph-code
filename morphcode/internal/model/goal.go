package model

import (
	"errors"
	"strings"
	"unicode/utf8"
)

// Thread goal statuses. An active goal is restated to the agent in front of every turn; a paused or completed
// goal stays on the thread for reference but no longer steers turns.
const (
	GoalStatusActive    = "active"
	GoalStatusPaused    = "paused"
	GoalStatusCompleted = "completed"
)

// Goal limits.
const (
	GoalTextMaxChars      = 4000
	GoalCriteriaMaxItems  = 20
	GoalCriterionMaxChars = 300
)

var (
	ErrGoalTextEmpty       = errors.New("goal_text_empty")
	ErrGoalTextTooLong     = errors.New("goal_text_too_long")
	ErrGoalTooManyCriteria = errors.New("goal_too_many_criteria")
	ErrGoalCriterionLong   = errors.New("goal_criterion_too_long")
	ErrGoalInvalidStatus   = errors.New("invalid_goal_status")
)

// ThreadGoal is a persistent objective the member set on a thread with /goal. It survives across turns and
// restarts until the member pauses, completes or clears it.
type ThreadGoal struct {
	Text      string   `json:"text"`
	Status    string   `json:"status"`
	Criteria  []string `json:"criteria,omitempty"`
	Iteration int      `json:"iteration"`
	CreatedAt string   `json:"createdAt"`
	UpdatedAt string   `json:"updatedAt"`
}

// ValidGoalStatus reports whether status is a known goal status.
func ValidGoalStatus(status string) bool {
	switch status {
	case GoalStatusActive, GoalStatusPaused, GoalStatusCompleted:
		return true
	}
	return false
}

// NormalizeGoalCriteria trims criteria, drops empty items and enforces the item count and length limits.
func NormalizeGoalCriteria(criteria []string) ([]string, error) {
	var out []string
	for _, c := range criteria {
		c = strings.TrimSpace(c)
		if c == "" {
			continue
		}
		if utf8.RuneCountInString(c) > GoalCriterionMaxChars {
			return nil, ErrGoalCriterionLong
		}
		out = append(out, c)
	}
	if len(out) > GoalCriteriaMaxItems {
		return nil, ErrGoalTooManyCriteria
	}
	return out, nil
}

// NormalizeGoalText trims text and enforces the non-empty and length limits.
func NormalizeGoalText(text string) (string, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return "", ErrGoalTextEmpty
	}
	if utf8.RuneCountInString(text) > GoalTextMaxChars {
		return "", ErrGoalTextTooLong
	}
	return text, nil
}

// ValidateAndNormalizeGoal trims and validates a goal's text, criteria and status. An empty status means active.
func ValidateAndNormalizeGoal(text string, criteria []string, status string) (string, []string, string, error) {
	t, err := NormalizeGoalText(text)
	if err != nil {
		return "", nil, "", err
	}
	c, err := NormalizeGoalCriteria(criteria)
	if err != nil {
		return "", nil, "", err
	}
	st := strings.ToLower(strings.TrimSpace(status))
	if st == "" {
		st = GoalStatusActive
	}
	if !ValidGoalStatus(st) {
		return "", nil, "", ErrGoalInvalidStatus
	}
	return t, c, st, nil
}

// ParseGoalSlashCommand recognizes a leading /goal command (case-insensitive). It returns the action
// ("set", "status", "pause", "resume", "done" or "clear") and, for "set", the goal text.
// "/goal" alone is "status"; "/goal complete" is "done".
func ParseGoalSlashCommand(prompt string) (action string, arg string, ok bool) {
	p := strings.TrimSpace(prompt)
	if len(p) < 5 || !strings.EqualFold(p[:5], "/goal") {
		return "", "", false
	}
	rest := p[5:]
	if rest != "" {
		r, _ := utf8.DecodeRuneInString(rest)
		if r != ' ' && r != '\t' && r != '\n' && r != '\r' {
			return "", "", false
		}
	}
	rest = strings.TrimSpace(rest)
	if rest == "" {
		return "status", "", true
	}
	word := strings.ToLower(rest)
	switch word {
	case "status":
		return "status", "", true
	case "pause":
		return "pause", "", true
	case "resume":
		return "resume", "", true
	case "done", "complete":
		return "done", "", true
	case "clear":
		return "clear", "", true
	}
	return "set", rest, true
}
