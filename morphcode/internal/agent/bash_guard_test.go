package agent

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestBashGuardBlocksPatternAndMassKills(t *testing.T) {
	blocked := []string{
		// Real commands from morphcode session logs (2026-12-09/10).
		`pkill -f "Google Chrome"`,
		`cd /Users/tachyon/project/querying.ai && pkill -f "services/google-fallback/server.mjs"; pkill -f "Google Chrome"; sleep 4`,
		`cd /Users/tachyon/project/querying.ai && pkill -f ab-bench.mjs; sleep 780; echo rested`,
		`pkill -x Morph`,
		`killall node`,
		`killall -9 "Google Chrome"`,
		`/usr/bin/pkill -f server`,
		`sudo pkill -9 node`,
		`sudo -u root killall Dock`,
		`nohup pkill -f x >/dev/null 2>&1 &`,
		`timeout 5 pkill node`,
		`env FOO=1 pkill node`,
		`FOO=1 pkill node`,
		`command pkill node`,
		`exec killall node`,
		`(pkill node)`,
		`{ pkill node; }`,
		`if true; then pkill node; fi`,
		`for p in a b; do killall "$p"; done`,
		`out=$(pkill -f node)`,
		"echo `killall node`",
		// Kill everything the user owns / init.
		`kill -9 -1`,
		`kill -- -1`,
		`kill -s KILL -1`,
		`kill -KILL -1`,
		`kill 1`,
		// Pattern-derived PIDs are equivalent to pkill.
		`kill $(pgrep -f "Google Chrome")`,
		`kill -9 $(pgrep node)`,
		"kill `pgrep -f server.mjs`",
		`kill $(pidof node)`,
		`pgrep -f server.mjs | xargs kill`,
		`pgrep -f server.mjs | xargs -r kill -9`,
		`pidof node | xargs kill`,
		`ps aux | grep '[n]ode' | awk '{print $2}' | xargs kill -9`,
		`echo node | xargs pkill`,
		// Nested shells.
		`bash -c "pkill -f server"`,
		`sh -c 'killall Dock'`,
		`zsh -lc 'pkill node'`,
		`eval "pkill node"`,
		"bash <<'EOF'\npkill -f server\nEOF",
		"sh <<EOF\nkillall node\nEOF",
		// Quitting the user's GUI apps.
		`osascript -e 'tell application "Google Chrome" to quit'`,
		`osascript -e 'quit app "Morph"'`,
		// Language-level kill(-1).
		`python3 -c "import os,signal; os.kill(-1, signal.SIGKILL)"`,
		"python3 - <<'EOF'\nimport os, signal\nos.kill(-1, signal.SIGTERM)\nEOF",
		`node -e "process.kill(-1)"`,
	}
	for _, cmd := range blocked {
		if err := checkBashCommandSafety(cmd); err == nil {
			t.Errorf("expected guard to block %q", cmd)
		} else if !strings.Contains(err.Error(), "Blocked by morphcode safety guard") {
			t.Errorf("unexpected guard message for %q: %v", cmd, err)
		}
	}
}

func TestBashGuardAllowsTargetedAndUnrelatedCommands(t *testing.T) {
	allowed := []string{
		`grep -rn pkill .`,
		`rg 'killall|pkill' src`,
		`echo "never use pkill -f"`,
		`git commit -m "remove pkill usage"`,
		`kill 12345`,
		`kill -9 12345 23456`,
		`kill -TERM "$PID"`,
		`kill $!`,
		`kill %1`,
		`kill -0 "$pid" && echo alive`,
		`kill -- -12345`,
		`kill $(cat /tmp/server.pid)`,
		`lsof -ti tcp:18080 -sTCP:LISTEN | xargs kill`,
		`kill $(lsof -ti tcp:8080)`,
		`pgrep -fl node`,
		`ps aux | grep node`,
		`ssh -i key root@host 'pkill -f morphcode'`,
		`docker kill web`,
		`tmux kill-session -t eval`,
		`osascript -e 'display notification "done"'`,
		"python3 - <<'EOF'\nprint('pkill is dangerous')\nEOF",
		`go test ./... 2>&1 | tail -20`,
		`sleep 2 && curl -s localhost:8080/health`,
		`sh -c "$CMD"`,
		`echo "unterminated`,
	}
	for _, cmd := range allowed {
		if err := checkBashCommandSafety(cmd); err != nil {
			t.Errorf("expected guard to allow %q, got %v", cmd, err)
		}
	}
}

func TestBashToolRejectsBlockedCommandWithoutRunning(t *testing.T) {
	ws := t.TempDir()
	reg := NewDefaultRegistry(false)
	_, bashFn, _ := reg.Get("bash")
	// The marker file would be created if the command ran despite the guard.
	out := bashFn(context.Background(), ToolEnv{WorkspacePath: ws}, json.RawMessage(`{"command":"touch ran.txt; pkill -f definitely-not-a-real-process-name"}`))
	if !out.IsError || !strings.Contains(out.Text(), "Blocked by morphcode safety guard") {
		t.Fatalf("expected blocked bash output, got %+v", out)
	}
	if !strings.Contains(out.Text(), "bash_kill") {
		t.Fatalf("expected guidance toward bash_kill, got %s", out.Text())
	}
	if _, err := os.Stat(filepath.Join(ws, "ran.txt")); err == nil {
		t.Fatalf("blocked command must not execute")
	}
}

func TestReadOnlyBashClassification(t *testing.T) {
	readOnly := []string{
		`cat go.mod`,
		`sed -n '120,180p' internal/agent/loop.go`,
		`sed -n 1,40p a.go; sed -n '90,120p' b.go`,
		`cd /repo && git status --short && git log --oneline -5`,
		`git diff --stat HEAD~1`,
		`grep -rn "fmtRow" . | head -20`,
		`rg -n TODO src | wc -l`,
		`ls -la && pwd`,
		`find . -name '*.go' -not -path './vendor/*' | sort`,
		`head -50 README.md 2>/dev/null`,
		`wc -l a.go b.go`,
		`nl -ba main.go | sed -n '10,30p'`,
		`git show HEAD:go.mod`,
		`echo "== status =="; git status --short`,
		`test -f go.mod && echo yes`,
		`go list ./...`,
	}
	for _, cmd := range readOnly {
		if !isReadOnlyBashCommand(cmd) {
			t.Errorf("expected read-only: %q", cmd)
		}
	}
	mutating := []string{
		`sed -i '' 's/a/b/' x.go`,
		`sed -n '1,5w out.txt' x.go`,
		`sed 's/a/b/e' x.go`,
		`cat a > b`,
		`echo hi >> log.txt`,
		`git status && git add -A`,
		`git commit -m x`,
		`git branch -D old`,
		`go test ./...`,
		`find . -name '*.tmp' -delete`,
		`find . -exec rm {} \;`,
		`sort -o out.txt in.txt`,
		`grep x a | tee out.txt`,
		`rm -rf build`,
		`python3 - <<'EOF'\nprint(1)\nEOF`,
		`awk '{print > "f"}' a`,
		`ls & sleep 1`,
		`curl -s localhost:8080`,
		`npm test`,
		`xargs rm < files.txt`,
		`echo "unterminated`,
		`f() { ls; }; f`,
		``,
	}
	for _, cmd := range mutating {
		if isReadOnlyBashCommand(cmd) {
			t.Errorf("expected NOT read-only: %q", cmd)
		}
	}
}

func TestReadOnlyBashClassificationExpanded(t *testing.T) {
	readOnly := []string{
		// Standard absolute binary path normalization.
		`/usr/bin/grep -rn "foo" .`,
		`/opt/homebrew/bin/rg -n TODO src`,
		`/bin/ls -la`,
		`/usr/local/bin/jq '.name' package.json`,
		`/usr/bin/awk '{print $1}' file.txt`,
		`/opt/homebrew/bin/gh pr list --limit 10`,
		// System & process inspection commands.
		`ps aux`,
		`ps aux | grep node`,
		`pgrep -fl morphcode`,
		`lsof -ti tcp:4410 -sTCP:LISTEN`,
		`env`,
		`env | grep PATH`,
		`env -0`,
		`printenv PATH`,
		`uname -a`,
		`whoami`,
		`pwd`,
		`id`,
		`df -h`,
		`du -sh .`,
		`stat go.mod`,
		// Safe read-only awk.
		`awk '{print $1, $2}' data.txt`,
		`awk -F: 'NR > 1 {print $1, $3}' /etc/passwd`,
		`awk '/foo|bar/ {print $2}' app.log`,
		`awk -v min=10 '$2 >= min && ($3 > 0 || $4 == "ok") {print $1}' stats.txt`,
		`awk '{print ($1 > 5) ? "high" : "low"}' nums.txt`,
		`awk '{sum += $1; n++} END {if (n > 0) print sum / n}' nums.txt`,
		`awk -e 'BEGIN {n=0}' -e '{n++} END {print n}' file.txt`,
		`awk 'BEGIN { print "a > b" }'`,
		`ps aux | awk '{print $1, $2}' | head -20`,
		// Safe read-only gh subcommands.
		`gh pr view 123`,
		`gh pr list --state open --limit 20`,
		`gh pr list -Rowner/repo`,
		`gh pr status`,
		`gh pr diff 123`,
		`gh pr checks 123`,
		`gh issue view 456`,
		`gh issue list --label bug`,
		`gh issue status`,
		`gh run list --limit 5`,
		`gh run view 999 --log-failed`,
		`gh repo view anymorph-ai/morph`,
		`gh api repos/anymorph-ai/morph/pulls --jq '.[].number'`,
		`gh api -X GET repos/anymorph-ai/morph/pulls`,
		`gh api --method=HEAD repos/anymorph-ai/morph`,
		`gh api repos/anymorph-ai/morph/pulls -q.workflow`,
		`gh api -H "Accept: application/vnd.github+json" repos/anymorph-ai/morph`,
		// Safe read-only gcloud subcommands.
		`gcloud compute instances list --project=my-proj --format=json`,
		`gcloud compute instances describe my-vm --zone=asia-northeast3-a`,
		`gcloud --project my-proj beta run services list --region=asia-northeast3`,
		`gcloud deploy releases list --delivery-pipeline=prod`,
		`gcloud logging read 'severity>=ERROR' --limit=20 --project=my-proj`,
		`gcloud config get project`,
		`gcloud config get-value core/project`,
		`gcloud config list`,
		`gcloud auth list`,
		`gcloud info`,
		// Safe read-only kubectl subcommands.
		`kubectl get pods -A -o wide`,
		`kubectl -n kube-system get pods -o json`,
		`kubectl --context=gke_prod describe deployment/api`,
		`kubectl logs my-pod --tail=100 -n prod`,
		`kubectl top pods -A`,
		`kubectl api-resources`,
		`kubectl version --client`,
		`kubectl cluster-info`,
	}
	for _, cmd := range readOnly {
		if !isReadOnlyBashCommand(cmd) {
			t.Errorf("expected read-only: %q", cmd)
		}
	}

	mutating := []string{
		// Non-standard / relative / traversal paths must stay rejected.
		`./ls -la`,
		`/tmp/grep foo bar`,
		`/usr/bin/../tmp/ls`,
		`/usr/bin/sub/ls`,
		`/usr/bin/pkill -f node`,
		`/bin/rm -rf tmp`,
		// Redirects & pipes to mutating commands.
		`ps aux > procs.txt`,
		`lsof -ti tcp:8080 > pids.txt`,
		`ps aux | grep node | xargs kill`,
		`env > env.txt`,
		// env executing a command.
		`env rm -rf tmp`,
		`env FOO=1 rm -rf tmp`,
		`env FOO=1 git status`,
		`env -S "rm -rf tmp"`,
		// Unsafe awk forms.
		`awk '{print > "f"}' a`,
		`awk '{print >> "f"}' a`,
		`awk '{printf "%s\n", $1 > out}' a`,
		`awk '{print ($1 > 5) > "out"}' a`,
		`awk '{print $1 / 2 > "out"}' a`,
		`awk '{print $1 | "sh"}' a`,
		`awk '{print $1 |& "sh"}' a`,
		`awk 'BEGIN {system("rm -rf /")}'`,
		`awk 'BEGIN { system ("id") }'`,
		`awk '{"id" | getline x; print x}'`,
		`awk 'BEGIN {getline < "/etc/passwd"}'`,
		`awk -i inplace '{sub(/a/, "b")} 1' f`,
		`awk -f script.awk f`,
		`awk -o out.awk '{print $1}' f`,
		`awk -p prof.out '{print $1}' f`,
		`awk -d vars.out '{print $1}' f`,
		`awk '@load "filefuncs"; {print}' f`,
		`awk "$DYNAMIC_SCRIPT" f`,
		`awk -e '{print $1}' -e '{print > "f"}' f`,
		// Mutating or side-effect gh commands.
		`gh pr merge 123 --squash`,
		`gh pr create --title x --body y`,
		`gh pr close 123`,
		`gh pr comment 123 -b hi`,
		`gh pr checkout 123`,
		`gh pr view 123 --web`,
		`gh pr list -w`,
		`gh issue create --title x`,
		`gh run rerun 999`,
		`gh run download 999`,
		`gh repo clone anymorph-ai/morph`,
		`gh repo delete anymorph-ai/morph`,
		`gh api repos/a/b/issues -X POST`,
		`gh api repos/a/b/issues -XPOST`,
		`gh api repos/a/b/issues --method DELETE`,
		`gh api repos/a/b/issues --method=PATCH`,
		`gh api repos/a/b/issues -X "$METHOD"`,
		`gh api repos/a/b/issues -f title=hi`,
		`gh api repos/a/b/issues -ftitle=hi`,
		`gh api repos/a/b/issues --raw-field title=hi`,
		`gh api repos/a/b/issues -F body=@file.txt`,
		`gh api repos/a/b/issues --field body=@file.txt`,
		`gh api repos/a/b/issues --input body.json`,
		`gh api repos/a/b/issues -if title=hi`,
		`gh api repos/a/b/issues > out.json`,
		// Mutating gcloud commands (including resource names colliding with list/describe).
		`gcloud compute instances delete my-vm`,
		`gcloud compute instances delete list`,
		`gcloud compute instances create my-vm`,
		`gcloud run deploy my-svc`,
		`gcloud run deploy list`,
		`gcloud compute ssh my-vm --command="ls"`,
		`gcloud compute ssh describe`,
		`gcloud config set project foo`,
		`gcloud auth login`,
		`gcloud auth print-access-token`,
		`gcloud logging write my-log "hello"`,
		`gcloud secrets versions access latest --secret=s`,
		`gcloud secrets versions access list`,
		`gcloud compute instances list --output-file=out.json`,
		`gcloud compute instances list --flags-file=flags.yaml`,
		`gcloud compute instances list > out.txt`,
		`gcloud list`,
		// Mutating kubectl commands.
		`kubectl delete pod my-pod`,
		`kubectl apply -f deploy.yaml`,
		`kubectl patch deployment/api -p '{}'`,
		`kubectl exec -it my-pod -- sh`,
		`kubectl scale deployment/api --replicas=3`,
		`kubectl rollout restart deployment/api`,
		`kubectl create namespace test`,
		`kubectl cp my-pod:/tmp/a ./a`,
		`kubectl cluster-info dump --output-directory=/tmp/dump`,
		`kubectl get pods --profile-output=/tmp/p.out`,
		`kubectl --unknown-flag get delete pod foo`,
		`kubectl get pods > pods.txt`,
	}
	for _, cmd := range mutating {
		if isReadOnlyBashCommand(cmd) {
			t.Errorf("expected NOT read-only: %q", cmd)
		}
	}
}

func TestParallelSafeBashOnlyInFullAccess(t *testing.T) {
	reg := NewDefaultRegistry(false)
	call := ContentBlock{Type: BlockToolCall, Name: "bash", Arguments: json.RawMessage(`{"command":"git status --short"}`)}
	if !isParallelSafeToolCall(reg, call, "full_access") {
		t.Fatalf("read-only bash should run in parallel under full access")
	}
	if isParallelSafeToolCall(reg, call, "default_permissions") {
		t.Fatalf("bash must stay sequential when approvals may be requested")
	}
	bg := ContentBlock{Type: BlockToolCall, Name: "bash", Arguments: json.RawMessage(`{"command":"git status","run_in_background":true}`)}
	if isParallelSafeToolCall(reg, bg, "full_access") {
		t.Fatalf("background bash jobs must stay sequential")
	}
	mut := ContentBlock{Type: BlockToolCall, Name: "bash", Arguments: json.RawMessage(`{"command":"go test ./..."}`)}
	if isParallelSafeToolCall(reg, mut, "full_access") {
		t.Fatalf("mutating bash must stay sequential")
	}
}

func TestRunLoopBlocksPatternKillBeforeApproval(t *testing.T) {
	ws := t.TempDir()
	var step atomic.Int32
	mockStream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		switch step.Add(1) {
		case 1:
			return &LLMResponse{Message: Message{Role: RoleAssistant, Content: []ContentBlock{
				{Type: BlockToolCall, ID: "k1", Name: "bash", Arguments: json.RawMessage(`{"command":"pkill -f \"Google Chrome\""}`)},
			}}, StopReason: StopToolUse}, nil
		case 2:
			last := req.Messages[len(req.Messages)-1]
			if !last.IsError || !strings.Contains(last.TextContent(), "Blocked by morphcode safety guard") {
				t.Errorf("expected guard error, got %+v", last)
			}
			fallthrough
		default:
			return &LLMResponse{Message: Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}}, StopReason: StopEndTurn}, nil
		}
	}
	var approvals atomic.Int32
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:     mockStream,
		Registry:   NewDefaultRegistry(false),
		AccessMode: model.AccessDefaultPermissions,
		ToolEnv:    ToolEnv{WorkspacePath: ws},
	}, &Session{ID: "guard-1", ThreadID: "th-guard"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{
		OnBeforeTool: func(_ context.Context, tc ContentBlock, _ ToolDef, _ model.AccessMode) BeforeToolDecision {
			if strings.Contains(string(tc.Arguments), "pkill") {
				approvals.Add(1)
			}
			return BeforeToolDecision{Allowed: true}
		},
	})
	if err != nil {
		t.Fatalf("RunLoop: %v", err)
	}
	if approvals.Load() != 0 {
		t.Fatalf("blocked command must not reach the approval gate")
	}
}
