import Foundation

/// The category of a tool step. The server sorts steps by toolKind; steps stored before that field count a
/// command as a command and anything else as another tool.
public enum CodeStepKind: String, CaseIterable, Sendable {
    case read
    case search
    case execute
    case edit
    case web
    case browser
    case agent
    case other

    private static let browserHints = ["browser", "playwright", "chrome", "puppeteer", "preview_"]
    private static let agentHints = [
        "invoke_subagent",
        "define_subagent",
        "manage_subagents",
        "subagent",
        "spawn_agent",
        "delegate_task",
        "run_workflow",
        "collab_agent",
        "collabagent",
    ]

    public init(block: CodeTurnBlock) {
        if let raw = block.toolKind, let kind = CodeStepKind(rawValue: raw), kind != .other {
            self = kind
            return
        }
        let haystack = [block.toolName, block.title]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        if Self.browserHints.contains(where: { haystack.contains($0) }) {
            self = .browser
            return
        }
        if Self.agentHints.contains(where: { haystack.contains($0) }) {
            self = .agent
            return
        }
        if let raw = block.toolKind, let kind = CodeStepKind(rawValue: raw) {
            self = kind
        } else {
            self = block.kind == "terminal" ? .execute : .other
        }
    }

    /// The word in front of a step in the live timeline and opened work log, as in "Read server.go".
    public var verb: String {
        switch self {
        case .read: return L("Read")
        case .search: return L("Search")
        case .execute: return L("Run")
        case .edit: return L("Edit")
        case .web: return L("Web")
        case .browser: return L("Browser")
        case .agent: return L("Agent")
        case .other: return L("Tool")
        }
    }

    /// What a running turn says while this step runs.
    public var runningLabel: String {
        switch self {
        case .read: return L("Reading")
        case .search: return L("Searching")
        case .execute: return L("Running")
        case .edit: return L("Editing")
        case .web: return L("Searching web")
        case .browser: return L("Using browser")
        case .agent: return L("Running subagent")
        case .other: return L("Working..")
        }
    }

    /// Clean English fallback shown in an expanded step row when the step has no extra target text.
    public var fallbackDetail: String {
        switch self {
        case .read: return L("File")
        case .search: return L("Code search")
        case .execute: return L("Command")
        case .edit: return L("File edit")
        case .web: return L("Web search")
        case .browser: return L("Browser action")
        case .agent: return L("Subagent")
        case .other: return L("Tool call")
        }
    }
}

public extension CodeTurnBlock {
    /// A command or tool call the model made.
    var isStep: Bool { kind == "terminal" || kind == "tool_call" }

    var isHTMLPreview: Bool { kind == "html_preview" }

    var isSecretRequest: Bool { kind == "secret_request" }

    var isRunning: Bool { status == "running" }

    var isFailed: Bool { status == "error" || (exitCode ?? 0) != 0 }

    /// The service the step reached, nil for the agent's own tools.
    var provider: String? {
        guard let toolProvider, !toolProvider.isEmpty else { return nil }
        return toolProvider
    }

    /// What a step acted on: the file it read or edited, the command it ran, otherwise its humanized title.
    var stepDetail: String {
        let kind = CodeStepKind(block: self)
        if kind == .read || kind == .edit, let path = filePath, !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if kind == .execute, let command, !command.isEmpty {
            return command
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        }
        return CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: title)
    }

    /// Clean, single-line summary for timeline display — summarizes verbose shell commands and cleans raw MCP/plugin labels
    /// while keeping the full raw command available when expanded.
    var conciseStepDetail: String {
        let kind = CodeStepKind(block: self)
        if kind == .read || kind == .edit, let path = filePath, !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if kind == .execute, let command, !command.isEmpty {
            return CodeTurnSummary.summarizeCommand(command)
        }
        return CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: title)
    }

    /// The connected service a step reached, such as "Linear" or "GitHub"; nil for the agent's own tools.
    /// A label that starts with a service ("Gmail · Search threads") wins over the coarser provider id ("google").
    var serviceName: String? {
        let label = CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: title)
        for service in CodeTurnSummary.serviceNames where label == service || label.hasPrefix("\(service) · ") {
            return service
        }
        guard let provider else { return nil }
        return CodeTurnSummary.serviceName(provider: provider)
    }

    /// The word in front of a step row: the service it reached, otherwise its kind, as in "Linear" or "Read".
    var stepVerb: String {
        serviceName ?? CodeStepKind(block: self).verb
    }

    /// What follows `stepVerb` in a step row, without repeating the service name. A web provider step names
    /// the tool it ran first, as in "Search · <query>" or "Scrape · <url>", like other plugin steps do.
    var stepRowDetail: String {
        let detail = conciseStepDetail
        guard let service = serviceName else { return detail }
        if let action = webToolAction {
            let generic = detail.isEmpty || detail == "Web search" || detail == "Read web page"
            return generic ? action : "\(action) · \(detail)"
        }
        if detail == service { return "" }
        if let rest = detail.range(of: "\(service) · "), rest.lowerBound == detail.startIndex {
            return String(detail[rest.upperBound...])
        }
        return detail
    }

    /// "Search" or "Scrape" for a web search or page read tool whose title holds only the query or URL.
    private var webToolAction: String? {
        guard CodeStepKind(block: self) == .web, provider != nil, let name = toolName?.lowercased() else { return nil }
        if name.hasSuffix("web_search") { return L("Search") }
        if name.hasSuffix("web_scrape") { return L("Scrape") }
        return nil
    }
}

extension CodeTurnBlock {
    /// Whether a message the member sent into the turn has anything to show: words or a picture.
    public var isUserInputShown: Bool {
        !(content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(images ?? []).isEmpty
    }
}

/// One entry of a turn's work log.
public enum CodeWorkItem: Identifiable, Equatable, Sendable {
    /// Text the model wrote on the way to its answer.
    case note(CodeTurnBlock)
    /// The model's reasoning.
    case thinking(CodeTurnBlock)
    /// Consecutive commands and tool calls, summed up in one line.
    case steps([CodeTurnBlock])
    /// A decision on a step the member had to approve.
    case approval(CodeTurnBlock)
    /// A structured Ask/Answer card answered or skipped by the member.
    case question(CodeTurnBlock)
    /// A message the member sent into the turn while it ran.
    case userInput(CodeTurnBlock)

    public var id: String {
        switch self {
        case .note(let block), .thinking(let block), .approval(let block), .question(let block), .userInput(let block):
            return block.id
        case .steps(let steps):
            return "steps-" + (steps.first?.id ?? "")
        }
    }
}

/// How a running turn partitions its stream entries for Codex-style live rendering:
/// - `feedItems`: chronological commentary notes (the one still streaming included), tool steps, approvals, Q&A
///   records, and steered user inputs that remain visible while the turn runs (and fold into `CodeWorkedRow` once
///   the turn completes).
/// - `isStreamingText`: true while the turn's newest content is text the agent is still writing.
/// - `htmlPreviews` / `secretRequests`: inline interactive cards rendered outside the text/step feed.
public struct CodeLiveTurnLayout: Equatable, Sendable {
    public let feedItems: [CodeWorkItem]
    public let isStreamingText: Bool
    public let htmlPreviews: [CodeTurnBlock]
    public let secretRequests: [CodeTurnBlock]

    /// True when a step row or subagent card in `feedItems` is actively running.
    public var hasRunningStep: Bool {
        feedItems.contains { item in
            guard case .steps(let steps) = item else { return false }
            return steps.contains { $0.isRunning || $0.subagentStatus == "running" }
        }
    }

    /// Keeps the shimmer live status line anchored at the bottom throughout tool execution and reasoning so it
    /// never blinks off when tools start and pop back in between rounds; omits it only while prose text streams
    /// (where writing dots appear underneath instead) unless approval/question/cancel needs attention.
    public func showsStatusFooter(needsAttention: Bool) -> Bool {
        needsAttention || !isStreamingText
    }

    /// True when any inline secret request card is still waiting on user input.
    public var hasPendingSecret: Bool {
        secretRequests.contains { $0.status == nil || $0.status == "pending" || $0.status == "running" }
    }

    /// True when any inline HTML preview is still rendering.
    public var hasRunningPreview: Bool {
        htmlPreviews.contains(where: \.isRunning)
    }

    public init(
        feedItems: [CodeWorkItem],
        isStreamingText: Bool,
        htmlPreviews: [CodeTurnBlock],
        secretRequests: [CodeTurnBlock]
    ) {
        self.feedItems = feedItems
        self.isStreamingText = isStreamingText
        self.htmlPreviews = htmlPreviews
        self.secretRequests = secretRequests
    }
}

/// How Morph Code sums up a turn: a line per run of tool steps, the work log folded above the answer, and
/// the activity a running turn shows in its status line and its tab.
public enum CodeTurnSummary {
    /// One line for a run of tool steps, in a fixed order: "Read 3 files · Ran 2 commands · 1 failed".
    public static func stepSummary(_ steps: [CodeTurnBlock]) -> String {
        let byKind = Dictionary(grouping: steps) { CodeStepKind(block: $0) }
        var parts: [String] = []
        for kind in CodeStepKind.allCases {
            guard let group = byKind[kind] else { continue }
            switch kind {
            case .read:
                let count = distinctFiles(group)
                parts.append(count == 1 ? L("Read 1 file") : L("Read %@ files", count))
            case .search:
                parts.append(group.count == 1 ? L("1 search") : L("%@ searches", group.count))
            case .execute:
                parts.append(group.count == 1 ? L("Ran 1 command") : L("Ran %@ commands", group.count))
            case .edit:
                let count = distinctFiles(group)
                parts.append(count == 1 ? L("Edited 1 file") : L("Edited %@ files", count))
            case .web:
                parts.append(group.count == 1 ? L("1 web search") : L("%@ web searches", group.count))
            case .browser:
                parts.append(group.count == 1 ? L("1 browser step") : L("%@ browser steps", group.count))
            case .agent:
                parts.append(group.count == 1 ? L("1 subagent") : L("%@ subagents", group.count))
            case .other:
                parts.append(group.count == 1 ? L("1 tool") : L("%@ tools", group.count))
            }
        }
        let failed = steps.filter(\.isFailed).count
        if failed > 0 {
            parts.append(L("%@ failed", failed))
        }
        return parts.joined(separator: " · ")
    }

    /// Natural T3-style sentence summarizing a batch of consecutive tool steps without dumping raw commands
    /// (e.g., "Used GitHub, ran 15 commands, read 2 files, and performed 3 other actions").
    public static func groupedSummary(_ steps: [CodeTurnBlock]) -> String {
        guard !steps.isEmpty else { return "" }

        var integrationNames: [String] = []
        var integrationStepIDs = Set<String>()
        for step in steps {
            let kind = CodeStepKind(block: step)
            // Pure web search/scrape steps are counted under web searches so they are not double-counted.
            if kind == .web { continue }
            if let service = integrationDisplayName(for: step) {
                integrationStepIDs.insert(step.id)
                if !integrationNames.contains(service) {
                    integrationNames.append(service)
                }
            }
        }

        let byKind = Dictionary(grouping: steps) { CodeStepKind(block: $0) }
        var clauses: [String] = []

        if !integrationNames.isEmpty {
            let joined = joinNaturalList(integrationNames)
            clauses.append("used \(joined)")
        }
        if let edits = byKind[.edit] {
            let count = distinctFiles(edits)
            clauses.append(count == 1 ? L("changed 1 file") : L("changed %@ files", count))
        }
        if let execs = byKind[.execute] {
            clauses.append(execs.count == 1 ? L("ran 1 command") : L("ran %@ commands", execs.count))
        }
        if let reads = byKind[.read] {
            let count = distinctFiles(reads)
            clauses.append(count == 1 ? L("read 1 file") : L("read %@ files", count))
        }
        if let searches = byKind[.search] {
            clauses.append(searches.count == 1 ? L("ran 1 search") : L("ran %@ searches", searches.count))
        }
        if let webs = byKind[.web] {
            clauses.append(webs.count == 1 ? L("searched the web") : L("ran %@ web searches", webs.count))
        }
        if let browsers = byKind[.browser] {
            clauses.append(browsers.count == 1 ? L("used browser") : L("ran %@ browser steps", browsers.count))
        }
        if let agents = byKind[.agent] {
            clauses.append(agents.count == 1 ? L("ran 1 subagent") : L("ran %@ subagents", agents.count))
        }
        if let others = byKind[.other] {
            let remaining = others.filter { !integrationStepIDs.contains($0.id) }
            if !remaining.isEmpty {
                clauses.append(remaining.count == 1 ? L("performed 1 other action") : L("performed %@ other actions", remaining.count))
            }
        }

        var sentence = capitalizeFirst(joinNaturalList(clauses))
        let failed = steps.filter(\.isFailed).count
        if failed > 0 {
            sentence = sentence.isEmpty ? L("%@ failed", failed) : L("%1$@, %2$@ failed", sentence, failed)
        }
        return sentence
    }

    /// Condenses a raw shell command into a clean short summary so expanded drill-down rows do not dump
    /// long regex flags or shell pipelines.
    public static func summarizeCommand(_ raw: String) -> String {
        var line = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !line.isEmpty else { return "" }

        // Strip leading `cd <dir> && ` wrapper so the real action surfaces.
        if line.hasPrefix("cd "), let range = line.range(of: " && ") {
            line = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        // Take the first command segment before pipes/chains for headline classification.
        let primary = line
            .components(separatedBy: " && ").first?
            .components(separatedBy: " | ").first?
            .trimmingCharacters(in: .whitespaces) ?? line
        let tokens = shellTokens(primary)
        guard let first = tokens.first else { return "" }
        let base = URL(fileURLWithPath: first).lastPathComponent.lowercased()

        switch base {
        case "rg", "grep", "egrep", "fgrep":
            if let pattern = firstNonFlagToken(tokens.dropFirst()) {
                let clean = pattern.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                let clipped = clean.count > 36 ? String(clean.prefix(36)) + "…" : clean
                return L("Search \"%@\"", clipped)
            }
            return L("Search files")
        case "git":
            let sub = firstGitSubcommand(tokens.dropFirst())
            return sub.isEmpty ? "git" : "git \(sub)"
        case "go":
            if primary.count <= 36 && !primary.contains("\"") && !primary.contains("'") && !primary.contains("--") {
                return primary
            }
            return tokens.count >= 2 ? "go \(tokens[1])" : "go"
        case "npm", "pnpm", "yarn", "bun":
            if tokens.count >= 3 && tokens[1] == "run" {
                return "\(base) run \(tokens[2])"
            }
            if tokens.count >= 2 {
                return "\(base) \(tokens[1])"
            }
            return base
        case "swift":
            if primary.count <= 36 && !primary.contains("\"") && !primary.contains("'") && !primary.contains("--") {
                return primary
            }
            return tokens.count >= 2 ? "swift \(tokens[1])" : "swift"
        case "xcodebuild":
            return "xcodebuild"
        case "wrangler":
            return tokens.count >= 2 ? "wrangler \(tokens[1])" : "wrangler"
        case "ls", "find", "tree":
            return L("List files")
        case "ps", "pgrep":
            return L("Check processes")
        case "cat", "sed", "head", "tail":
            if let file = lastPathLikeToken(tokens.dropFirst()) {
                return "Read \(URL(fileURLWithPath: file).lastPathComponent)"
            }
            return L("Read output")
        case "python", "python3":
            if tokens.contains("-c") || line.contains("<<") {
                return L("Run Python script")
            }
            if let script = firstNonFlagToken(tokens.dropFirst()) {
                return "python \(URL(fileURLWithPath: script).lastPathComponent)"
            }
            return L("Run Python")
        case "ssh":
            if let host = firstNonFlagToken(tokens.dropFirst()) {
                return "SSH \(host)"
            }
            return "SSH"
        case "scp":
            return L("Copy files via SSH")
        case "curl":
            return L("HTTP request")
        default:
            break
        }
        return primary.count > 56 ? String(primary.prefix(56)) + "…" : primary
    }

    private static func joinNaturalList(_ parts: [String]) -> String {
        switch parts.count {
        case 0: return ""
        case 1: return parts[0]
        case 2: return L("%1$@ and %2$@", parts[0], parts[1])
        default:
            let head = parts.dropLast().joined(separator: ", ")
            return L("%1$@, and %2$@", head, parts.last!)
        }
    }

    private static func capitalizeFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }

    /// Services a step label can start with, as the server names them.
    static let serviceNames = ["GitHub", "Linear", "Slack", "Gmail", "Calendar", "Notion", "Cloudflare"]

    /// The service behind a provider id from the daemon.
    static func serviceName(provider: String) -> String? {
        switch provider.lowercased() {
        case "github": return "GitHub"
        case "linear": return "Linear"
        case "slack": return "Slack"
        case "google", "gmail": return "Google"
        case "notion": return "Notion"
        case "cloudflare": return "Cloudflare"
        default: return nil
        }
    }

    private static func integrationDisplayName(for block: CodeTurnBlock) -> String? {
        if let provider = block.provider, let service = serviceName(provider: provider) {
            return service
        }
        let label = humanizeToolLabel(toolName: block.toolName, title: block.title)
        for service in serviceNames {
            if label.hasPrefix("\(service) ·") || label == service {
                return service
            }
        }
        return nil
    }

    private static func shellTokens(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character? = nil
        var escaped = false
        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaped = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func firstNonFlagToken<S: Sequence>(_ tokens: S) -> String? where S.Element == String {
        var skipNext = false
        for tok in tokens {
            if skipNext {
                skipNext = false
                continue
            }
            if tok == "-g" || tok == "--glob" || tok == "-C" || tok == "-A" || tok == "-B" || tok == "-o" || tok == "-n" && false {
                skipNext = true
                continue
            }
            if tok.hasPrefix("-") { continue }
            return tok
        }
        return nil
    }

    private static func firstGitSubcommand<S: Sequence>(_ tokens: S) -> String where S.Element == String {
        var skipNext = false
        for tok in tokens {
            if skipNext {
                skipNext = false
                continue
            }
            if tok == "-C" || tok == "-c" || tok == "--git-dir" || tok == "--work-tree" {
                skipNext = true
                continue
            }
            if tok.hasPrefix("-") { continue }
            return tok
        }
        return ""
    }

    private static func lastPathLikeToken<S: Sequence>(_ tokens: S) -> String? where S.Element == String {
        for tok in Array(tokens).reversed() {
            if tok.hasPrefix("-") || tok.hasPrefix("'") || tok.hasPrefix("\"") { continue }
            if tok.contains("/") || tok.contains(".") {
                return tok
            }
        }
        return nil
    }

    private static func runningStatus(for step: CodeTurnBlock) -> String {
        let kind = CodeStepKind(block: step)
        let detail = step.conciseStepDetail
        if detail.isEmpty {
            return kind == .other ? kind.runningLabel : "\(kind.runningLabel).."
        }
        return "\(kind.runningLabel) · \(detail)"
    }

    /// Codex-style single-line live status shown at the active edge while a turn runs (no elapsed timer,
    /// no raw thinking walls, no leaked internal tool identifiers).
    public static func liveStatus(
        entries: [CodeTurnBlock],
        approval: CodeApproval?,
        question: CodeUserQuestion? = nil,
        isCancelling: Bool = false
    ) -> String {
        if isCancelling {
            return L("Stopping..")
        }
        if let question {
            let label = question.questions.first?.header ?? question.title ?? "Question"
            return L("Waiting for answer · %@", label)
        }
        if let approval {
            return L("Waiting for approval · %@", approval.title)
        }
        if let pendingSecret = entries.last(where: { $0.isSecretRequest && ($0.status == nil || $0.status == "pending" || $0.status == "running") }) {
            let label = (pendingSecret.secretLabel ?? pendingSecret.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? L("Waiting for secret") : L("Waiting for secret · %@", label)
        }
        if entries.contains(where: { $0.kind == "compaction" && $0.isRunning }) {
            return L("Compacting context")
        }
        let runningSteps = entries.filter { $0.isStep && $0.isRunning }
        let runningAgents = runningSteps.filter { CodeStepKind(block: $0) == .agent }
        if runningAgents.count >= 2 {
            return L("Running %@ subagents..", runningAgents.count)
        }
        if let lastRunning = runningSteps.last {
            return runningStatus(for: lastRunning)
        }
        if let last = entries.last, last.isHTMLPreview, last.isRunning {
            let title = (last.previewTitle ?? last.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? L("Rendering preview..") : L("Rendering preview · %@", title)
        }
        if let last = entries.last(where: { $0.kind != "local_approval" && $0.kind != "question" && $0.kind != "html_preview" && $0.kind != "secret_request" }) {
            if last.kind == "thinking" {
                return thinkingTitle(last.content ?? "") ?? L("Thinking..")
            }
            if last.kind == "user_input" {
                return L("Applying follow-up..")
            }
        }
        return L("Working..")
    }

    /// Splits a running turn's entries for live Codex-style display: commentary notes and tool steps stay visible
    /// chronologically. Text still streaming at the end stays a note too, because only the finished turn knows which
    /// text is its final answer.
    public static func liveLayout(_ entries: [CodeTurnBlock]) -> CodeLiveTurnLayout {
        let htmlPreviews = entries.filter { $0.kind == "html_preview" }
        let secretRequests = entries.filter { $0.kind == "secret_request" }

        let trailingContent = entries.last {
            $0.kind != "html_preview"
                && $0.kind != "secret_request"
                && $0.kind != "local_approval"
                && $0.kind != "question"
        }
        let isStreamingText = trailingContent?.kind == "text"
            && !(trailingContent?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let feedItems = workItems(entries)

        return CodeLiveTurnLayout(
            feedItems: feedItems,
            isStreamingText: isStreamingText,
            htmlPreviews: htmlPreviews,
            secretRequests: secretRequests
        )
    }

    /// The service behind what the status line says now, so the line wears its logo, as ChatGPT shows the app
    /// it is using. Nil while the turn waits on the member, stops, runs several subagents, or runs Morph's own steps.
    public static func liveProvider(
        entries: [CodeTurnBlock],
        approval: CodeApproval?,
        question: CodeUserQuestion? = nil,
        isCancelling: Bool = false
    ) -> String? {
        guard !isCancelling, question == nil, approval == nil else { return nil }
        let runningSteps = entries.filter { $0.isStep && $0.isRunning }
        if runningSteps.filter({ CodeStepKind(block: $0) == .agent }).count >= 2 {
            return nil
        }
        return runningSteps.last?.provider
    }

    /// The services the steps reached, each once, in the order they first reached them.
    public static func providers(_ steps: [CodeTurnBlock]) -> [String] {
        var seen: [String] = []
        for provider in steps.compactMap(\.provider) where !seen.contains(provider) {
            seen.append(provider)
        }
        return seen
    }

    /// Cleans raw internal tool identifiers ("Run invoke_subagent", "Run update_steps", "mcp__linear__create_issue")
    /// into plain human-readable text so internal function names never surface in the UI.
    public static func humanizeToolLabel(toolName: String?, title: String?) -> String {
        let rawTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTool = (toolName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = rawTitle.isEmpty ? rawTool : rawTitle
        guard !candidate.isEmpty else { return "" }

        let hadRunPrefix = candidate.hasPrefix("Run ")
        let stripped = hadRunPrefix ? String(candidate.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) : candidate
        let lower = stripped.lowercased()

        switch lower {
        case "invoke_subagent", "spawn_agent", "delegate_task", "subagent", "browser_subagent",
             "read_file", "view_file", "edit_file", "write_file", "write_to_file",
             "replace_file_content", "multi_replace_file_content",
             "run_command", "grep_search", "find_by_name", "search_web", "web_search":
            return ""
        case "define_subagent":
            return L("Define subagent")
        case "manage_subagents":
            return L("Check subagents")
        case "send_message":
            return L("Message subagent")
        case "run_workflow":
            return L("Run workflow")
        case "update_steps":
            return L("Update plan")
        case "ask_question":
            return L("Ask question")
        case "manage_task":
            return L("Check task")
        case "schedule":
            return L("Schedule task")
        case "html_preview", "html_render":
            return L("Render preview")
        case "request_secret":
            return L("Request secret")
        case "watch_pr":
            return L("Watch PR")
        case "list_resources", "read_resource":
            return L("Read resource")
        default:
            break
        }

        if let pluginLabel = humanizeMorphPluginsIdentifier(stripped) {
            return pluginLabel
        }

        if lower.hasPrefix("mcp__") {
            let trimmed = String(stripped.dropFirst(5))
            let parts = trimmed.components(separatedBy: "__").filter { !$0.isEmpty }
            if parts.count >= 2 {
                let server = parts[0]
                let tool = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
                return "\(server) · \(tool)"
            }
            return trimmed.replacingOccurrences(of: "_", with: " ")
        }

        if lower.hasPrefix("mcp_") {
            let trimmed = String(stripped.dropFirst(4))
            if let idx = trimmed.firstIndex(of: "_") {
                let server = String(trimmed[..<idx])
                var rest = String(trimmed[trimmed.index(after: idx)...])
                rest = stripLeadingEightHexPrefix(rest)
                let tool = rest.replacingOccurrences(of: "_", with: " ")
                if !server.isEmpty && !tool.isEmpty {
                    return "\(server) · \(tool)"
                }
            }
            return trimmed.replacingOccurrences(of: "_", with: " ")
        }

        if hadRunPrefix && isSnakeCaseIdentifier(stripped) {
            return stripped.replacingOccurrences(of: "_", with: " ")
        }
        if isSnakeCaseIdentifier(candidate) && candidate.caseInsensitiveCompare(rawTool) == .orderedSame {
            return candidate.replacingOccurrences(of: "_", with: " ")
        }
        return candidate
    }

    private static func stripLeadingEightHexPrefix(_ value: String) -> String {
        guard value.count > 9 else { return value }
        let idx8 = value.index(value.startIndex, offsetBy: 8)
        let sep = value[idx8]
        guard sep == "_" || sep == " " else { return value }
        let hex = value[..<idx8]
        guard hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) else {
            return value
        }
        return String(value[value.index(after: idx8)...])
    }

    /// Cleans `mcp_morph-plugins[_<hash>]_<tool>`, `mcp__morph-plugins__<tool>`, and legacy space-separated
    /// `"mcp morph-plugins <tool>"` labels into clean service-prefixed labels.
    private static func humanizeMorphPluginsIdentifier(_ raw: String) -> String? {
        let lower = raw.lowercased()
        var toolPart: String?
        if lower.hasPrefix("mcp__morph-plugins__") {
            toolPart = String(raw.dropFirst("mcp__morph-plugins__".count))
        } else if lower.hasPrefix("mcp_morph-plugins_") {
            toolPart = stripLeadingEightHexPrefix(String(raw.dropFirst("mcp_morph-plugins_".count)))
        } else if lower.hasPrefix("mcp morph-plugins ") {
            let rest = stripLeadingEightHexPrefix(String(raw.dropFirst("mcp morph-plugins ".count)))
            toolPart = rest.replacingOccurrences(of: " ", with: "_")
        }
        guard let extracted = toolPart?.trimmingCharacters(in: .whitespacesAndNewlines), !extracted.isEmpty else {
            return nil
        }
        let normalized = extracted.lowercased()
        switch normalized {
        case "morph_plugins_status": return L("Check connected plugins")
        case "morph_plugin_search": return L("Search plugin tools")
        case "morph_plugin_call": return L("Call plugin tool")
        case "morph_wait_approval": return L("Wait for approval")
        default: break
        }
        let mappings: [(prefix: String, service: String)] = [
            ("github_", "GitHub"),
            ("linear_", "Linear"),
            ("slack_", "Slack"),
            ("gmail_", "Gmail"),
            ("calendar_", "Calendar"),
            ("notion_", "Notion"),
            ("cloudflare_", "Cloudflare"),
            ("morph_", "Morph"),
        ]
        for (prefix, service) in mappings where normalized.hasPrefix(prefix) {
            let action = String(extracted.dropFirst(prefix.count))
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if action.isEmpty { return service }
            return "\(service) · \(capitalizeFirst(action))"
        }
        return capitalizeFirst(extracted.replacingOccurrences(of: "_", with: " "))
    }

    private static func isSnakeCaseIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.contains("_") else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
        }
    }

    private static func distinctFiles(_ steps: [CodeTurnBlock]) -> Int {
        Set(steps.map { $0.filePath ?? $0.title ?? $0.id }).count
    }

    /// A turn's work log: commentary notes, approval decisions, Q&A records, and steered inputs in order, with each
    /// run of consecutive steps merged into one group. Internal `thinking` blocks are omitted (matching Codex UI) so
    /// hidden reasoning never splits consecutive tool steps. Replies stored before the answer moved out of the blocks
    /// also kept it as a text block; that copy of answer is left out, as are cards (images, files, pending approvals)
    /// and old patches.
    public static func workItems(_ entries: [CodeTurnBlock], answer: String = "") -> [CodeWorkItem] {
        let storedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [CodeWorkItem] = []
        var steps: [CodeTurnBlock] = []
        func closeSteps() {
            if !steps.isEmpty {
                items.append(.steps(steps))
                steps = []
            }
        }
        for block in entries {
            if block.isStep {
                steps.append(block)
                continue
            }
            let text = (block.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch block.kind {
            case "text" where !text.isEmpty && text != storedAnswer:
                closeSteps()
                items.append(.note(block))
            case "thinking":
                // Raw reasoning stays out of the work log (liveStatus surfaces the active heading) so it never splits consecutive steps.
                break
            case "local_approval" where block.status != "pending":
                closeSteps()
                items.append(.approval(block))
            case "question" where block.status != "pending":
                closeSteps()
                items.append(.question(block))
            case "secret_request" where block.status != "pending" && block.status != "running" && block.status != nil:
                closeSteps()
                items.append(.question(block))
            case "html_preview", "compaction":
                // Rendered inline (visual card or compaction divider) rather than folded into the work log.
                break
            case "user_input" where block.isUserInputShown:
                closeSteps()
                items.append(.userInput(block))
            default:
                break
            }
        }
        closeSteps()
        return items
    }

    /// Splits a running turn's entries into what stays in view when the member sends input into it and what folds
    /// into the work log. Each message the member sent stays, with the text the model had written just before it,
    /// so that text does not vanish into the folded log when the input arrives.
    public static func steeredConversation(_ entries: [CodeTurnBlock]) -> (shown: [CodeTurnBlock], rest: [CodeTurnBlock]) {
        var keptNotes = Set<String>()
        for (index, block) in entries.enumerated() where index > 0 && block.kind == "user_input" && block.isUserInputShown {
            let before = entries[index - 1]
            if before.kind == "text", !(before.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                keptNotes.insert(before.id)
            }
        }
        let isShown: (CodeTurnBlock) -> Bool = { ($0.kind == "user_input" && $0.isUserInputShown) || keptNotes.contains($0.id) }
        return (entries.filter(isShown), entries.filter { !isShown($0) && $0.kind != "user_input" })
    }

    /// What a running turn is doing now, for its status line and its tab.
    public static func activity(_ entries: [CodeTurnBlock], approval: CodeApproval?, question: CodeUserQuestion? = nil) -> String {
        if let question {
            let label = question.questions.first?.header ?? question.title ?? "Question"
            return L("Waiting for answer · %@", label)
        }
        if let approval {
            return L("Waiting for approval · %@", approval.title)
        }
        guard let last = entries.last(where: { $0.kind != "local_approval" && $0.kind != "question" }) else {
            return L("Working..")
        }
        if last.isStep {
            // A finished step leaves the model deciding what to do next.
            guard last.isRunning else { return L("Thinking..") }
            return runningStatus(for: last)
        }
        switch last.kind {
        case "thinking":
            return thinkingTitle(last.content ?? "") ?? L("Thinking..")
        case "text":
            return L("Writing response..")
        case "user_input":
            return L("Applying follow-up..")
        case "html_preview":
            let title = (last.previewTitle ?? last.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? L("Rendering preview..") : L("Rendering preview · %@", title)
        case "secret_request":
            if last.status == nil || last.status == "pending" || last.status == "running" {
                let label = (last.secretLabel ?? last.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return label.isEmpty ? L("Waiting for secret") : L("Waiting for secret · %@", label)
            }
            return L("Working..")
        case "compaction":
            return last.isRunning ? L("Compacting context") : L("Context compacted")
        default:
            return L("Working..")
        }
    }

    /// Concise single-line label for a context compaction divider
    /// (e.g. "컨텍스트 압축됨" or "컨텍스트 압축됨 · 182k → 31k").
    public static func compactionLabel(for meta: CodeCompactionMeta?) -> String {
        let base = L("Context compacted")
        guard let meta else { return base }
        let pre = meta.preTokens ?? 0
        let post = meta.postTokens ?? 0
        if pre > 0 && post > 0 && post < pre {
            return "\(base) · \(compactTokenCount(pre)) → \(compactTokenCount(post))"
        }
        if pre > 0 {
            return "\(base) · \(compactTokenCount(pre))"
        }
        return base
    }

    /// Compact token count formatting ("420", "31k", "1.2m") for compaction dividers.
    public static func compactTokenCount(_ tokens: Int64) -> String {
        let count = max(0, tokens)
        if count >= 1_000_000 {
            let m = Double(count) / 1_000_000.0
            let formatted = m >= 10 ? String(format: "%.0f", m) : String(format: "%.1f", m)
            return formatted.hasSuffix(".0") ? "\(formatted.dropLast(2))m" : "\(formatted)m"
        }
        if count >= 1_000 {
            let k = Double(count) / 1_000.0
            if k >= 10 {
                return "\(Int(k.rounded()))k"
            }
            let formatted = String(format: "%.1f", k)
            return formatted.hasSuffix(".0") ? "\(formatted.dropLast(2))k" : "\(formatted)k"
        }
        return L("%@", count)
    }

    /// A short title for streamed reasoning: its latest "**Heading**" line, the way Codex titles what it thinks
    /// about, or else its first line. Nil while there is no text.
    public static func thinkingTitle(_ text: String) -> String? {
        let lines = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let heading = lines.last(where: { $0.count > 4 && $0.hasPrefix("**") && $0.hasSuffix("**") }) {
            return String(heading.dropFirst(2).dropLast(2))
        }
        guard let first = lines.first?.replacingOccurrences(of: "**", with: "") else { return nil }
        return first.count > 80 ? String(first.prefix(80)) + "…" : first
    }

    /// A turn's length in words: "42s", "1m 23s", "2m", "1h 2m".
    public static func durationLabel(seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 {
            return "\(total)s"
        }
        if total < 3600 {
            let rest = total % 60
            return rest == 0 ? "\(total / 60)m" : L("%1$@m %2$@s", total / 60, rest)
        }
        let minutes = (total % 3600) / 60
        return minutes == 0 ? "\(total / 3600)h" : L("%1$@h %2$@m", total / 3600, minutes)
    }

    /// A running turn's elapsed time for its tab: "0:42", "1:23", "1:02:05".
    public static func clockLabel(seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 3600 {
            return String(format: "%d:%02d", total / 60, total % 60)
        }
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

/// A running turn's timeline rebuilt from its stream, entry for entry as the server records it: a snapshot
/// when the stream opens, then deltas that extend a note or reasoning segment and steps added or updated in
/// place.
public struct CodeLiveTimeline: Equatable, Sendable {
    /// The turn's entries as the server sent them, then the requests sent into the turn that it has not echoed yet.
    public var entries: [CodeTurnBlock] { confirmed + pendingInputs }
    private var confirmed: [CodeTurnBlock] = []
    /// Requests sent into the running turn, shown at once until the server's `user_input` for each arrives.
    private var pendingInputs: [CodeTurnBlock] = []
    /// The approval the turn waits on.
    public private(set) var approval: CodeApproval?
    /// The interactive Ask/Answer question card the turn waits on.
    public private(set) var question: CodeUserQuestion?

    public init() {}

    public mutating func apply(_ event: CodeStreamEvent) {
        switch event.type {
        case "snapshot":
            confirmed = event.message?.blocks ?? []
            for block in confirmed where block.kind == "user_input" {
                dropPendingInput(matching: block)
            }
            approval = event.approval
            question = event.question
        case "delta", "thinking":
            guard let segment = event.block, let delta = event.delta, !delta.isEmpty else { return }
            if let index = confirmed.lastIndex(where: { $0.id == segment.id }) {
                confirmed[index].content = (confirmed[index].content ?? "") + delta
            } else {
                closeTrailingOpenSegment()
                confirmed.append(CodeTurnBlock(id: segment.id, kind: segment.kind, content: delta, status: "running"))
            }
        case "tool_call", "terminal", "approval_required", "approval_decided", "question_required", "question_answered", "user_input", "html_preview", "secret_request", "secret_provided", "compaction":
            if let block = event.block {
                closeTrailingOpenSegment()
                upsert(block)
                if event.type == "user_input" {
                    dropPendingInput(matching: block)
                }
            }
            if event.type == "approval_required" {
                approval = event.approval
            } else if event.type == "approval_decided", approval?.id == event.approval?.id {
                approval = nil
            } else if event.type == "question_required" {
                question = event.question
            } else if event.type == "question_answered", question?.id == event.question?.id {
                question = nil
            }
        default:
            break
        }
    }

    /// Shows a request sent into the running turn before the server confirms it.
    public mutating func addPendingInput(id: String, content: String) {
        pendingInputs.append(CodeTurnBlock(id: id, kind: "user_input", content: content, status: "ok"))
    }

    /// Takes back a request the server did not take.
    public mutating func removePendingInput(id: String) {
        pendingInputs.removeAll { $0.id == id }
    }

    private mutating func dropPendingInput(matching block: CodeTurnBlock) {
        let content = (block.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = pendingInputs.firstIndex(where: { $0.content == content }) {
            pendingInputs.remove(at: index)
        }
    }

    private mutating func closeTrailingOpenSegment() {
        guard let lastIndex = confirmed.indices.last else { return }
        let last = confirmed[lastIndex]
        if last.status == "running" && (last.kind == "text" || last.kind == "thinking") {
            confirmed[lastIndex].status = "ok"
        }
    }

    private mutating func upsert(_ block: CodeTurnBlock) {
        if let index = confirmed.lastIndex(where: { $0.id == block.id }) {
            confirmed[index] = block
        } else {
            confirmed.append(block)
        }
    }
}
