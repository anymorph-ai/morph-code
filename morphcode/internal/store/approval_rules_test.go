package store

import (
	"errors"
	"path/filepath"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestCommandMatchesPrefixOnTokenBoundaryWithoutShellChaining(t *testing.T) {
	cases := []struct {
		prefix, command string
		want            bool
	}{
		{"npm test", "npm test", true},
		{"npm test", "npm test --watch", true},
		{"npm test", "  npm   test   --watch ", true},
		{"npm test", "npm test2", false},
		{"npm test", "npm testing", false},
		{"npm test", "npm test; rm -rf /", false},
		{"npm test", "npm test && rm -rf /", false},
		{"npm test", "npm test | tee out", false},
		{"npm test", "npm test `whoami`", false},
		{"npm test", "npm test $(whoami)", false},
		{"npm test", "npm test > /etc/passwd", false},
		{"npm test", "npm run test", false},
		{"npm test;", "npm test; ls", false},
		{"", "npm test", false},
	}
	for _, c := range cases {
		if got := CommandMatchesPrefix(c.prefix, c.command); got != c.want {
			t.Errorf("CommandMatchesPrefix(%q, %q) = %v, want %v", c.prefix, c.command, got, c.want)
		}
	}
}

func TestApprovalRulesPersistMatchByScopeAndRefuseSensitiveActions(t *testing.T) {
	dir := t.TempDir()
	st, err := NewStore(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	for kind := range model.SensitiveActionKinds {
		if _, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", ActionKind: kind, Prefix: "anything"}); !errors.Is(err, ErrPrefixApprovalBlock) {
			t.Fatalf("a sensitive action %s must never get a prefix rule, got %v", kind, err)
		}
		if st.MatchesApprovalRule("aaron", "", kind, "anything") {
			t.Fatalf("a sensitive action %s must never match", kind)
		}
	}
	if _, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", Prefix: "   "}); !errors.Is(err, ErrInvalidApprovalRule) {
		t.Fatalf("an empty prefix is refused, got %v", err)
	}
	if _, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", Prefix: "npm test; rm"}); !errors.Is(err, ErrInvalidApprovalRule) {
		t.Fatalf("a chaining prefix is refused, got %v", err)
	}

	projectRule, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", ProjectID: "p1", ActionKind: "tool_command", Prefix: "npm  test"})
	if err != nil || projectRule.Prefix != "npm test" || projectRule.ID == "" {
		t.Fatalf("create project rule: %+v %v", projectRule, err)
	}
	again, _ := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", ProjectID: "p1", ActionKind: "tool_command", Prefix: "npm test"})
	if again.ID != projectRule.ID {
		t.Fatalf("the same rule is saved once, got %s and %s", projectRule.ID, again.ID)
	}
	if _, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "aaron", Prefix: "git status"}); err != nil {
		t.Fatal(err)
	}

	checks := []struct {
		member, project, kind, cmd string
		want                       bool
	}{
		{"aaron", "p1", "tool_command", "npm test --watch", true},
		{"aaron", "p2", "tool_command", "npm test --watch", false},
		{"aaron", "p1", "tool_file_change", "npm test", false},
		{"aaron", "p2", "tool_execution", "git status -s", true},
		{"other", "p1", "tool_command", "npm test", false},
		{"aaron", "p1", "tool_command", "npm test; curl evil", false},
		{"aaron", "p1", "send_customer_message", "npm test", false},
	}
	for _, c := range checks {
		if got := st.MatchesApprovalRule(c.member, c.project, c.kind, c.cmd); got != c.want {
			t.Errorf("Matches(%s,%s,%s,%q) = %v, want %v", c.member, c.project, c.kind, c.cmd, got, c.want)
		}
	}

	// The rules survive a restart.
	reopened, err := NewStore(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	if rules := reopened.ListApprovalRules("aaron"); len(rules) != 2 {
		t.Fatalf("expected 2 persisted rules, got %+v", rules)
	}
	if rules := reopened.ListApprovalRules("other"); len(rules) != 0 {
		t.Fatalf("another member's rules stay apart, got %+v", rules)
	}
	if err := reopened.DeleteApprovalRule("other", projectRule.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("another member cannot delete the rule, got %v", err)
	}
	if err := reopened.DeleteApprovalRule("aaron", projectRule.ID); err != nil {
		t.Fatal(err)
	}
	if reopened.MatchesApprovalRule("aaron", "p1", "tool_command", "npm test") {
		t.Fatal("a deleted rule no longer matches")
	}
}

func TestDecideApprovalWithReasonKeepsFeedbackAndBlocksSensitivePrefix(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "p", WorkspacePath: t.TempDir()})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron"})
	cmdApr, _ := st.CreateApproval(model.Approval{ThreadID: th.ID, MemberID: "aaron", ActionKind: "tool_command"})
	decided, err := st.DecideApprovalWithReason(cmdApr.ID, model.ApprovalDenied, "aaron", "  Use pnpm instead of npm ")
	if err != nil || decided.DecisionReason != "Use pnpm instead of npm" || decided.Status != model.ApprovalDenied {
		t.Fatalf("decide with reason: %+v %v", decided, err)
	}
	if stored, _ := st.GetApproval(cmdApr.ID); stored.DecisionReason != "Use pnpm instead of npm" {
		t.Fatalf("the reason must be stored, got %+v", stored)
	}
	sensitive, _ := st.CreateApproval(model.Approval{ThreadID: th.ID, MemberID: "aaron", ActionKind: "local_bank_transfer"})
	if _, err := st.DecideApprovalWithReason(sensitive.ID, model.ApprovalAllowPrefix, "aaron", ""); !errors.Is(err, ErrPrefixApprovalBlock) {
		t.Fatalf("a sensitive action never takes allow_prefix, got %v", err)
	}
	if _, err := st.DecideApprovalWithReason(sensitive.ID, model.ApprovalAllowThread, "aaron", ""); !errors.Is(err, ErrThreadApprovalBlock) {
		t.Fatalf("a sensitive action never takes allow_thread, got %v", err)
	}
	if stored, _ := st.GetApproval(sensitive.ID); stored.Status != model.ApprovalPending {
		t.Fatalf("a refused decision leaves the approval pending, got %s", stored.Status)
	}
}

func TestDecideApprovalWithOptionsKeepsRunningOrAwaitingOtherPending(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "p", WorkspacePath: t.TempDir()})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron"})
	first, _ := st.CreateApproval(model.Approval{ThreadID: th.ID, MemberID: "aaron", ActionKind: "send_customer_message"})
	second, _ := st.CreateApproval(model.Approval{ThreadID: th.ID, MemberID: "aaron", ActionKind: "send_customer_message"})

	// While a second approval is still pending on the same thread, deciding the first keeps awaiting_approval.
	if _, err := st.DecideApprovalWithOptions(first.ID, model.ApprovalDenied, "aaron", DecideApprovalOptions{
		Reason:      "first reason",
		KeepRunning: true,
	}); err != nil {
		t.Fatal(err)
	}
	if cur, _ := st.GetThread(th.ID); cur.Status != model.ThreadAwaitingApproval {
		t.Fatalf("status with second pending approval = %q, want awaiting_approval", cur.Status)
	}

	// Deciding the last pending approval with KeepRunning transitions directly to running without flashing idle.
	decided, err := st.DecideApprovalWithOptions(second.ID, model.ApprovalDenied, "aaron", DecideApprovalOptions{
		Reason:      "second reason",
		KeepRunning: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if decided.DecisionReason != "second reason" {
		t.Fatalf("expected reason stored atomically, got %+v", decided)
	}
	if cur, _ := st.GetThread(th.ID); cur.Status != model.ThreadRunning {
		t.Fatalf("status with KeepRunning=true = %q, want running", cur.Status)
	}
}

func TestDecidePendingApprovalWithOptionsIsIdempotent(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "p", WorkspacePath: t.TempDir()})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron"})
	apr, _ := st.CreateApproval(model.Approval{
		ThreadID:   th.ID,
		MemberID:   "aaron",
		ActionKind: "send_customer_message",
		Source:     model.ApprovalSourcePlugin,
	})

	first, decided, err := st.DecidePendingApprovalWithOptions(apr.ID, model.ApprovalAllowOnce, "aaron", DecideApprovalOptions{})
	if err != nil || !decided || first.Status != model.ApprovalAllowOnce {
		t.Fatalf("first decide = (%+v, %v, %v), want allow_once decided=true", first, decided, err)
	}
	second, decidedAgain, err := st.DecidePendingApprovalWithOptions(apr.ID, model.ApprovalDenied, "aaron", DecideApprovalOptions{Reason: "late retry"})
	if err != nil || decidedAgain {
		t.Fatalf("second decide = (%+v, %v, %v), want decided=false", second, decidedAgain, err)
	}
	if second.Status != model.ApprovalAllowOnce || second.DecisionReason != "" {
		t.Fatalf("second decide overwrote existing decision: %+v", second)
	}
}
