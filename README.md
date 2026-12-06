# Morph Code

> **Formerly [Claudable](https://github.com/anymorph-ai/morph-code/tree/legacy/v3) — now rewritten from the ground up in SwiftUI + pure Go for v4.**

**Morph Code** is a fast, local-first native macOS coding agent studio powered by a single-binary pure-Go daemon (`morphcode`).

No Electron. No Node.js runtime required. Instant SQLite startup, native SwiftUI rendering, built-in live Web Preview, Git diff & worktree workflows, interactive PTY terminal, and first-class support for **Claude Code**, **OpenAI Codex**, **DeepSeek**, and any **OpenAI / Anthropic-compatible custom provider** (OpenRouter, Ollama, Groq, LM Studio, and more).

---

## Why v4 (Claudable → Morph Code)?

Claudable v1–v3 explored AI app building as a Next.js + Electron workspace. As coding agents became our daily driver for real repositories—not just greenfield web apps—Electron's memory footprint and web-wrapper latency got in the way.

For **v4**, we rebuilt the entire stack natively and renamed the project to **Morph Code**:

- **Native macOS UI (SwiftUI + AppKit)** with local SQLite + FTS5 caching—instant navigation and smooth token streaming.
- **Single-binary pure-Go daemon (`morphcode`)** with zero CGO (`modernc.org/sqlite`), embedded directly inside `Morph Code.app/Contents/Helpers/morphcode`.
- **Built-in Live Web Preview** inside the workspace inspector (`⌘⇧P`) so web app building and visual iteration stay right next to your agent threads.
- **Looking for Claudable v3 (Next.js / Electron / Windows & Linux)?** The complete v3.2.1 codebase is preserved on the [`legacy/v3`](https://github.com/anymorph-ai/morph-code/tree/legacy/v3) branch and [`v3.2.1`](https://github.com/anymorph-ai/morph-code/releases/tag/v3.2.1) tag.

---

## Highlights

- **Bring Your Own CLI or API Keys**
  - Works out of the box with your locally installed **`claude`** (Claude Code) and **`codex`** (`codex app-server`) CLIs using your own local authentication.
  - Or run directly through Morph Code's built-in pure-Go agent harness (**Morph Harness**) using your own `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `DEEPSEEK_API_KEY`, or custom OpenAI/Anthropic-compatible providers (OpenRouter, Ollama, Groq, etc.).
- **Parallel Multi-Thread Workspace**
  - Run independent coding threads across multiple local repositories and Git worktrees in parallel.
  - Queue follow-ups, steer active turns mid-run, fork threads, rewind/revert turns via automatic Git checkpoints, and compact long contexts.
- **Built-In Developer Inspector**
  - **Git Changes (`⌘⇧G`):** file diffs, stage/unstage, hunk discard, commit, branch checkout, worktrees, PR status, and CI logs (`gh`).
  - **PTY Terminal (`⌘⇧T`):** full interactive shell inside each project or worktree.
  - **Web Preview (`⌘⇧P`):** live local web preview panel alongside your coding agent.
- **Safety & Approval Controls**
  - Choose `Default Permissions`, `Plan`, or `Full Access` per thread, with inline tool approval cards and reusable command allowlist rules.
- **Schedules, Local MCP & CLI Session Import**
  - Schedule recurring agent runs with RRULE support, attach local MCP servers, and import existing local Claude Code / Codex CLI sessions (`⌘⇧I`).

---

## Architecture

```text
morph-code/
├─ apple/
│  ├─ project.yml                  # XcodeGen specification (MorphCode macOS target)
│  ├─ Packages/MorphCore/          # Swift 6 core package (SQLite + FTS5, models, sync, syntax highlighter)
│  ├─ Apps/
│  │  ├─ Shared/                   # Native SwiftUI workspace, sidebar, inspector, terminal, web preview
│  │  └─ MorphMac/                 # macOS app entry point, menu commands, local daemon lifecycle
│  └─ scripts/bundle-morphcode.sh  # Builds and embeds pure-Go morphcode inside Morph Code.app
└─ morphcode/
   ├─ cmd/morphcode/               # CLI & local daemon (`serve`, `bridge`, `start`, `stop`, `status`, `doctor`)
   └─ internal/
      ├─ agent/                    # Built-in pure-Go coding agent loop, tools, compaction, MCP client
      ├─ checkpoint/               # Automatic per-turn workspace checkpoints and revert
      ├─ gitops/                   # Git status, diff, worktrees, commits, GitHub PR ops
      ├─ harness/                  # Official Claude CLI, Codex app-server, and built-in Morph Harness adapters
      ├─ model/                    # Shared workspace & streaming event schema
      ├─ router/                   # Single-user local API key & custom provider configuration
      ├─ schedule/                 # Persistent RRULE scheduler
      ├─ server/                   # Local HTTP + SSE API (`/v1/code/*`), PTY terminal sessions
      └─ store/                    # Pure-Go SQLite WAL persistence
```

---

## Quick Start (Build from Source)

### Requirements

- **macOS 15.0+** and **Xcode 16.4+**
- **Go 1.25+**
- **XcodeGen** (`brew install xcodegen`)
- Optional: official [`claude`](https://docs.anthropic.com/en/docs/claude-code) and/or [`codex`](https://github.com/openai/codex) CLI installed locally, or API keys configured in **Settings → Providers**.

### 1. Run `morphcode` Daemon Tests & Build

```bash
cd morphcode
go test -race ./...
CGO_ENABLED=0 go build -o bin/morphcode ./cmd/morphcode
./bin/morphcode doctor
```

### 2. Build & Run the macOS App

```bash
cd apple
xcodegen generate
open MorphCode.xcodeproj
```

Or build from the command line (this automatically compiles and embeds `morphcode` inside `Morph Code.app/Contents/Helpers/morphcode`):

```bash
cd apple
xcodegen generate
xcodebuild \
  -project MorphCode.xcodeproj \
  -scheme MorphCode \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

### 3. Run Swift Core Tests

```bash
cd apple/Packages/MorphCore
swift test
```

---

## Standalone `morphcode` CLI

You can also run the Go daemon standalone on macOS or Linux:

```bash
cd morphcode
go build -o bin/morphcode ./cmd/morphcode

# Check installed CLIs and configured provider keys
./bin/morphcode doctor

# Start the local daemon in the background (default: http://127.0.0.1:4415)
./bin/morphcode start
./bin/morphcode status
./bin/morphcode stop
```

Configuration and state live locally under `~/.morph-code` (override with `MORPHCODE_DATA_DIR`). Local API keys and custom providers are stored in `~/.morph-code/providers.json` with `0600` permissions, or read from standard environment variables (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `DEEPSEEK_API_KEY`).

---

## License

MIT — see [LICENSE](LICENSE).
