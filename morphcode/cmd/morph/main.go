// Command morph is a CLI and stdio MCP server for driving Morph Code threads
// through the local morphcode daemon (`/v1/code/*`).
//
// Environment: MORPH_CODE_URL (default http://127.0.0.1:4411) and
// MORPH_CODE_TOKEN (bearer token, never printed).
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/externalmcp"
	"github.com/anymorph-ai/morph-code/morphcode/internal/morphcli"
)

var version = "dev"

// openURL launches a URL with the OS handler. Overridable in tests.
var openURL = func(ctx context.Context, target string) error {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.CommandContext(ctx, "open", target)
	case "linux":
		cmd = exec.CommandContext(ctx, "xdg-open", target)
	default:
		return fmt.Errorf("open is not supported on %s; use --print", runtime.GOOS)
	}
	return cmd.Run()
}

const usageText = `morph - drive Morph Code threads from the terminal or an MCP client

Usage:
  morph [--url <baseURL>] [--json] <command> [args]

Commands:
  status
  projects list
  threads list [--project <id>] [--query <q>]
  threads show <id> [--limit N]
  threads new --project <id> [--title T] [--model M] [--effort E] [--target local|cloud] [--prompt P] [--wait] [--timeout 5m]
  send <thread-id> <prompt> [--model M] [--effort E] [--idempotency-key K] [--wait] [--timeout 5m]
  stop <thread-id>
  diff <thread-id>
  snapshots list <thread-id>
  snapshots create <thread-id> --title T [--note N]
  handoff <thread-id> [--note N] [--limit N]
  open [<thread-id>] [--project P] [--title T] [--model M] [--effort E] [--prompt P] [--print]
  mcp [--read-only]
  mcp config [--binary morph] [--read-only]
  help
  version

Environment:
  MORPH_CODE_URL    daemon URL (default http://127.0.0.1:4411)
  MORPH_CODE_TOKEN  bearer token (never printed)
`

type usageError struct{ msg string }

func (e *usageError) Error() string { return e.msg }

func usagef(format string, a ...any) error { return &usageError{msg: fmt.Sprintf(format, a...)} }

type app struct {
	baseURL string
	jsonOut bool
	stdin   io.Reader
	stdout  io.Writer
	stderr  io.Writer
}

func main() {
	os.Exit(run(context.Background(), os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}

func run(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	a := &app{stdin: stdin, stdout: stdout, stderr: stderr}
	global := flag.NewFlagSet("morph", flag.ContinueOnError)
	global.SetOutput(io.Discard)
	global.StringVar(&a.baseURL, "url", "", "Morph Code daemon URL")
	global.BoolVar(&a.jsonOut, "json", false, "print raw JSON")
	if err := global.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprint(stdout, usageText)
			return 0
		}
		return a.fail(usagef("%v", err))
	}
	if err := a.dispatch(ctx, global.Args()); err != nil {
		return a.fail(err)
	}
	return 0
}

func (a *app) fail(err error) int {
	var ue *usageError
	if errors.As(err, &ue) {
		fmt.Fprintf(a.stderr, "morph: %s\n\nRun 'morph help' for usage.\n", ue.msg)
		return 2
	}
	fmt.Fprintf(a.stderr, "morph: %s\n", err)
	return 1
}

func (a *app) client() (*morphcli.Client, error) {
	cfg := morphcli.ConfigFromEnv()
	if strings.TrimSpace(a.baseURL) != "" {
		cfg.BaseURL = a.baseURL
	}
	return morphcli.NewClient(cfg)
}

func (a *app) dispatch(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return usagef("missing command")
	}
	cmd, rest := args[0], args[1:]
	switch cmd {
	case "help", "-h", "--help":
		fmt.Fprint(a.stdout, usageText)
		return nil
	case "version":
		fmt.Fprintf(a.stdout, "morph %s\n", version)
		return nil
	case "status":
		return a.cmdStatus(ctx, rest)
	case "projects":
		if len(rest) == 0 || rest[0] != "list" {
			return usagef("usage: morph projects list")
		}
		return a.simple(ctx, rest[1:], 0, func(c *morphcli.Client, _ []string) (json.RawMessage, error) {
			return c.ListProjects(ctx)
		})
	case "threads":
		return a.cmdThreads(ctx, rest)
	case "send":
		return a.cmdSend(ctx, rest)
	case "stop":
		return a.simple(ctx, rest, 1, func(c *morphcli.Client, p []string) (json.RawMessage, error) {
			return c.CancelThread(ctx, p[0])
		})
	case "diff":
		return a.simple(ctx, rest, 1, func(c *morphcli.Client, p []string) (json.RawMessage, error) {
			return c.ThreadDiff(ctx, p[0])
		})
	case "snapshots":
		return a.cmdSnapshots(ctx, rest)
	case "handoff":
		return a.cmdHandoff(ctx, rest)
	case "open":
		return a.cmdOpen(ctx, rest)
	case "mcp":
		return a.cmdMCP(ctx, rest)
	default:
		return usagef("unknown command %q", cmd)
	}
}

// parse parses flags interspersed with positional args.
func parse(fs *flag.FlagSet, args []string) ([]string, error) {
	fs.SetOutput(io.Discard)
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, usagef("%s: %v", fs.Name(), err)
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos, nil
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

func expectArgs(name string, pos []string, n int) error {
	if len(pos) != n {
		return usagef("%s: expected %d argument(s), got %d", name, n, len(pos))
	}
	return nil
}

func (a *app) simple(ctx context.Context, args []string, nArgs int, fn func(*morphcli.Client, []string) (json.RawMessage, error)) error {
	fs := flag.NewFlagSet("command", flag.ContinueOnError)
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if err := expectArgs("command", pos, nArgs); err != nil {
		return err
	}
	c, err := a.client()
	if err != nil {
		return err
	}
	raw, err := fn(c, pos)
	if err != nil {
		return err
	}
	return a.print(raw)
}

func (a *app) print(raw json.RawMessage) error {
	var buf bytes.Buffer
	if a.jsonOut {
		if err := json.Compact(&buf, raw); err != nil {
			return err
		}
	} else if err := json.Indent(&buf, raw, "", "  "); err != nil {
		return err
	}
	buf.WriteByte('\n')
	_, err := a.stdout.Write(buf.Bytes())
	return err
}

func (a *app) cmdStatus(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if err := expectArgs("status", pos, 0); err != nil {
		return err
	}
	c, err := a.client()
	if err != nil {
		return err
	}
	health, err := c.Health(ctx)
	if err != nil {
		return err
	}
	models, err := c.ListModels(ctx)
	if err != nil {
		return err
	}
	if a.jsonOut {
		raw, err := json.Marshal(map[string]any{"url": c.BaseURL(), "health": health, "models": models})
		if err != nil {
			return err
		}
		return a.print(raw)
	}
	var m struct {
		Models []json.RawMessage `json:"models"`
	}
	_ = json.Unmarshal(models, &m)
	fmt.Fprintf(a.stdout, "Morph Code reachable at %s (%d models)\n", c.BaseURL(), len(m.Models))
	return nil
}

func (a *app) cmdThreads(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return usagef("usage: morph threads list|show|new")
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "list":
		fs := flag.NewFlagSet("threads list", flag.ContinueOnError)
		project := fs.String("project", "", "project id")
		query := fs.String("query", "", "title/branch substring")
		pos, err := parse(fs, rest)
		if err != nil {
			return err
		}
		if err := expectArgs("threads list", pos, 0); err != nil {
			return err
		}
		c, err := a.client()
		if err != nil {
			return err
		}
		raw, err := c.ListThreads(ctx, *project, *query)
		if err != nil {
			return err
		}
		return a.print(raw)
	case "show":
		fs := flag.NewFlagSet("threads show", flag.ContinueOnError)
		limit := fs.Int("limit", 20, "trailing messages")
		pos, err := parse(fs, rest)
		if err != nil {
			return err
		}
		if err := expectArgs("threads show", pos, 1); err != nil {
			return err
		}
		c, err := a.client()
		if err != nil {
			return err
		}
		raw, err := c.GetThread(ctx, pos[0], *limit)
		if err != nil {
			return err
		}
		return a.print(raw)
	case "new":
		fs := flag.NewFlagSet("threads new", flag.ContinueOnError)
		var r morphcli.NewThreadRequest
		fs.StringVar(&r.ProjectID, "project", "", "project id")
		fs.StringVar(&r.Title, "title", "", "title")
		fs.StringVar(&r.Model, "model", "", "model id")
		fs.StringVar(&r.Effort, "effort", "", "reasoning effort")
		fs.StringVar(&r.Target, "target", "", "local|cloud")
		fs.StringVar(&r.Prompt, "prompt", "", "first prompt")
		wait := fs.Bool("wait", false, "wait for the turn to finish")
		timeout := fs.Duration("timeout", 5*time.Minute, "wait timeout")
		pos, err := parse(fs, rest)
		if err != nil {
			return err
		}
		if err := expectArgs("threads new", pos, 0); err != nil {
			return err
		}
		if strings.TrimSpace(r.ProjectID) == "" {
			return usagef("threads new: --project is required")
		}
		if r.Target != "" && r.Target != "local" && r.Target != "cloud" {
			return usagef("threads new: --target must be local or cloud")
		}
		c, err := a.client()
		if err != nil {
			return err
		}
		raw, err := morphcli.CreateThreadWithPrompt(ctx, c, r)
		if err != nil {
			return err
		}
		if *wait && strings.TrimSpace(r.Prompt) != "" {
			var p struct {
				Thread struct {
					ID string `json:"id"`
				} `json:"thread"`
			}
			if err := json.Unmarshal(raw, &p); err != nil || p.Thread.ID == "" {
				return errors.New("threads new: response has no thread id")
			}
			return a.wait(ctx, c, p.Thread.ID, *timeout)
		}
		return a.print(raw)
	default:
		return usagef("unknown threads subcommand %q", sub)
	}
}

func (a *app) wait(ctx context.Context, c *morphcli.Client, threadID string, timeout time.Duration) error {
	if timeout <= 0 {
		timeout = 5 * time.Minute
	}
	wctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	raw, err := c.WaitForThreadIdle(wctx, threadID, time.Second)
	if err != nil {
		return err
	}
	return a.print(raw)
}

func (a *app) cmdSend(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("send", flag.ContinueOnError)
	model := fs.String("model", "", "model id")
	effort := fs.String("effort", "", "reasoning effort")
	key := fs.String("idempotency-key", "", "idempotency key")
	wait := fs.Bool("wait", false, "wait for the turn to finish")
	timeout := fs.Duration("timeout", 5*time.Minute, "wait timeout")
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if err := expectArgs("send", pos, 2); err != nil {
		return err
	}
	if strings.TrimSpace(pos[1]) == "" {
		return usagef("send: prompt is empty")
	}
	c, err := a.client()
	if err != nil {
		return err
	}
	raw, err := c.SendMessage(ctx, pos[0], morphcli.PromptRequest(pos[1], *model, *effort, *key))
	if err != nil {
		return err
	}
	if *wait {
		return a.wait(ctx, c, pos[0], *timeout)
	}
	return a.print(raw)
}

func (a *app) cmdSnapshots(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return usagef("usage: morph snapshots list|create <thread-id>")
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "list":
		return a.simple(ctx, rest, 1, func(c *morphcli.Client, p []string) (json.RawMessage, error) {
			return c.ListSnapshots(ctx, p[0])
		})
	case "create":
		fs := flag.NewFlagSet("snapshots create", flag.ContinueOnError)
		title := fs.String("title", "", "snapshot title")
		note := fs.String("note", "", "note")
		pos, err := parse(fs, rest)
		if err != nil {
			return err
		}
		if err := expectArgs("snapshots create", pos, 1); err != nil {
			return err
		}
		if strings.TrimSpace(*title) == "" {
			return usagef("snapshots create: --title is required")
		}
		c, err := a.client()
		if err != nil {
			return err
		}
		raw, err := c.CreateSnapshot(ctx, pos[0], *title, *note)
		if err != nil {
			return err
		}
		return a.print(raw)
	default:
		return usagef("unknown snapshots subcommand %q", sub)
	}
}

func (a *app) cmdHandoff(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("handoff", flag.ContinueOnError)
	note := fs.String("note", "", "note for the receiver")
	limit := fs.Int("limit", 0, "maximum messages")
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if err := expectArgs("handoff", pos, 1); err != nil {
		return err
	}
	c, err := a.client()
	if err != nil {
		return err
	}
	raw, err := c.CreateHandoff(ctx, pos[0], *note, *limit)
	if err != nil {
		return err
	}
	return a.print(raw)
}

func (a *app) cmdOpen(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("open", flag.ContinueOnError)
	project := fs.String("project", "", "project")
	title := fs.String("title", "", "title")
	model := fs.String("model", "", "model id")
	effort := fs.String("effort", "", "reasoning effort")
	prompt := fs.String("prompt", "", "prefilled prompt (not auto-sent)")
	printOnly := fs.Bool("print", false, "print the URL instead of opening it")
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if len(pos) > 1 {
		return usagef("open: expected at most 1 argument, got %d", len(pos))
	}
	threadID := ""
	if len(pos) == 1 {
		threadID = pos[0]
	}
	target := morphcli.BuildOpenURL(threadID, *project, *title, *model, *effort, "", "", *prompt)
	if *printOnly {
		fmt.Fprintln(a.stdout, target)
		return nil
	}
	return openURL(ctx, target)
}

func (a *app) cmdMCP(ctx context.Context, args []string) error {
	if len(args) > 0 && args[0] == "config" {
		fs := flag.NewFlagSet("mcp config", flag.ContinueOnError)
		binary := fs.String("binary", "morph", "binary name or path")
		readOnly := fs.Bool("read-only", false, "expose read-only tools only")
		pos, err := parse(fs, args[1:])
		if err != nil {
			return err
		}
		if err := expectArgs("mcp config", pos, 0); err != nil {
			return err
		}
		out, err := externalmcp.RenderMCPConfigJSON(*binary, *readOnly)
		if err != nil {
			return err
		}
		_, err = io.WriteString(a.stdout, out)
		return err
	}
	fs := flag.NewFlagSet("mcp", flag.ContinueOnError)
	readOnly := fs.Bool("read-only", false, "expose read-only tools only")
	pos, err := parse(fs, args)
	if err != nil {
		return err
	}
	if err := expectArgs("mcp", pos, 0); err != nil {
		return err
	}
	c, err := a.client()
	if err != nil {
		return err
	}
	return externalmcp.New(c, externalmcp.Options{ReadOnly: *readOnly, Version: version}).Serve(ctx, a.stdin, a.stdout)
}
