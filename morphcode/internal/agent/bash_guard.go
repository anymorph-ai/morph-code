package agent

import (
	"errors"
	"path/filepath"
	"regexp"
	"strings"

	"mvdan.cc/sh/v3/syntax"
)

// The bash tool runs commands on the member's own machine (Mac) or on a shared Cloud host. A
// name/pattern-based kill there takes down the user's apps (pkill -f "Google Chrome" closes every
// Chrome window) or other members' processes. The guard parses the command as bash and blocks
// those kills before anything runs; targeted kills of a verified PID stay allowed.

const bashGuardAdvice = "Stop processes you started with bash_kill(job_id) (start long-running commands with run_in_background=true so they get a job id), " +
	"or list candidates with `pgrep -fl <pattern>` / `lsof -ti tcp:<port> -sTCP:LISTEN`, verify that each PID belongs to your task, and run `kill <pid>` on those PIDs only."

func bashGuardError(what string) error {
	return errors.New("Blocked by morphcode safety guard: " + what + " can terminate processes you did not start, including the user's own apps and other sessions on this machine. " + bashGuardAdvice)
}

var (
	// Shell parse fallback: only consider kill commands at a command position.
	reGuardFallbackKill = regexp.MustCompile(`(?m)(^|[;&|(]\s*|\b(?:sudo|nohup|exec|command|xargs|timeout\s+\S+)\s+)(?:/\S*/)?(pkill|killall)\b`)
	// kill(-1, …) in inline Python/Node/Ruby/Perl/Go snippets signals every process the user owns.
	reLangKillAll = regexp.MustCompile(`\bkill\s*\(\s*-\s*1\s*[,)]`)
	// AppleScript that quits a GUI application.
	reAppleScriptQuit = regexp.MustCompile(`(?i)(tell\s+application\s+("[^"]*"|id\s+"[^"]*")\s+to\s+quit|\bquit\s+(app|application)\s+")`)
)

// checkBashCommandSafety returns a non-nil error when command would kill processes by name or
// pattern, kill every process the user owns, or quit the user's GUI applications.
func checkBashCommandSafety(command string) error {
	return checkShellSource(command, 0)
}

func parseBash(src string) (*syntax.File, error) {
	return syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(src), "")
}

func checkShellSource(src string, depth int) error {
	if depth > 4 || strings.TrimSpace(src) == "" {
		return nil
	}
	file, err := parseBash(src)
	if err != nil {
		if m := reGuardFallbackKill.FindStringSubmatch(src); m != nil {
			return bashGuardError("`" + m[2] + "`")
		}
		return nil
	}
	var found error
	syntax.Walk(file, func(node syntax.Node) bool {
		if found != nil {
			return false
		}
		switch n := node.(type) {
		case *syntax.Stmt:
			found = checkStmtHeredocs(src, n, depth)
		case *syntax.BinaryCmd:
			if n.Op == syntax.Pipe || n.Op == syntax.PipeAll {
				found = checkKillPipeline(flattenPipeline(n))
			}
		case *syntax.CallExpr:
			found = checkCall(n, depth)
		}
		return found == nil
	})
	return found
}

// checkStmtHeredocs inspects here-documents fed to a shell or a script interpreter.
func checkStmtHeredocs(src string, st *syntax.Stmt, depth int) error {
	call, ok := st.Cmd.(*syntax.CallExpr)
	if !ok {
		return nil
	}
	name, _ := commandName(call)
	for _, r := range st.Redirs {
		if r.Hdoc == nil || (r.Op != syntax.Hdoc && r.Op != syntax.DashHdoc) {
			continue
		}
		body := sourceSlice(src, r.Hdoc)
		switch {
		case isShellName(name):
			if err := checkShellSource(body, depth+1); err != nil {
				return err
			}
		case isScriptInterpreter(name):
			if reLangKillAll.MatchString(body) {
				return bashGuardError("kill(-1) (signal every process you own)")
			}
		}
	}
	return nil
}

func checkCall(call *syntax.CallExpr, depth int) error {
	name, args := commandName(call)
	switch name {
	case "pkill", "killall":
		return bashGuardError("`" + name + "`")
	case "kill":
		return checkKillArgs(args)
	case "xargs":
		if inner := xargsCommand(args); inner == "pkill" || inner == "killall" {
			return bashGuardError("`" + inner + "`")
		}
	case "osascript":
		for _, a := range args {
			if lit, ok := wordLiteral(a); ok && reAppleScriptQuit.MatchString(lit) {
				return bashGuardError("quitting an application via osascript")
			}
		}
	case "eval":
		var parts []string
		for _, a := range args {
			lit, ok := wordLiteral(a)
			if !ok {
				return nil
			}
			parts = append(parts, lit)
		}
		return checkShellSource(strings.Join(parts, " "), depth+1)
	}
	if isShellName(name) {
		for i, a := range args {
			lit, ok := wordLiteral(a)
			if !ok || !strings.HasPrefix(lit, "-") || strings.HasPrefix(lit, "--") || !strings.Contains(lit, "c") {
				continue
			}
			if i+1 < len(args) {
				if script, ok := wordLiteral(args[i+1]); ok {
					return checkShellSource(script, depth+1)
				}
			}
			return nil
		}
	}
	if isScriptInterpreter(name) {
		for _, a := range args {
			if lit, ok := wordLiteral(a); ok && reLangKillAll.MatchString(lit) {
				return bashGuardError("kill(-1) (signal every process you own)")
			}
		}
	}
	return nil
}

// checkKillArgs blocks kill targets -1 (every process the user owns) and 1 (init/launchd), and
// PIDs produced by pattern lookups ($(pgrep …), $(pidof …)), which are equivalent to pkill.
func checkKillArgs(args []*syntax.Word) error {
	i := 0
	if i < len(args) {
		if lit, ok := wordLiteral(args[i]); ok {
			switch {
			case lit == "-l" || lit == "-L" || strings.HasPrefix(lit, "--list"):
				return nil
			case lit == "-s" || lit == "-n":
				i += 2
			case lit == "--":
			case strings.HasPrefix(lit, "-"):
				i++
			}
		}
	}
	for ; i < len(args); i++ {
		w := args[i]
		if lit, ok := wordLiteral(w); ok {
			if lit == "--" {
				continue
			}
			if lit == "-1" || lit == "1" {
				return bashGuardError("`kill " + lit + "`")
			}
			continue
		}
		if wordRunsPatternLookup(w) {
			return bashGuardError("killing PIDs returned by pgrep/pidof")
		}
	}
	return nil
}

func wordRunsPatternLookup(w *syntax.Word) bool {
	hit := false
	syntax.Walk(w, func(node syntax.Node) bool {
		if call, ok := node.(*syntax.CallExpr); ok {
			if name, _ := commandName(call); isPatternLookup(name) {
				hit = true
			}
		}
		return !hit
	})
	return hit
}

func isPatternLookup(name string) bool {
	return name == "pgrep" || name == "pidof"
}

// checkKillPipeline blocks `pgrep … | xargs kill` and `ps … | grep … | xargs kill`.
func checkKillPipeline(stages []*syntax.Stmt) error {
	lookup := false
	for _, st := range stages {
		call, ok := st.Cmd.(*syntax.CallExpr)
		if !ok {
			continue
		}
		name, args := commandName(call)
		if isPatternLookup(name) || name == "ps" {
			lookup = true
			continue
		}
		if name == "xargs" && lookup {
			if inner := xargsCommand(args); inner == "kill" {
				return bashGuardError("piping pgrep/ps output into `xargs kill`")
			}
		}
	}
	return nil
}

func flattenPipeline(b *syntax.BinaryCmd) []*syntax.Stmt {
	var out []*syntax.Stmt
	var add func(st *syntax.Stmt)
	add = func(st *syntax.Stmt) {
		if bc, ok := st.Cmd.(*syntax.BinaryCmd); ok && (bc.Op == syntax.Pipe || bc.Op == syntax.PipeAll) {
			add(bc.X)
			add(bc.Y)
			return
		}
		out = append(out, st)
	}
	add(b.X)
	add(b.Y)
	return out
}

// commandName returns the basename of the executed command after skipping wrappers such as
// sudo, env, nohup, timeout, xargs and nice, along with the remaining arguments.
func commandName(call *syntax.CallExpr) (string, []*syntax.Word) {
	args := call.Args
	for len(args) > 0 {
		lit, ok := wordLiteral(args[0])
		if !ok {
			return "", nil
		}
		name := filepath.Base(lit)
		rest := args[1:]
		switch name {
		case "sudo", "doas":
			args = skipWrapperFlags(rest, map[string]bool{"-u": true, "-g": true, "-p": true, "-C": true, "-D": true, "-h": true, "-r": true, "-t": true, "-U": true})
		case "env":
			args = skipEnvArgs(rest)
		case "nohup", "time", "exec", "setsid", "caffeinate", "builtin":
			args = skipWrapperFlags(rest, map[string]bool{"-a": true, "-t": true, "-w": true})
		case "command":
			args = skipWrapperFlags(rest, nil)
		case "nice", "ionice", "stdbuf", "chrt", "taskpolicy":
			args = skipWrapperFlags(rest, map[string]bool{"-n": true, "-c": true, "-o": true, "-e": true, "-i": true, "-p": true})
		case "timeout", "gtimeout":
			args = skipWrapperFlags(rest, map[string]bool{"-s": true, "-k": true, "--signal": true, "--kill-after": true})
			if len(args) > 0 {
				args = args[1:] // duration
			}
		case "watch":
			args = skipWrapperFlags(rest, map[string]bool{"-n": true, "-d": false})
		default:
			return name, rest
		}
	}
	return "", nil
}

func skipWrapperFlags(args []*syntax.Word, withValue map[string]bool) []*syntax.Word {
	for len(args) > 0 {
		lit, ok := wordLiteral(args[0])
		if !ok || !strings.HasPrefix(lit, "-") || lit == "-" {
			return args
		}
		args = args[1:]
		if lit == "--" {
			return args
		}
		if withValue[lit] && len(args) > 0 {
			args = args[1:]
		}
	}
	return args
}

func skipEnvArgs(args []*syntax.Word) []*syntax.Word {
	for len(args) > 0 {
		lit, ok := wordLiteral(args[0])
		if !ok {
			return args
		}
		switch {
		case lit == "-u" || lit == "-C" || lit == "-S":
			args = args[1:]
			if len(args) > 0 {
				args = args[1:]
			}
		case strings.HasPrefix(lit, "-"):
			args = args[1:]
		case strings.Contains(lit, "=") && !strings.HasPrefix(lit, "="):
			args = args[1:]
		default:
			return args
		}
	}
	return args
}

// xargsCommand returns the basename of the command xargs runs (default echo).
func xargsCommand(args []*syntax.Word) string {
	withValue := map[string]bool{"-I": true, "-n": true, "-P": true, "-L": true, "-d": true, "-s": true, "-E": true, "-a": true, "-J": true, "-R": true, "-S": true}
	rest := skipWrapperFlags(args, withValue)
	if len(rest) == 0 {
		return "echo"
	}
	lit, ok := wordLiteral(rest[0])
	if !ok {
		return ""
	}
	return filepath.Base(lit)
}

// wordLiteral returns the unquoted value of w when it has no expansions.
func wordLiteral(w *syntax.Word) (string, bool) {
	if w == nil {
		return "", false
	}
	var b strings.Builder
	for _, part := range w.Parts {
		switch p := part.(type) {
		case *syntax.Lit:
			b.WriteString(p.Value)
		case *syntax.SglQuoted:
			b.WriteString(p.Value)
		case *syntax.DblQuoted:
			for _, inner := range p.Parts {
				lit, ok := inner.(*syntax.Lit)
				if !ok {
					return "", false
				}
				b.WriteString(lit.Value)
			}
		default:
			return "", false
		}
	}
	return b.String(), true
}

func sourceSlice(src string, n syntax.Node) string {
	start, end := int(n.Pos().Offset()), int(n.End().Offset())
	if start < 0 || end > len(src) || start >= end {
		return ""
	}
	return src[start:end]
}

func isShellName(name string) bool {
	switch name {
	case "sh", "bash", "zsh", "dash", "ksh":
		return true
	}
	return false
}

func isScriptInterpreter(name string) bool {
	switch {
	case strings.HasPrefix(name, "python"), name == "node", name == "bun", name == "deno",
		name == "ruby", name == "perl", name == "php", name == "osascript", name == "swift":
		return true
	}
	return false
}

// ---------- Read-only classification (parallel scheduling) ----------

var readOnlyBashCommands = map[string]bool{
	"cat": true, "head": true, "tail": true, "nl": true, "wc": true, "ls": true, "pwd": true,
	"echo": true, "printf": true, "stat": true, "file": true, "which": true, "type": true,
	"grep": true, "egrep": true, "fgrep": true, "rg": true, "ag": true, "cut": true, "tr": true,
	"column": true, "basename": true, "dirname": true, "realpath": true, "readlink": true,
	"date": true, "whoami": true, "uname": true, "du": true, "df": true, "diff": true, "cmp": true,
	"shasum": true, "sha256sum": true, "md5": true, "md5sum": true, "xxd": true, "hexdump": true,
	"od": true, "strings": true, "true": true, "false": true, "test": true, "[": true, "jq": true,
	"cd": true, "uniq": true, "sort": true, "tree": true, "find": true, "sed": true, "git": true,
	"go": true, "comm": true, "fold": true, "rev": true, "expand": true, "less": false,
	"ps": true, "pgrep": true, "lsof": true, "env": true, "printenv": true, "id": true,
	"awk": true, "gh": true, "gcloud": true, "kubectl": true,
}

var readOnlyBinaryPrefixes = []string{
	"/usr/bin/",
	"/bin/",
	"/usr/local/bin/",
	"/opt/homebrew/bin/",
}

// normalizeReadOnlyCommandName strips standard absolute binary path prefixes to their basename,
// rejecting relative paths, non-standard directories, and path traversal segments.
func normalizeReadOnlyCommandName(lit string) (string, bool) {
	if !strings.Contains(lit, "/") {
		return lit, lit != ""
	}
	for _, prefix := range readOnlyBinaryPrefixes {
		if strings.HasPrefix(lit, prefix) {
			rest := strings.TrimPrefix(lit, prefix)
			if rest != "" && !strings.Contains(rest, "/") && rest != "." && rest != ".." {
				return rest, true
			}
			return "", false
		}
	}
	return "", false
}

var readOnlyGitSubcommands = map[string]bool{
	"status": true, "log": true, "diff": true, "show": true, "rev-parse": true, "ls-files": true,
	"blame": true, "grep": true, "describe": true, "shortlog": true, "cat-file": true, "ls-tree": true,
	"merge-base": true, "rev-list": true, "name-rev": true, "whatchanged": true,
}

var reSedPrintScript = regexp.MustCompile(`^\s*(?:[0-9$]+(?:\s*,\s*[0-9$]+)?\s*[pd=]\s*;?\s*|[0-9]+q\s*;?\s*)+$`)

// IsReadOnlyBashCommand reports whether command only reads workspace/system state.
func IsReadOnlyBashCommand(command string) bool {
	return isReadOnlyBashCommand(command)
}

// isReadOnlyBashCommand reports whether command only reads workspace/system state, so it can run
// in parallel with other read-only tool calls. It is deliberately conservative: anything it cannot
// prove read-only (writes, redirects to files, unknown programs, background jobs) returns false.
func isReadOnlyBashCommand(command string) bool {
	if strings.TrimSpace(command) == "" {
		return false
	}
	file, err := parseBash(command)
	if err != nil {
		return false
	}
	ok := true
	syntax.Walk(file, func(node syntax.Node) bool {
		if !ok {
			return false
		}
		switch n := node.(type) {
		case *syntax.Stmt:
			if n.Background || n.Coprocess {
				ok = false
			}
			for _, r := range n.Redirs {
				if !readOnlyRedirect(r) {
					ok = false
				}
			}
		case *syntax.CallExpr:
			if len(n.Args) == 0 {
				return true // plain assignment
			}
			ok = readOnlyCall(n)
		case *syntax.FuncDecl, *syntax.CoprocClause, *syntax.DeclClause, *syntax.ArithmCmd, *syntax.LetClause:
			ok = false
		}
		return ok
	})
	return ok
}

func readOnlyRedirect(r *syntax.Redirect) bool {
	switch r.Op {
	case syntax.RdrIn, syntax.DplIn, syntax.DplOut, syntax.WordHdoc:
		return true
	case syntax.Hdoc, syntax.DashHdoc:
		return true
	case syntax.RdrOut, syntax.AppOut, syntax.RdrAll, syntax.AppAll, syntax.RdrClob:
		lit, ok := wordLiteral(r.Word)
		return ok && lit == "/dev/null"
	}
	return false
}

func readOnlyCall(call *syntax.CallExpr) bool {
	lit, ok := wordLiteral(call.Args[0])
	if !ok {
		return false
	}
	name, ok := normalizeReadOnlyCommandName(lit)
	if !ok {
		return false
	}
	if !readOnlyBashCommands[name] {
		return false
	}
	var args []string
	for _, w := range call.Args[1:] {
		if s, ok := wordLiteral(w); ok {
			args = append(args, s)
		} else {
			args = append(args, "\x00dynamic")
		}
	}
	switch name {
	case "sed":
		return readOnlySed(args)
	case "env":
		return readOnlyEnv(args)
	case "awk":
		return readOnlyAwk(args)
	case "gh":
		return readOnlyGH(args)
	case "gcloud":
		return readOnlyGCloud(args)
	case "kubectl":
		return readOnlyKubectl(args)
	case "find":
		for _, a := range args {
			switch a {
			case "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls":
				return false
			}
		}
	case "sort", "tree":
		for _, a := range args {
			if a == "-o" || strings.HasPrefix(a, "-o") && name == "sort" || strings.HasPrefix(a, "--output") {
				return false
			}
		}
	case "uniq":
		positional := 0
		for _, a := range args {
			if !strings.HasPrefix(a, "-") {
				positional++
			}
		}
		return positional <= 1
	case "git":
		return readOnlyGit(args)
	case "go":
		return len(args) > 0 && (args[0] == "list" || args[0] == "doc" || args[0] == "env" || args[0] == "version")
	}
	return true
}

// readOnlyEnv allows `env` only when printing the environment without executing a command.
func readOnlyEnv(args []string) bool {
	for _, a := range args {
		if a != "-0" && a != "--null" {
			return false
		}
	}
	return true
}

// readOnlyAwk allows `awk` only with inline scripts containing no output redirection (>, >>, |, |&),
// no system()/getline command execution, and no mutating/file-writing CLI flags.
func readOnlyAwk(args []string) bool {
	var scripts []string
	sawSourceFlag := false
	sawPositionalScript := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if sawPositionalScript {
			break
		}
		if a == "--" {
			if !sawSourceFlag && i+1 < len(args) {
				scripts = append(scripts, args[i+1])
				sawPositionalScript = true
			}
			break
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			switch {
			case a == "-F" || a == "-v" || a == "--field-separator" || a == "--assign":
				if i+1 >= len(args) {
					return false
				}
				i++
			case strings.HasPrefix(a, "-F") || strings.HasPrefix(a, "-v") ||
				strings.HasPrefix(a, "--field-separator=") || strings.HasPrefix(a, "--assign="):
			case a == "-e" || a == "--source":
				if i+1 >= len(args) {
					return false
				}
				i++
				scripts = append(scripts, args[i])
				sawSourceFlag = true
			case strings.HasPrefix(a, "--source="):
				scripts = append(scripts, strings.TrimPrefix(a, "--source="))
				sawSourceFlag = true
			case a == "-P" || a == "--posix" || a == "-c" || a == "--traditional" ||
				a == "-b" || a == "--characters-as-bytes" || a == "-M" || a == "--bignum" ||
				a == "-S" || a == "--sandbox":
			default:
				return false
			}
			continue
		}
		if !sawSourceFlag {
			scripts = append(scripts, a)
			sawPositionalScript = true
		} else {
			break
		}
	}
	if len(scripts) == 0 {
		return false
	}
	for _, sc := range scripts {
		if !isReadOnlyAwkScript(sc) {
			return false
		}
	}
	return true
}

func isReadOnlyAwkScript(script string) bool {
	if strings.Contains(script, "\x00dynamic") {
		return false
	}
	n := len(script)
	inPrint := false
	printParenDepth := 0
	parenDepth := 0
	canStartRegex := true

	for i := 0; i < n; {
		ch := script[i]
		switch {
		case ch == ' ' || ch == '\t' || ch == '\r':
			i++
		case ch == '\\' && i+1 < n && script[i+1] == '\n':
			i += 2
		case ch == '\n':
			if parenDepth == printParenDepth {
				inPrint = false
			}
			canStartRegex = true
			i++
		case ch == '#':
			for i < n && script[i] != '\n' {
				i++
			}
		case ch == '"':
			i++
			closed := false
			for i < n {
				if script[i] == '\\' && i+1 < n {
					i += 2
					continue
				}
				if script[i] == '"' {
					i++
					closed = true
					break
				}
				i++
			}
			if !closed {
				return false
			}
			canStartRegex = false
		case ch == '/' && canStartRegex:
			i++
			inClass := false
			closed := false
			for i < n {
				c := script[i]
				if c == '\n' {
					break
				}
				if c == '\\' && i+1 < n {
					i += 2
					continue
				}
				if c == '[' && !inClass {
					inClass = true
					i++
					continue
				}
				if c == ']' && inClass {
					inClass = false
					i++
					continue
				}
				if c == '/' && !inClass {
					i++
					closed = true
					break
				}
				i++
			}
			if !closed {
				return false
			}
			canStartRegex = false
		case ch == '/':
			i++
			if i < n && script[i] == '=' {
				i++
			}
			canStartRegex = true
		case ch == '@':
			return false
		case ch == '>':
			if i+1 < n && script[i+1] == '>' {
				return false
			}
			if inPrint && parenDepth == printParenDepth {
				return false
			}
			i++
			if i < n && script[i] == '=' {
				i++
			}
			canStartRegex = true
		case ch == '|':
			if i+1 < n && script[i+1] == '|' {
				i += 2
				canStartRegex = true
				continue
			}
			return false
		case ch == '(':
			parenDepth++
			canStartRegex = true
			i++
		case ch == ')':
			if parenDepth > 0 {
				parenDepth--
			}
			canStartRegex = false
			i++
		case ch == '{' || ch == '}' || ch == ';':
			if parenDepth == printParenDepth {
				inPrint = false
			}
			canStartRegex = true
			i++
		case ch == ']':
			canStartRegex = false
			i++
		case ch == '[':
			canStartRegex = true
			i++
		case (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_':
			start := i
			i++
			for i < n && ((script[i] >= 'a' && script[i] <= 'z') || (script[i] >= 'A' && script[i] <= 'Z') || (script[i] >= '0' && script[i] <= '9') || script[i] == '_') {
				i++
			}
			ident := script[start:i]
			switch ident {
			case "getline":
				return false
			case "system":
				j := i
				for j < n && (script[j] == ' ' || script[j] == '\t' || script[j] == '\r' || script[j] == '\n') {
					j++
				}
				if j < n && script[j] == '(' {
					return false
				}
				canStartRegex = false
			case "print", "printf":
				inPrint = true
				printParenDepth = parenDepth
				canStartRegex = true
			case "else":
				if parenDepth == printParenDepth {
					inPrint = false
				}
				canStartRegex = true
			case "return", "in", "do":
				canStartRegex = true
			default:
				canStartRegex = false
			}
		case ch >= '0' && ch <= '9':
			for i < n && ((script[i] >= '0' && script[i] <= '9') || script[i] == '.') {
				i++
			}
			canStartRegex = false
		case (ch == '+' && i+1 < n && script[i+1] == '+') || (ch == '-' && i+1 < n && script[i+1] == '-'):
			i += 2
			canStartRegex = false
		default:
			canStartRegex = true
			i++
		}
	}
	return true
}

var readOnlyGHSubcommands = map[string]map[string]bool{
	"pr":    {"view": true, "list": true, "status": true, "diff": true, "checks": true},
	"issue": {"view": true, "list": true, "status": true},
	"run":   {"list": true, "view": true},
	"repo":  {"view": true},
}

func readOnlyGH(args []string) bool {
	if len(args) == 0 {
		return false
	}
	if args[0] == "api" {
		return readOnlyGHAPI(args[1:])
	}
	if len(args) < 2 {
		return false
	}
	subs, ok := readOnlyGHSubcommands[args[0]]
	if !ok || !subs[args[1]] {
		return false
	}
	rest := args[2:]
	for i := 0; i < len(rest); i++ {
		a := rest[i]
		if a == "--" {
			break
		}
		if a == "-w" || a == "--web" {
			return false
		}
		if strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && len(a) > 1 {
			// Skip known value-taking short flags (separate or attached) so values like -Rowner/repo are not misparsed.
			switch a[1] {
			case 'R', 'q', 't', 'S', 'L', 's', 'a', 'A', 'B', 'H', 'l', 'b', 'u', 'j':
				if len(a) == 2 {
					i++
				}
				continue
			}
			if strings.Contains(a[1:], "w") {
				return false
			}
		}
	}
	return true
}

func isReadOnlyHTTPMethod(m string) bool {
	switch strings.ToUpper(strings.TrimSpace(m)) {
	case "GET", "HEAD":
		return true
	}
	return false
}

func readOnlyGHAPI(args []string) bool {
	if len(args) == 0 {
		return false
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			break
		}
		switch {
		case a == "-f" || strings.HasPrefix(a, "-f") || a == "--raw-field" || strings.HasPrefix(a, "--raw-field="):
			return false
		case a == "-F" || strings.HasPrefix(a, "-F") || a == "--field" || strings.HasPrefix(a, "--field="):
			return false
		case a == "--input" || strings.HasPrefix(a, "--input="):
			return false
		case a == "-X" || a == "--method":
			if i+1 >= len(args) || !isReadOnlyHTTPMethod(args[i+1]) {
				return false
			}
			i++
		case strings.HasPrefix(a, "-X"):
			if !isReadOnlyHTTPMethod(strings.TrimPrefix(a, "-X")) {
				return false
			}
		case strings.HasPrefix(a, "--method="):
			if !isReadOnlyHTTPMethod(strings.TrimPrefix(a, "--method=")) {
				return false
			}
		case a == "--header" || a == "--jq" || a == "--template" || a == "--preview" || a == "--cache" || a == "--hostname":
			i++
		case strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && len(a) > 1:
			switch a[1] {
			case 'H', 'q', 't', 'p':
				if len(a) == 2 {
					i++
				}
				continue
			}
			if strings.ContainsAny(a[1:], "fFX") {
				return false
			}
		}
	}
	return true
}

var gcloudGlobalValueFlags = map[string]bool{
	"--project": true, "--account": true, "--configuration": true, "--impersonate-service-account": true,
	"--billing-project": true, "--verbosity": true, "--format": true, "--filter": true, "--limit": true,
	"--sort-by": true, "--page-size": true, "--flatten": true, "--region": true, "--zone": true,
	"--location": true, "--freshness": true, "--order": true, "--service": true, "--cluster": true,
	"--instance": true, "--network": true,
}

var gcloudGlobalBoolFlags = map[string]bool{
	"--quiet": true, "-q": true, "--uri": true, "--global": true, "--log-http": true,
	"--no-user-output-enabled": true, "--user-output-enabled": true,
}

var gcloudNonGroupVerbs = map[string]bool{
	"delete": true, "create": true, "update": true, "patch": true, "set": true, "unset": true,
	"add": true, "remove": true, "rm": true, "mv": true, "cp": true, "ssh": true, "scp": true,
	"start": true, "stop": true, "reset": true, "restart": true, "suspend": true, "resume": true,
	"cancel": true, "submit": true, "enable": true, "disable": true, "login": true, "logout": true,
	"revoke": true, "write": true, "import": true, "export": true, "restore": true, "backup": true,
	"rollback": true, "resize": true, "migrate": true, "replace": true, "insert": true, "modify": true,
	"attach": true, "detach": true, "publish": true, "exec": true, "invoke": true, "execute": true,
	"call": true, "trigger": true, "pause": true, "unpause": true, "clone": true, "copy": true,
	"move": true, "rename": true, "sync": true, "upload": true, "download": true, "access": true,
	"sign": true, "encrypt": true, "decrypt": true, "start-iap-tunnel": true, "activate-service-account": true,
	"print-access-token": true, "print-identity-token": true, "set-iam-policy": true,
	"add-iam-policy-binding": true, "remove-iam-policy-binding": true, "add-labels": true,
	"remove-labels": true, "add-metadata": true, "remove-metadata": true, "add-tags": true, "remove-tags": true,
}

func isGCloudGroupWord(w string) bool {
	if len(w) == 0 || w[0] < 'a' || w[0] > 'z' {
		return false
	}
	for i := 1; i < len(w); i++ {
		c := w[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
			return false
		}
	}
	return true
}

func isGCloudBannedFlag(a string) bool {
	for _, prefix := range []string{"--flags-file", "--out", "--output", "--output-file", "--destination", "--write-to-file"} {
		if a == prefix || strings.HasPrefix(a, prefix+"=") {
			return true
		}
	}
	return false
}

func readOnlyGCloud(args []string) bool {
	for _, a := range args {
		if a == "--" {
			break
		}
		if isGCloudBannedFlag(a) {
			return false
		}
	}
	var cmdWords []string
	skippedTrack := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			return false
		}
		if strings.HasPrefix(a, "-") {
			if eq := strings.IndexByte(a, '='); eq > 0 {
				flag := a[:eq]
				if gcloudGlobalValueFlags[flag] {
					continue
				}
				return false
			}
			if gcloudGlobalBoolFlags[a] {
				continue
			}
			if gcloudGlobalValueFlags[a] {
				i++
				continue
			}
			return false
		}
		if len(cmdWords) == 0 && !skippedTrack && (a == "alpha" || a == "beta") {
			skippedTrack = true
			continue
		}
		cmdWords = append(cmdWords, a)
		if len(cmdWords) == 1 && cmdWords[0] == "info" {
			return true
		}
		if len(cmdWords) == 2 {
			if cmdWords[0] == "logging" && cmdWords[1] == "read" {
				return true
			}
			if cmdWords[0] == "config" && (cmdWords[1] == "get" || cmdWords[1] == "get-value" || cmdWords[1] == "list") {
				return true
			}
			if cmdWords[0] == "auth" && cmdWords[1] == "list" {
				return true
			}
		}
		if len(cmdWords) >= 2 && len(cmdWords) <= 5 && (a == "list" || a == "describe") {
			return true
		}
		if gcloudNonGroupVerbs[a] || (a == "deploy" && len(cmdWords) > 1) || !isGCloudGroupWord(a) {
			return false
		}
		if len(cmdWords) >= 5 {
			return false
		}
	}
	return false
}

var kubectlGlobalValueFlags = map[string]bool{
	"-n": true, "--namespace": true, "--context": true, "--cluster": true, "--user": true,
	"--kubeconfig": true, "-s": true, "--server": true, "--token": true, "--as": true,
	"--as-group": true, "--as-uid": true, "--certificate-authority": true, "--client-certificate": true,
	"--client-key": true, "--request-timeout": true, "--cache-dir": true, "-v": true, "--v": true,
	"--vmodule": true, "--tls-server-name": true,
}

var kubectlGlobalBoolFlags = map[string]bool{
	"--insecure-skip-tls-verify": true, "--disable-compression": true,
	"--match-server-version": true, "--warnings-as-errors": true,
}

var readOnlyKubectlVerbs = map[string]bool{
	"get": true, "describe": true, "logs": true, "top": true,
	"api-resources": true, "version": true, "cluster-info": true,
}

func readOnlyKubectl(args []string) bool {
	for _, a := range args {
		if a == "--" {
			break
		}
		if a == "--profile-output" || strings.HasPrefix(a, "--profile-output=") {
			return false
		}
	}
	i := 0
	for i < len(args) {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			break
		}
		if a == "--" {
			return false
		}
		if eq := strings.IndexByte(a, '='); eq > 0 {
			flag := a[:eq]
			if kubectlGlobalValueFlags[flag] || kubectlGlobalBoolFlags[flag] {
				i++
				continue
			}
			return false
		}
		if kubectlGlobalBoolFlags[a] {
			i++
			continue
		}
		if kubectlGlobalValueFlags[a] {
			i += 2
			continue
		}
		return false
	}
	if i >= len(args) {
		return false
	}
	verb := args[i]
	if !readOnlyKubectlVerbs[verb] {
		return false
	}
	if verb == "cluster-info" {
		for _, a := range args[i+1:] {
			if a == "dump" || a == "--output-directory" || strings.HasPrefix(a, "--output-directory=") {
				return false
			}
		}
	}
	return true
}

func readOnlySed(args []string) bool {
	scriptSeen := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "-i" || strings.HasPrefix(a, "-i") || a == "-I" || strings.HasPrefix(a, "--in-place"):
			return false
		case a == "-e" || a == "--expression":
			if i+1 >= len(args) || !reSedPrintScript.MatchString(args[i+1]) {
				return false
			}
			scriptSeen = true
			i++
		case a == "-f" || a == "--file":
			return false
		case strings.HasPrefix(a, "-"):
			if strings.ContainsAny(strings.TrimLeft(a, "-"), "iIf") && !strings.HasPrefix(a, "--") {
				return false
			}
		case !scriptSeen:
			if !reSedPrintScript.MatchString(a) {
				return false
			}
			scriptSeen = true
		}
	}
	return scriptSeen
}

func readOnlyGit(args []string) bool {
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "-C" || a == "-c" {
			if a == "-c" {
				return false
			}
			i += 2
			continue
		}
		if strings.HasPrefix(a, "--no-pager") || a == "--no-optional-locks" || strings.HasPrefix(a, "--git-dir") || strings.HasPrefix(a, "--work-tree") {
			i++
			continue
		}
		break
	}
	if i >= len(args) {
		return false
	}
	sub := args[i]
	rest := args[i+1:]
	if readOnlyGitSubcommands[sub] {
		for _, a := range rest {
			if a == "--output" || strings.HasPrefix(a, "--output=") || a == "-o" {
				return false
			}
		}
		return true
	}
	switch sub {
	case "branch":
		listFlags := map[string]bool{"--show-current": true, "-a": true, "-r": true, "-v": true, "-vv": true, "--list": true, "--all": true, "--remotes": true}
		valueFlags := map[string]bool{"--contains": true, "--merged": true, "--no-merged": true, "--points-at": true}
		for j := 0; j < len(rest); j++ {
			switch {
			case listFlags[rest[j]]:
			case valueFlags[rest[j]]:
				j++
			default:
				return false
			}
		}
		return true
	case "remote":
		return len(rest) == 0 || (len(rest) == 1 && rest[0] == "-v")
	case "config":
		return len(rest) >= 1 && (rest[0] == "--get" || rest[0] == "--list" || rest[0] == "-l" || rest[0] == "--get-all")
	case "stash":
		return len(rest) >= 1 && (rest[0] == "list" || rest[0] == "show")
	case "worktree":
		return len(rest) >= 1 && rest[0] == "list"
	case "tag":
		return len(rest) == 0 || rest[0] == "-l" || rest[0] == "--list"
	}
	return false
}
