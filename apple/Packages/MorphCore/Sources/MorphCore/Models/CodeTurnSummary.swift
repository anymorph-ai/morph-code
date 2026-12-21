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
    /// Historical turns recorded Gmail and Calendar steps under the coarse `"google"` OAuth provider; narrow those
    /// to `"gmail"` / `"google_calendar"` so turn headers, grouped summaries, and step rows show the specific icon.
    var provider: String? {
        if toolProvider == "morph", title?.contains(" · p:slack:") == true { return "slack" }
        guard let toolProvider, !toolProvider.isEmpty else {
            guard let name = toolName?.lowercased(), name.contains("morph-plugins") else { return nil }
            for id in ["github", "linear", "slack", "gmail", "vercel", "notion", "figma"] where name.contains("_\(id)_") {
                return id
            }
            return nil
        }
        if toolProvider.lowercased() == "google" {
            if Self.matchesService("Gmail", toolName: toolName, title: title) {
                return "gmail"
            }
            if Self.matchesService("Calendar", toolName: toolName, title: title) {
                return "google_calendar"
            }
        }
        return toolProvider
    }

    private static func matchesService(_ service: String, toolName: String?, title: String?) -> Bool {
        for label in [
            CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: title),
            CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: nil),
        ] where label == service || label.hasPrefix("\(service) · ") {
            return true
        }
        return false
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

    var stepVerb: String { toolRow?.action ?? CodeStepKind(block: self).verb }
    var stepRowDetail: String { toolRow?.target ?? conciseStepDetail }

    /// The service is already represented by a mark. Keep the operation and its target separate,
    /// including for wrapped plugin calls whose original action is only present in the title.
    fileprivate var toolRow: (action: String, target: String)? {
        guard kind == "tool_call" else { return nil }
        let name = toolName?.lowercased() ?? ""
        let label = conciseStepDetail
        if name == "write" || name == "write_file" { return ("Write", label) }
        if name == "read_thread" || name == "list_threads" { return ("Threads", label) }
        if name.hasPrefix("schedule_") { return ("Schedule", label) }
        guard let service = serviceName ?? (label.hasPrefix("Morph · ") ? "Morph" : nil) else { return nil }
        let parts = label.components(separatedBy: " · ")
        let prefixed = parts.first == service
        if prefixed && parts.count == 1 { return (service, "") }
        let operation = prefixed ? parts[1] : CodeTurnSummary.humanizeToolLabel(toolName: toolName, title: nil).components(separatedBy: " · ").last ?? ""
        let target = prefixed ? parts.dropFirst(2).joined(separator: " · ") : label
        let action: String
        switch operation.lowercased() {
        case "list checks", "get checks": action = "Checks"
        case "read social": action = "Social"
        case "create draft", "update draft": action = "Draft"
        case "create", "create page": action = service == "Space" ? "Write" : operation
        case "update", "update page": action = service == "Space" ? "Edit" : operation
        case "thread list", "list threads": action = "Threads"
        default:
            switch operation.split(separator: " ").first?.lowercased() {
            case "read", "get", "fetch": action = "Read"
            case "search", "find": action = "Search"
            case "send", "post": action = "Send"
            case "archive": action = "Archive"
            case "upload": action = "Upload"
            case "react": action = "React"
            case "merge": action = "Merge"
            default: action = operation.isEmpty ? service : operation
            }
        }
        return (action, target)
    }
}

extension CodeTurnBlock {
    /// Whether a message the member sent into the turn has anything to show: words, a picture or a quote.
    public var isUserInputShown: Bool {
        (content?.hasNonWhitespaceContent ?? false)
            || !(images ?? []).isEmpty
            || !quotedPassages.isEmpty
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
    /// Where the context was compacted mid-turn, drawn as a divider between the work before and after it.
    case compaction(CodeTurnBlock)
    /// Where the model or effort switched mid-turn, drawn as a divider between the work before and after it.
    case modelSwitch(CodeTurnBlock)

    public var id: String {
        switch self {
        case .note(let block), .thinking(let block), .approval(let block), .question(let block), .userInput(let block),
             .compaction(let block), .modelSwitch(let block):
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
    public let liveImages: [CodeTurnBlock]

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
        secretRequests: [CodeTurnBlock],
        liveImages: [CodeTurnBlock] = []
    ) {
        self.feedItems = feedItems
        self.isStreamingText = isStreamingText
        self.htmlPreviews = htmlPreviews
        self.secretRequests = secretRequests
        self.liveImages = liveImages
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
            // Web operations have their own clauses below.
            if kind == .web { continue }
            if let service = integrationDisplayName(for: step) {
                integrationStepIDs.insert(step.id)
                if !integrationNames.contains(service) {
                    integrationNames.append(service)
                }
            }
        }

        let byKind = Dictionary(grouping: steps.filter { !integrationStepIDs.contains($0.id) }) { CodeStepKind(block: $0) }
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
            let reads = webs.filter { $0.toolName?.hasSuffix("web_scrape") == true }.count
            let searches = webs.count - reads
            if searches > 0 { clauses.append(searches == 1 ? L("searched the web") : L("ran %@ web searches", searches)) }
            if reads > 0 { clauses.append(reads == 1 ? L("read 1 web page") : L("read %@ web pages", reads)) }
        }
        if let browsers = byKind[.browser] {
            clauses.append(browsers.count == 1 ? L("used browser") : L("ran %@ browser steps", browsers.count))
        }
        if let agents = byKind[.agent] {
            clauses.append(agents.count == 1 ? L("ran 1 subagent") : L("ran %@ subagents", agents.count))
        }
        if let others = byKind[.other] {
            clauses.append(others.count == 1 ? L("performed 1 other action") : L("performed %@ other actions", others.count))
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
    static let serviceNames = ["GitHub", "Linear", "Slack", "Gmail", "Calendar", "Notion", "Cloudflare", "Vercel", "Figma"]

    /// The service behind a provider id from the server.
    static func serviceName(provider: String) -> String? {
        switch provider.lowercased() {
        case "vercel": return "Vercel"
        case "figma": return "Figma"
        case "github": return "GitHub"
        case "linear": return "Linear"
        case "slack": return "Slack"
        case "gmail": return "Gmail"
        case "google_calendar", "googlecalendar", "calendar": return "Calendar"
        case "google": return "Google"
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
        if let row = step.toolRow {
            let status: String
            switch (step.provider, row.action) {
            case (_, "Code Search"): status = L("Searching code")
            case (_, "Docs"): status = L("Checking documentation")
            case ("gmail", "Search"): status = L("Searching mail")
            case ("gmail", "Read"): status = L("Reading mail")
            case ("slack", "Read"), ("morph", "Read"): status = L("Reading messages")
            case ("slack", "Search"), ("morph", "Search"): status = L("Searching messages")
            case ("space", "Search"): status = L("Searching documents")
            case ("space", "Read"): status = L("Reading document")
            case (_, "Read"): status = L("Reading")
            case (_, "Search"), (_, "Repos"): status = L("Searching")
            case (_, "Send"): status = L("Sending…")
            case (_, "Draft"), (_, "Write"): status = L("Writing")
            case (_, "Edit"): status = L("Editing")
            case (_, "Checks"): status = L("Checking")
            default: status = row.action
            }
            return row.target.isEmpty ? status : "\(status) · \(row.target)"
        }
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
        if let last = entries.last(where: { $0.kind != "local_approval" && $0.kind != "question" && $0.kind != "html_preview" && $0.kind != "secret_request" && $0.kind != "image" && $0.kind != "artifact" }) {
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
        let liveImages = entries.filter {
            $0.kind == "image"
                || $0.artifactKind == "image"
                || ($0.kind == "artifact" && ($0.mimeType?.lowercased().hasPrefix("image/") ?? false))
        }

        let trailingContent = entries.last {
            $0.kind != "html_preview"
                && $0.kind != "secret_request"
                && $0.kind != "local_approval"
                && $0.kind != "question"
                && $0.kind != "image"
                && $0.kind != "artifact"
        }
        let isStreamingText = trailingContent?.kind == "text"
            && (trailingContent?.content?.hasNonWhitespaceContent ?? false)

        // Decisions belong in the finished work log, not a second row flashing below the card.
        let feedItems = workItems(entries, includeApprovalDecisions: false)

        return CodeLiveTurnLayout(
            feedItems: feedItems,
            isStreamingText: isStreamingText,
            htmlPreviews: htmlPreviews,
            secretRequests: secretRequests,
            liveImages: liveImages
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
            ("vercel_", "Vercel"),
            ("figma_", "Figma"),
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
            let action = sentenceCaseIdentifier(String(extracted.dropFirst(prefix.count)))
            if action.isEmpty { return service }
            return "\(service) · \(action)"
        }
        return sentenceCaseIdentifier(extracted)
    }

    private static func sentenceCaseIdentifier(_ raw: String) -> String {
        let spaced = raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spaced.isEmpty else { return "" }
        let chars = Array(spaced)
        var split = ""
        for i in chars.indices {
            let ch = chars[i]
            if i > 0 && ch.isUppercase {
                let prev = chars[i - 1]
                let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    split.append(" ")
                }
            }
            split.append(ch)
        }
        let words = split.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return "" }
        return words.enumerated().map { idx, word in
            let isAcronym = word.count > 1 && word == word.uppercased() && word != word.lowercased()
            if isAcronym { return word }
            let lower = word.lowercased()
            return idx == 0 ? capitalizeFirst(lower) : lower
        }.joined(separator: " ")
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

    /// A stored block can still say pending after the actionable request has been removed.
    /// Only plans carry the full review content in the block itself.
    public static func showsApprovalCard(_ block: CodeTurnBlock, approvals: [CodeApproval]) -> Bool {
        guard block.status == "pending", let id = block.approvalId else { return false }
        if let request = approvals.first(where: { $0.id == id }) { return request.status == "pending" }
        return block.actionKind == "plan_approval"
    }

    /// A turn's work log: commentary notes, approval decisions, Q&A records, and steered inputs in order, with each
    /// run of consecutive steps merged into one group. Internal `thinking` blocks are omitted (matching Codex UI) so
    /// hidden reasoning never splits consecutive tool steps. Replies stored before the answer moved out of the blocks
    /// also kept it as a text block; that copy of answer is left out, as are cards (images, files, pending approvals)
    /// and old patches.
    public static func workItems(_ entries: [CodeTurnBlock], answer: String = "", includeApprovalDecisions: Bool = true) -> [CodeWorkItem] {
        let hasAnswer = answer.hasNonWhitespaceContent
        let storedAnswer = hasAnswer ? answer.trimmingCharacters(in: .whitespacesAndNewlines) : ""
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
            switch block.kind {
            case "text":
                guard let raw = block.content, raw.hasNonWhitespaceContent else { break }
                if hasAnswer {
                    if raw.isByteEqual(to: storedAnswer) { break }
                    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isByteEqual(to: storedAnswer) { break }
                }
                closeSteps()
                items.append(.note(block))
            case "thinking":
                // Raw reasoning stays out of the work log (liveStatus surfaces the active heading) so it never splits consecutive steps.
                break
            case "local_approval" where includeApprovalDecisions && block.status != "pending":
                closeSteps()
                items.append(.approval(block))
            case "question" where block.status != "pending":
                closeSteps()
                items.append(.question(block))
            case "secret_request" where block.status != "pending" && block.status != "running" && block.status != nil:
                closeSteps()
                items.append(.question(block))
            case "compaction" where !block.isRunning:
                // A divider in its place in the timeline, so it sits between the work before and after it.
                closeSteps()
                items.append(.compaction(block))
            case "model_switch" where block.modelSwitch != nil:
                closeSteps()
                items.append(.modelSwitch(block))
            case "html_preview", "compaction", "model_switch":
                // Rendered inline as a visual card; a running compaction shows only in the live status line.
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
            if before.kind == "text", (before.content?.hasNonWhitespaceContent ?? false) {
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
        case "model_switch":
            return L("Switching model..")
        default:
            return L("Working..")
        }
    }

    /// Concise single-line label for a context compaction divider, matching Codex/Claude/Antigravity UI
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
        return "\(count)"
    }

    /// A short title for streamed reasoning: its latest "**Heading**" line, the way Codex titles what it thinks
    /// about, or else its first line. Nil while there is no text.
    public static func thinkingTitle(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let utf8 = text.utf8
        @inline(__always)
        func trimmedBounds(_ rawStart: String.Index, _ rawEnd: String.Index) -> (String.Index, String.Index)? {
            var s = rawStart
            var e = rawEnd
            while s < e {
                let b = utf8[s]
                if b == 0x20 || b == 0x09 || b == 0x0D {
                    s = utf8.index(after: s)
                } else if b >= 0x80 {
                    // Trim any non-ASCII leading whitespace (e.g. NBSP/ideographic space) via scalars.
                    let scalarIdx = s.samePosition(in: text.unicodeScalars) ?? text.unicodeScalars.startIndex
                    if text.unicodeScalars[scalarIdx].properties.isWhitespace {
                        s = text.unicodeScalars.index(after: scalarIdx).samePosition(in: utf8) ?? e
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            while e > s {
                let prev = utf8.index(before: e)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 || b == 0x0D {
                    e = prev
                } else if b >= 0x80 {
                    var lead = prev
                    while lead > s && (utf8[lead] & 0xC0) == 0x80 {
                        lead = utf8.index(before: lead)
                    }
                    if let scalarIdx = lead.samePosition(in: text.unicodeScalars),
                       text.unicodeScalars[scalarIdx].properties.isWhitespace {
                        e = lead
                    } else {
                        break
                    }
                } else {
                    break
                }
            }
            return s < e ? (s, e) : nil
        }

        // Scan backwards over UTF-8 lines to find the last `**...**` heading with zero per-line allocations.
        var lineEnd = utf8.endIndex
        while lineEnd > utf8.startIndex {
            var lineStart = lineEnd
            while lineStart > utf8.startIndex {
                let prev = utf8.index(before: lineStart)
                if utf8[prev] == 0x0A {
                    break
                }
                lineStart = prev
            }
            if let (s, e) = trimmedBounds(lineStart, lineEnd) {
                let byteLen = utf8.distance(from: s, to: e)
                if byteLen > 4 {
                    let s1 = utf8.index(after: s)
                    let e1 = utf8.index(before: e)
                    let e2 = utf8.index(before: e1)
                    if utf8[s] == 0x2A && utf8[s1] == 0x2A && utf8[e2] == 0x2A && utf8[e1] == 0x2A {
                        let innerStart = utf8.index(after: s1)
                        return String(text[innerStart..<e2])
                    }
                }
            }
            if lineStart == utf8.startIndex { break }
            lineEnd = utf8.index(before: lineStart)
        }

        // Fallback: scan forward to the first non-empty trimmed line.
        var scan = utf8.startIndex
        while scan < utf8.endIndex {
            var nextEnd = scan
            while nextEnd < utf8.endIndex && utf8[nextEnd] != 0x0A {
                nextEnd = utf8.index(after: nextEnd)
            }
            if let (s, e) = trimmedBounds(scan, nextEnd) {
                let slice = text[s..<e]
                let cleaned = slice.contains("**") ? slice.replacingOccurrences(of: "**", with: "") : String(slice)
                return cleaned.count > 80 ? String(cleaned.prefix(80)) + "…" : cleaned
            }
            if nextEnd == utf8.endIndex { break }
            scan = utf8.index(after: nextEnd)
        }
        return nil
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
        return minutes == 0 ? L("%@h", total / 3600) : L("%1$@h %2$@m", total / 3600, minutes)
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

/// Controls when a live streaming turn publishes timeline changes to SwiftUI.
/// Leading-edge transitions (first thinking/delta chunk, new timeline entries, interactive control events,
/// or updates arriving after `minInterval`) publish immediately with 0ms artificial delay; rapid follow-up
/// deltas on the same entry coalesce onto a ~30fps (`minInterval = 0.033s`) trailing cadence.
public struct CodeLivePublishGate: Sendable, Equatable {
    public let minInterval: TimeInterval
    public private(set) var lastPublishedAt: Date?

    private static let immediateEventTypes: Set<String> = [
        "snapshot",
        "approval_required",
        "approval_decided",
        "question_required",
        "question_answered",
        "user_input",
        "secret_request",
        "secret_provided",
        "compaction",
        "model_switch",
    ]

    public init(minInterval: TimeInterval = 0.033) {
        self.minInterval = max(0, minInterval)
    }

    public func shouldPublishImmediately(
        eventType: String,
        previousEntryCount: Int,
        newEntryCount: Int,
        now: Date
    ) -> Bool {
        if Self.immediateEventTypes.contains(eventType) {
            return true
        }
        if newEntryCount != previousEntryCount {
            return true
        }
        guard let last = lastPublishedAt else {
            return true
        }
        return now.timeIntervalSince(last) >= minInterval
    }

    public func remainingDelay(at now: Date) -> TimeInterval {
        guard let last = lastPublishedAt else { return 0 }
        return max(0, minInterval - now.timeIntervalSince(last))
    }

    public mutating func recordPublish(at now: Date) {
        lastPublishedAt = now
    }
}

/// A running turn's timeline rebuilt from its stream, entry for entry as the server records it: a snapshot
/// when the stream opens, then deltas that extend a note or reasoning segment and steps added or updated in
/// place.
public struct CodeLiveTimeline: Equatable, Sendable {
    /// The turn's entries as the server sent them, then the requests sent into the turn that it has not echoed yet.
    public var entries: [CodeTurnBlock] { pendingInputs.isEmpty ? confirmed : confirmed + pendingInputs }
    /// Zero-allocation total entry count (`confirmed.count + pendingInputs.count`).
    public var entryCount: Int { confirmed.count + pendingInputs.count }
    private var confirmed: [CodeTurnBlock] = []
    /// O(1) lookup of each confirmed block's latest index by `id`.
    private var indexById: [String: Int] = [:]
    /// Requests sent into the running turn, shown at once until the server's `user_input` for each arrives.
    private var pendingInputs: [CodeTurnBlock] = []
    private var serverApproval: CodeApproval?
    private var dismissedApprovalIDs: Set<String> = []

    /// Keep the server's request for rollback, but don't let another publish or snapshot reopen it.
    public var approval: CodeApproval? {
        guard let serverApproval, serverApproval.status == "pending",
              !dismissedApprovalIDs.contains(serverApproval.id) else { return nil }
        return serverApproval
    }

    public mutating func dismissApproval(id: String) {
        dismissedApprovalIDs.insert(id)
    }

    public mutating func undoApprovalDismissal(id: String) {
        dismissedApprovalIDs.remove(id)
    }
    /// The interactive Ask/Answer question card the turn waits on.
    public private(set) var question: CodeUserQuestion?

    public init() {}

    public static func == (lhs: CodeLiveTimeline, rhs: CodeLiveTimeline) -> Bool {
        lhs.confirmed == rhs.confirmed
            && lhs.pendingInputs == rhs.pendingInputs
            && lhs.serverApproval == rhs.serverApproval
            && lhs.dismissedApprovalIDs == rhs.dismissedApprovalIDs
            && lhs.question == rhs.question
    }

    public mutating func apply(_ event: CodeStreamEvent) {
        switch event.type {
        case "snapshot":
            confirmed = event.message?.blocks ?? []
            indexById.removeAll(keepingCapacity: true)
            indexById.reserveCapacity(confirmed.count)
            for (idx, block) in confirmed.enumerated() {
                indexById[block.id] = idx
                if block.kind == "user_input" {
                    dropPendingInput(matching: block)
                }
            }
            serverApproval = event.approval
            question = event.question
        case "delta", "thinking":
            guard let segment = event.block, let delta = event.delta, !delta.isEmpty else { return }
            if let index = indexById[segment.id], index < confirmed.count, confirmed[index].id == segment.id {
                if confirmed[index].content != nil {
                    confirmed[index].content!.append(delta)
                } else {
                    confirmed[index].content = delta
                }
            } else {
                closeTrailingOpenSegment()
                let newIndex = confirmed.count
                confirmed.append(CodeTurnBlock(id: segment.id, kind: segment.kind, content: delta, status: "running"))
                indexById[segment.id] = newIndex
            }
        case "tool_call", "terminal", "approval_required", "approval_decided", "question_required", "question_answered", "user_input", "html_preview", "secret_request", "secret_provided", "compaction", "model_switch", "image", "artifact":
            if let block = event.block {
                closeTrailingOpenSegment()
                upsert(block)
                if event.type == "user_input" {
                    dropPendingInput(matching: block)
                }
            }
            if event.type == "approval_required" {
                serverApproval = event.approval
            } else if event.type == "approval_decided", serverApproval?.id == event.approval?.id {
                serverApproval = nil
            } else if event.type == "question_required" {
                question = event.question
            } else if event.type == "question_answered", question?.id == event.question?.id {
                question = nil
            }
        default:
            break
        }
    }

    /// Shows a request sent into the running turn, with the passages it quotes, before the server confirms it.
    public mutating func addPendingInput(id: String, content: String, quotes: [CodeQuote] = []) {
        let quoteBlocks = quotes.map {
            CodeTurnBlock(
                id: $0.id,
                kind: "quote",
                content: $0.text,
                status: "ok",
                sourceMessageId: $0.sourceMessageId,
                sourceKind: $0.sourceKind,
                sourceBlockId: $0.sourceBlockId,
                sourceSegmentId: $0.sourceSegmentId,
                sourceUtf16Start: $0.sourceUtf16Start,
                sourceUtf16Length: $0.sourceUtf16Length
            )
        }
        pendingInputs.append(CodeTurnBlock(
            id: id,
            kind: "user_input",
            content: content,
            status: "ok",
            quotes: quoteBlocks.isEmpty ? nil : quoteBlocks
        ))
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
        if let index = indexById[block.id], index < confirmed.count, confirmed[index].id == block.id {
            confirmed[index] = block
        } else {
            let newIndex = confirmed.count
            confirmed.append(block)
            indexById[block.id] = newIndex
        }
    }
}

// MARK: - Cached Turn Work-Log & Step Row Derived Metadata

/// Precomputed display metadata for a single step row in a Morph Code turn's work log or live timeline.
public struct CodeStepRowDisplay: Equatable, Sendable, Identifiable {
    public var id: String { blockId }
    public let blockId: String
    public let kind: CodeStepKind
    public let provider: String?
    public let serviceName: String?
    public let stepVerb: String
    public let conciseDetail: String
    public let stepRowDetail: String
    public let isRunning: Bool
    public let isFailed: Bool

    public init(block: CodeTurnBlock) {
        let kind = CodeStepKind(block: block)
        let provider = block.provider
        let serviceName = block.serviceName
        let concise = block.conciseStepDetail
        let row = block.toolRow
        self.blockId = block.id
        self.kind = kind
        self.provider = provider
        self.serviceName = serviceName
        self.stepVerb = row?.action ?? kind.verb
        self.conciseDetail = concise
        self.stepRowDetail = row?.target ?? concise
        self.isRunning = block.isRunning
        self.isFailed = block.isFailed
    }
}

/// Precomputed summary & per-step metadata for one grouped run of consecutive tool steps.
public struct CodeStepGroupDerived: Equatable, Sendable, Identifiable {
    public let id: String
    public let groupedSummary: String
    public let stepSummary: String
    public let providers: [String]
    public let stepDisplays: [CodeStepRowDisplay]

    public init(
        id: String,
        groupedSummary: String,
        stepSummary: String,
        providers: [String],
        stepDisplays: [CodeStepRowDisplay]
    ) {
        self.id = id
        self.groupedSummary = groupedSummary
        self.stepSummary = stepSummary
        self.providers = providers
        self.stepDisplays = stepDisplays
    }
}

/// Precomputed work-log items, grouped summaries, providers, and step-row display metadata for a turn.
public struct CodeTurnDerived: Equatable, Sendable {
    public let workItems: [CodeWorkItem]
    public let stepGroupsByItemId: [String: CodeStepGroupDerived]
    public let providers: [String]
    public let stepDisplaysByBlockId: [String: CodeStepRowDisplay]

    public init(
        workItems: [CodeWorkItem],
        stepGroupsByItemId: [String: CodeStepGroupDerived],
        providers: [String],
        stepDisplaysByBlockId: [String: CodeStepRowDisplay]
    ) {
        self.workItems = workItems
        self.stepGroupsByItemId = stepGroupsByItemId
        self.providers = providers
        self.stepDisplaysByBlockId = stepDisplaysByBlockId
    }

    public func stepGroup(for itemId: String) -> CodeStepGroupDerived? {
        stepGroupsByItemId[itemId]
    }

    public func stepDisplay(for blockId: String) -> CodeStepRowDisplay? {
        stepDisplaysByBlockId[blockId]
    }
}

/// Thread-safe bounded LRU cache for derived Morph Code turn work-log structures (`workItems`,
/// `groupedSummary`, `providers`, and `CodeStepRowDisplay`), avoiding repeated shell tokenization and
/// provider/service classification on every SwiftUI body evaluation.
public final class CodeTurnDerivedCache: @unchecked Sendable {
    public static let shared = CodeTurnDerivedCache()

    private struct TurnKey: Hashable {
        let messageId: String
        let languageCode: String
        let answerUTF8Count: Int
        let answerDigest: UInt64
        let blocksCount: Int
        let blocksDigest: UInt64
    }

    private struct StepsKey: Hashable {
        let languageCode: String
        let count: Int
        let digest: UInt64
    }

    private struct StepKey: Hashable {
        let languageCode: String
        let digest: UInt64
    }

    private struct CacheEntry<Value> {
        let value: Value
        var lastUsed: UInt64
    }

    private let lock = NSLock()
    private var turnEntries: [TurnKey: CacheEntry<CodeTurnDerived>] = [:]
    private var summaryEntries: [StepsKey: CacheEntry<String>] = [:]
    private var providersEntries: [StepsKey: CacheEntry<[String]>] = [:]
    private var stepDisplayEntries: [StepKey: CacheEntry<CodeStepRowDisplay>] = [:]
    private var tick: UInt64 = 0
    private let maxEntries: Int

    public init(maxEntries: Int = 1024) {
        self.maxEntries = max(16, maxEntries)
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return turnEntries.count
    }

    public func derived(
        for message: CodeMessage,
        languageCode: String = MorphLocalization.activeCode
    ) -> CodeTurnDerived {
        derived(
            messageId: message.id,
            blocks: message.blocks ?? [],
            answer: message.content,
            languageCode: languageCode
        )
    }

    public func derived(
        messageId: String,
        blocks: [CodeTurnBlock],
        answer: String = "",
        languageCode: String = MorphLocalization.activeCode
    ) -> CodeTurnDerived {
        let answerCount = answer.utf8.count
        let key = TurnKey(
            messageId: messageId,
            languageCode: languageCode,
            answerUTF8Count: answerCount,
            answerDigest: answerCount > 0 ? Self.fastTextFingerprint(answer) : 0,
            blocksCount: blocks.count,
            blocksDigest: Self.digestBlocks(blocks)
        )

        lock.lock()
        if var hit = turnEntries[key] {
            tick &+= 1
            hit.lastUsed = tick
            turnEntries[key] = hit
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        let workItems = CodeTurnSummary.workItems(blocks, answer: answer)
        var stepGroups: [String: CodeStepGroupDerived] = [:]
        var allProviders: [String] = []
        var seenProviders = Set<String>()
        var displaysByBlockId: [String: CodeStepRowDisplay] = [:]

        for item in workItems {
            guard case .steps(let steps) = item else { continue }
            var displays: [CodeStepRowDisplay] = []
            displays.reserveCapacity(steps.count)
            var groupProviders: [String] = []
            var seenGroupProviders = Set<String>()

            for step in steps {
                let display = CodeStepRowDisplay(block: step)
                displays.append(display)
                displaysByBlockId[step.id] = display
                if let p = display.provider {
                    if seenGroupProviders.insert(p).inserted {
                        groupProviders.append(p)
                    }
                    if seenProviders.insert(p).inserted {
                        allProviders.append(p)
                    }
                }
            }
            let derivedGroup = CodeStepGroupDerived(
                id: item.id,
                groupedSummary: CodeTurnSummary.groupedSummary(steps),
                stepSummary: CodeTurnSummary.stepSummary(steps),
                providers: groupProviders,
                stepDisplays: displays
            )
            stepGroups[item.id] = derivedGroup
        }

        let value = CodeTurnDerived(
            workItems: workItems,
            stepGroupsByItemId: stepGroups,
            providers: allProviders,
            stepDisplaysByBlockId: displaysByBlockId
        )

        lock.lock()
        if let existing = turnEntries[key] {
            lock.unlock()
            return existing.value
        }
        if turnEntries.count >= maxEntries {
            Self.evictQuarter(from: &turnEntries, maxEntries: maxEntries)
        }
        tick &+= 1
        turnEntries[key] = CacheEntry(value: value, lastUsed: tick)
        lock.unlock()
        return value
    }

    public func groupedSummary(
        for steps: [CodeTurnBlock],
        languageCode: String = MorphLocalization.activeCode
    ) -> String {
        guard !steps.isEmpty else { return "" }
        let key = StepsKey(languageCode: languageCode, count: steps.count, digest: Self.digestBlocks(steps))
        lock.lock()
        if var hit = summaryEntries[key] {
            tick &+= 1
            hit.lastUsed = tick
            summaryEntries[key] = hit
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        let value = CodeTurnSummary.groupedSummary(steps)
        lock.lock()
        if summaryEntries.count >= maxEntries {
            Self.evictQuarter(from: &summaryEntries, maxEntries: maxEntries)
        }
        tick &+= 1
        summaryEntries[key] = CacheEntry(value: value, lastUsed: tick)
        lock.unlock()
        return value
    }

    public func providers(for steps: [CodeTurnBlock]) -> [String] {
        guard !steps.isEmpty else { return [] }
        let key = StepsKey(languageCode: "", count: steps.count, digest: Self.digestBlocks(steps))
        lock.lock()
        if var hit = providersEntries[key] {
            tick &+= 1
            hit.lastUsed = tick
            providersEntries[key] = hit
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        let value = CodeTurnSummary.providers(steps)
        lock.lock()
        if providersEntries.count >= maxEntries {
            Self.evictQuarter(from: &providersEntries, maxEntries: maxEntries)
        }
        tick &+= 1
        providersEntries[key] = CacheEntry(value: value, lastUsed: tick)
        lock.unlock()
        return value
    }

    public func stepRowDisplay(
        for block: CodeTurnBlock,
        languageCode: String = MorphLocalization.activeCode
    ) -> CodeStepRowDisplay {
        let key = StepKey(languageCode: languageCode, digest: Self.digestSingleBlock(block, seed: MorphCatalogSearch.fnv1a64OffsetBasis))
        lock.lock()
        if var hit = stepDisplayEntries[key] {
            tick &+= 1
            hit.lastUsed = tick
            stepDisplayEntries[key] = hit
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        let value = CodeStepRowDisplay(block: block)
        lock.lock()
        if stepDisplayEntries.count >= maxEntries * 2 {
            Self.evictQuarter(from: &stepDisplayEntries, maxEntries: maxEntries * 2)
        }
        tick &+= 1
        stepDisplayEntries[key] = CacheEntry(value: value, lastUsed: tick)
        lock.unlock()
        return value
    }

    public func clear() {
        lock.lock()
        turnEntries.removeAll()
        summaryEntries.removeAll()
        providersEntries.removeAll()
        stepDisplayEntries.removeAll()
        lock.unlock()
    }

    private static func evictQuarter<K: Hashable, V>(from dict: inout [K: CacheEntry<V>], maxEntries: Int) {
        let evictCount = max(1, maxEntries / 4)
        let oldest = dict.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(evictCount)
        for (stale, _) in oldest {
            dict.removeValue(forKey: stale)
        }
    }

    /// O(1) structural text fingerprint: hashes exact UTF-8 byte count plus full bytes for short strings (<= 128B)
    /// or first 64 + middle 16 + last 64 bytes for longer strings so SwiftUI body passes never hash megabytes of text.
    private static func fastTextFingerprint(
        _ text: String,
        seed: UInt64 = MorphCatalogSearch.fnv1a64OffsetBasis
    ) -> UInt64 {
        let prime = MorphCatalogSearch.fnv1a64Prime
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf -> UInt64 in
            let n = buf.count
            var h = MorphCatalogSearch.fnv1a64Combine(seed, value: UInt64(n))
            if n <= 128 {
                for i in 0..<n {
                    h ^= UInt64(buf[i])
                    h &*= prime
                }
            } else {
                for i in 0..<64 {
                    h ^= UInt64(buf[i])
                    h &*= prime
                }
                let midStart = (n / 2) - 8
                for i in midStart..<(midStart + 16) {
                    h ^= UInt64(buf[i])
                    h &*= prime
                }
                for i in (n - 64)..<n {
                    h ^= UInt64(buf[i])
                    h &*= prime
                }
            }
            return h
        }) {
            return fast
        }
        let utf8 = text.utf8
        let n = utf8.count
        var h = MorphCatalogSearch.fnv1a64Combine(seed, value: UInt64(n))
        if n <= 128 {
            for b in utf8 {
                h ^= UInt64(b)
                h &*= prime
            }
        } else {
            var idx = utf8.startIndex
            for _ in 0..<64 {
                h ^= UInt64(utf8[idx])
                h &*= prime
                idx = utf8.index(after: idx)
            }
            var tailIdx = utf8.index(utf8.endIndex, offsetBy: -64)
            for _ in 0..<64 {
                h ^= UInt64(utf8[tailIdx])
                h &*= prime
                tailIdx = utf8.index(after: tailIdx)
            }
        }
        return h
    }

    private static func digestBlocks(_ blocks: [CodeTurnBlock]) -> UInt64 {
        var h = MorphCatalogSearch.fnv1a64OffsetBasis
        for block in blocks {
            h = digestSingleBlock(block, seed: h)
        }
        return h
    }

    private static func digestSingleBlock(_ block: CodeTurnBlock, seed: UInt64) -> UInt64 {
        var h = MorphCatalogSearch.fnv1a64(block.id, seed: seed)
        h = MorphCatalogSearch.fnv1a64Combine(h, value: 0x1F)
        h = MorphCatalogSearch.fnv1a64(block.kind, seed: h)
        if let status = block.status {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 1)
            h = MorphCatalogSearch.fnv1a64(status, seed: h)
        }
        if let toolKind = block.toolKind {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 2)
            h = MorphCatalogSearch.fnv1a64(toolKind, seed: h)
        }
        if let toolName = block.toolName {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 3)
            h = MorphCatalogSearch.fnv1a64(toolName, seed: h)
        }
        if let toolProvider = block.toolProvider {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 4)
            h = MorphCatalogSearch.fnv1a64(toolProvider, seed: h)
        }
        if let title = block.title {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 5)
            h = fastTextFingerprint(title, seed: h)
        }
        if let filePath = block.filePath {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 6)
            h = MorphCatalogSearch.fnv1a64(filePath, seed: h)
        }
        if let command = block.command {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 7)
            h = fastTextFingerprint(command, seed: h)
        }
        if let exitCode = block.exitCode {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 8)
            h = MorphCatalogSearch.fnv1a64Combine(h, value: UInt64(bitPattern: Int64(exitCode)))
        }
        if let content = block.content, !content.isEmpty {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 9)
            h = fastTextFingerprint(content, seed: h)
        }
        if block.modelSwitch != nil {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: 10)
        }
        if !(block.images ?? []).isEmpty {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: UInt64(block.images?.count ?? 0) &+ 11)
        }
        if !(block.quotes ?? []).isEmpty {
            h = MorphCatalogSearch.fnv1a64Combine(h, value: UInt64(block.quotes?.count ?? 0) &+ 12)
        }
        return h
    }
}
