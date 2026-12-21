import Foundation

/// A `/` command in the Morph Code composer: a built-in mode, effort, action, workflow, or discovered skill.
public struct MorphCodeSlashCommand: Identifiable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case accessMode(CodeAccessMode)
        case effort(CodeReasoningEffort)
        case compact
        case loop
        case memory
        case review
        case clear
        case diff
        case terminal
        case fork
        case newThread
        case sideChat
        case workflow(String)
        case skill(CodeSkillItem)
    }

    public let id: String
    public let command: String
    public let title: String
    public let detail: String
    public let icon: String
    public let action: Action

    public init(
        id: String,
        command: String,
        title: String,
        detail: String,
        icon: String,
        action: Action
    ) {
        self.id = id
        self.command = command
        self.title = title
        self.detail = detail
        self.icon = icon
        self.action = action
    }

    public enum Section: String, CaseIterable, Equatable, Hashable, Sendable {
        case mode
        case effort
        case thread
        case workflows
        case skills

        public var title: String {
            switch self {
            case .mode: return L("Mode")
            case .effort: return L("Effort")
            case .thread: return L("Thread")
            case .workflows: return L("Workflows")
            case .skills: return L("Skills")
            }
        }
    }

    public struct SectionHeader: Equatable, Sendable {
        public let section: Section
        public let count: Int
        public let showDivider: Bool

        public init(section: Section, count: Int, showDivider: Bool) {
            self.section = section
            self.count = count
            self.showDivider = showDivider
        }
    }

    public var isSkill: Bool {
        if case .skill = action { return true }
        return false
    }

    public var section: Section {
        switch action {
        case .accessMode:
            return .mode
        case .effort:
            return .effort
        case .compact, .loop, .memory, .review, .clear, .diff, .terminal, .fork, .sideChat, .newThread:
            return .thread
        case .workflow:
            return .workflows
        case .skill:
            return .skills
        }
    }

    private struct IndexedBuiltIn: Sendable {
        let item: MorphCodeSlashCommand
        let lowerCommand: String
        let lowerBody: String
        let lowerTitle: String
        let lowerDetail: String
    }

    private struct BuiltInCatalog: Sendable {
        let commands: [MorphCodeSlashCommand]
        let indexed: [IndexedBuiltIn]
        let takenIds: Set<String>
    }

    private static let enStringsTable: [String: String] = MorphLocalization.stringsTable(for: "en") ?? [:]
    private static let koStringsTable: [String: String] = MorphLocalization.stringsTable(for: "ko") ?? [:]
    private static let enBuiltInCatalog: BuiltInCatalog = buildBuiltInCatalog(code: "en")
    private static let koBuiltInCatalog: BuiltInCatalog = buildBuiltInCatalog(code: "ko")

    private static func buildBuiltInCatalog(code: String) -> BuiltInCatalog {
        let primary = code == "ko" ? koStringsTable : enStringsTable
        @inline(__always)
        func lookup(_ key: String) -> String {
            primary[key] ?? enStringsTable[key] ?? key
        }
        let commands: [MorphCodeSlashCommand] = [
            // Mode
            MorphCodeSlashCommand(id: "plan", command: "/plan", title: lookup("Plan Mode"), detail: lookup("Read-only analysis and planning; implement after approval"), icon: "list.bullet.clipboard", action: .accessMode(.plan)),
            MorphCodeSlashCommand(id: "default", command: "/default", title: lookup("Default Permission Mode"), detail: lookup("Ask for approval before running risky actions"), icon: "checkmark.shield", action: .accessMode(.defaultPermissions)),
            MorphCodeSlashCommand(id: "full", command: "/full", title: lookup("Full Access Mode"), detail: lookup("Allow automatic execution within the workspace"), icon: "bolt", action: .accessMode(.fullAccess)),
            // Effort
            MorphCodeSlashCommand(id: "low", command: "/low", title: lookup("Reasoning Effort: Low"), detail: lookup("Fastest responses"), icon: "gauge.with.dots.needle.0percent", action: .effort(.low)),
            MorphCodeSlashCommand(id: "medium", command: "/medium", title: lookup("Reasoning Effort: Medium"), detail: lookup("Balanced speed and quality (default)"), icon: "gauge.with.dots.needle.33percent", action: .effort(.medium)),
            MorphCodeSlashCommand(id: "high", command: "/high", title: lookup("Reasoning Effort: High"), detail: lookup("Complex design and debugging"), icon: "gauge.with.dots.needle.50percent", action: .effort(.high)),
            MorphCodeSlashCommand(id: "xhigh", command: "/xhigh", title: lookup("Reasoning Effort: Extra High"), detail: lookup("More thorough than High"), icon: "gauge.with.dots.needle.67percent", action: .effort(.xhigh)),
            MorphCodeSlashCommand(id: "max", command: "/max", title: lookup("Reasoning Effort: Max"), detail: lookup("Maximum thoroughness"), icon: "gauge.with.dots.needle.100percent", action: .effort(.max)),
            // Thread
            MorphCodeSlashCommand(id: "compact", command: "/compact", title: lookup("Compact Thread"), detail: lookup("Summarize the thread to free up context"), icon: "arrow.down.right.and.arrow.up.left", action: .compact),
            MorphCodeSlashCommand(id: "review", command: "/review", title: lookup("Review Changes"), detail: lookup("Request a review of working tree or branch Diff"), icon: "checklist", action: .review),
            MorphCodeSlashCommand(id: "diff", command: "/diff", title: lookup("Changes (Git Diff)__v2"), detail: lookup("File and hunk diffs, staging, and commits"), icon: "doc.badge.gearshape", action: .diff),
            MorphCodeSlashCommand(id: "terminal", command: "/terminal", title: lookup("Interactive Terminal"), detail: lookup("Open a live PTY shell"), icon: "terminal", action: .terminal),
            MorphCodeSlashCommand(id: "fork", command: "/fork", title: lookup("Fork Thread"), detail: lookup("Duplicate into a new thread from here"), icon: "arrow.triangle.branch", action: .fork),
            MorphCodeSlashCommand(id: "side", command: "/side", title: lookup("Side Chat"), detail: lookup("Ask on the side without interrupting the thread · /side <question>"), icon: "bubble.left.and.bubble.right", action: .sideChat),
            MorphCodeSlashCommand(id: "btw", command: "/btw", title: lookup("Side Chat"), detail: lookup("Ask on the side without interrupting the thread · /btw <question>"), icon: "bubble.left.and.bubble.right", action: .sideChat),
            MorphCodeSlashCommand(id: "loop", command: "/loop", title: lookup("Repeat Loop"), detail: lookup("Run periodically · /loop 5m check CI · /loop stop"), icon: "repeat", action: .loop),
            MorphCodeSlashCommand(id: "memory", command: "/memory", title: lookup("Memory"), detail: lookup("Settings · /memory on|readonly|teamonly|off · remember · propose · forget · consolidate"), icon: "brain.head.profile", action: .memory),
            MorphCodeSlashCommand(id: "new", command: "/new", title: lookup("New Thread"), detail: lookup("Start a new thread in the current project"), icon: "plus.bubble", action: .newThread),
            MorphCodeSlashCommand(id: "clear", command: "/clear", title: lookup("New Thread"), detail: lookup("Start a new thread in the current project"), icon: "square.and.pencil", action: .clear),
            // Workflows
            MorphCodeSlashCommand(id: "goal", command: "/goal", title: lookup("Autonomous Run (Goal)"), detail: lookup("Iterate on fixes and verification until the goal is met and tests pass"), icon: "target", action: .workflow("/goal")),
            MorphCodeSlashCommand(id: "goal-status", command: "/goal status", title: lookup("Goal Status"), detail: lookup("Show the thread's persistent goal"), icon: "target", action: .workflow("/goal status")),
            MorphCodeSlashCommand(id: "goal-pause", command: "/goal pause", title: lookup("Pause Goal"), detail: lookup("Stop iterating toward the goal for now"), icon: "pause", action: .workflow("/goal pause")),
            MorphCodeSlashCommand(id: "goal-resume", command: "/goal resume", title: lookup("Resume Goal"), detail: lookup("Continue iterating toward the goal"), icon: "play", action: .workflow("/goal resume")),
            MorphCodeSlashCommand(id: "goal-done", command: "/goal done", title: lookup("Complete Goal"), detail: lookup("Mark the goal as met"), icon: "checkmark", action: .workflow("/goal done")),
            MorphCodeSlashCommand(id: "goal-clear", command: "/goal clear", title: lookup("Clear Goal"), detail: lookup("Remove the thread's goal"), icon: "xmark", action: .workflow("/goal clear")),
            MorphCodeSlashCommand(id: "grill-me", command: "/grill-me", title: lookup("Design Interview (Grill Me)"), detail: lookup("Finalize the spec by walking through key design decisions and trade-offs one by one"), icon: "questionmark.bubble", action: .workflow("/grill-me")),
            MorphCodeSlashCommand(id: "learn", command: "/learn", title: lookup("Save Learnings (Learn)"), detail: lookup("Draft updates to AGENTS.md, SKILL.md, and Memory from corrections and patterns in this thread"), icon: "sparkles.rectangle.stack", action: .workflow("/learn")),
            MorphCodeSlashCommand(id: "boost", command: "/boost", title: lookup("Deep Analysis & Verification (Boost)"), detail: lookup("Enforce multi-perspective review, edge-case analysis, and rigorous verification"), icon: "flame", action: .workflow("/boost")),
            MorphCodeSlashCommand(id: "swarm", command: "/swarm", title: lookup("Multi-Agent Swarm (Swarm)"), detail: lookup("Collaborate in parallel with isolated worktrees, mixed-model workers, and a shared board"), icon: "person.3.sequence", action: .workflow("/swarm")),
            MorphCodeSlashCommand(id: "teamwork", command: "/teamwork", title: lookup("Role-Based Team (Teamwork)"), detail: lookup("Assemble a role-based agent team to design, implement, and verify in parallel"), icon: "person.2.wave.2", action: .workflow("/teamwork")),
        ]
        var indexed: [IndexedBuiltIn] = []
        indexed.reserveCapacity(commands.count)
        var takenIds = Set<String>()
        takenIds.reserveCapacity(commands.count)
        for cmd in commands {
            takenIds.insert(cmd.id)
            let lowerCmd = cmd.command.lowercased()
            let lowerBody = lowerCmd.hasPrefix("/") ? String(lowerCmd.dropFirst()) : lowerCmd
            indexed.append(IndexedBuiltIn(
                item: cmd,
                lowerCommand: lowerCmd,
                lowerBody: lowerBody,
                lowerTitle: cmd.title.lowercased(),
                lowerDetail: cmd.detail.lowercased()
            ))
        }
        return BuiltInCatalog(commands: commands, indexed: indexed, takenIds: takenIds)
    }

    private static func currentBuiltInCatalog() -> BuiltInCatalog {
        MorphLocalization.activeCode == "ko" ? koBuiltInCatalog : enBuiltInCatalog
    }

    public static var builtIns: [MorphCodeSlashCommand] {
        currentBuiltInCatalog().commands
    }

    /// Returns section headers keyed by each contiguous section's starting index when browsing (`query` empty).
    /// When filtering with a query, results stay flat so prefix ranking is preserved.
    public static func sectionHeaders(
        for commands: [MorphCodeSlashCommand],
        query: String
    ) -> [Int: SectionHeader] {
        guard query.isEmpty, !commands.isEmpty else { return [:] }
        var headers: [Int: SectionHeader] = [:]
        var runStart = 0
        while runStart < commands.count {
            let section = commands[runStart].section
            var runEnd = runStart + 1
            while runEnd < commands.count && commands[runEnd].section == section {
                runEnd += 1
            }
            headers[runStart] = SectionHeader(
                section: section,
                count: runEnd - runStart,
                showDivider: runStart > 0
            )
            runStart = runEnd
        }
        return headers
    }

    /// The built-ins, then one command per skill whose name no built-in takes.
    public static func all(skills: [CodeSkillItem]) -> [MorphCodeSlashCommand] {
        let catalog = currentBuiltInCatalog()
        guard !skills.isEmpty else { return catalog.commands }
        var result = catalog.commands
        result.reserveCapacity(catalog.commands.count + skills.count)
        var seen = Set<String>()
        seen.reserveCapacity(skills.count)
        for skill in skills {
            let token = skill.slashToken
            let key = token.lowercased()
            guard !catalog.takenIds.contains(key), seen.insert(key).inserted else { continue }
            result.append(MorphCodeSlashCommand(
                id: "skill:\(skill.id)",
                command: "/\(token)",
                title: skill.name,
                detail: skill.description,
                icon: "book.closed",
                action: .skill(skill)
            ))
        }
        return result
    }

    /// The commands the composer's text calls up: the text is one `/word` with nothing after it. Side chats offer
    /// permission modes, effort levels, and skills. `/side` needs the Mac's Side Chat panel.
    /// When `limit` is `nil`, every matching built-in command and skill is returned so the popover can scroll them.
    public static func matching(
        _ input: CodeComposerSlashInput,
        skills: [CodeSkillItem],
        limit: Int? = nil,
        inSideChat: Bool = false,
        sideChatAvailable: Bool = true
    ) -> [MorphCodeSlashCommand] {
        guard case .query(let needle) = input else { return [] }
        if let limit, limit <= 0 { return [] }
        let catalog = currentBuiltInCatalog()

        @inline(__always)
        func isAllowed(_ action: Action) -> Bool {
            switch action {
            case .accessMode, .effort, .skill: return true
            case .sideChat: return sideChatAvailable && !inSideChat
            default: return !inSideChat
            }
        }

        if needle.isEmpty {
            var ranked: [MorphCodeSlashCommand] = []
            ranked.reserveCapacity(limit ?? (catalog.commands.count + skills.count))
            for entry in catalog.indexed where isAllowed(entry.item.action) {
                ranked.append(entry.item)
                if let limit, ranked.count >= limit { return ranked }
            }
            if !skills.isEmpty {
                var seen = Set<String>()
                seen.reserveCapacity(skills.count)
                for skill in skills {
                    let token = skill.slashToken
                    let key = token.lowercased()
                    guard !catalog.takenIds.contains(key), seen.insert(key).inserted else { continue }
                    ranked.append(MorphCodeSlashCommand(
                        id: "skill:\(skill.id)",
                        command: "/\(token)",
                        title: skill.name,
                        detail: skill.description,
                        icon: "book.closed",
                        action: .skill(skill)
                    ))
                    if let limit, ranked.count >= limit { return ranked }
                }
            }
            return ranked
        }

        // Commands whose name starts with the text come first, then ones that mention it.
        var prefixed: [MorphCodeSlashCommand] = []
        var mentioned: [MorphCodeSlashCommand] = []

        for entry in catalog.indexed where isAllowed(entry.item.action) {
            if entry.lowerBody.hasPrefix(needle) {
                prefixed.append(entry.item)
            } else if entry.lowerCommand.contains(needle)
                        || entry.lowerTitle.contains(needle)
                        || entry.lowerDetail.contains(needle) {
                mentioned.append(entry.item)
            }
        }

        if !skills.isEmpty {
            var seen = Set<String>()
            seen.reserveCapacity(skills.count)
            for skill in skills {
                let token = skill.slashToken
                let lowerToken = token.lowercased()
                let lowerName = skill.name.lowercased()
                guard !catalog.takenIds.contains(lowerToken), seen.insert(lowerToken).inserted else { continue }
                if lowerToken.hasPrefix(needle) || lowerName.hasPrefix(needle) {
                    prefixed.append(MorphCodeSlashCommand(
                        id: "skill:\(skill.id)",
                        command: "/\(token)",
                        title: skill.name,
                        detail: skill.description,
                        icon: "book.closed",
                        action: .skill(skill)
                    ))
                } else {
                    let lowerCommand = "/\(lowerToken)"
                    if lowerCommand.contains(needle)
                        || lowerName.contains(needle)
                        || skill.description.lowercased().contains(needle) {
                        mentioned.append(MorphCodeSlashCommand(
                            id: "skill:\(skill.id)",
                            command: "/\(token)",
                            title: skill.name,
                            detail: skill.description,
                            icon: "book.closed",
                            action: .skill(skill)
                        ))
                    }
                }
            }
        }

        let ranked = prefixed + mentioned
        guard let limit else { return ranked }
        return Array(ranked.prefix(limit))
    }

    /// The question in `/side <question>` or `/btw <question>`, which goes to a new side chat instead of the thread.
    public static func sideChatQuestion(_ text: String) -> String? {
        var start = text.startIndex
        while start < text.endIndex, text[start].isWhitespace {
            start = text.index(after: start)
        }
        guard start < text.endIndex, text[start] == "/" else { return nil }
        for command in ["/side", "/btw"] {
            guard let cmdEnd = text.index(start, offsetBy: command.count, limitedBy: text.endIndex) else { continue }
            guard text[start..<cmdEnd].lowercased() == command else { continue }
            guard cmdEnd < text.endIndex, text[cmdEnd].isWhitespace else { continue }
            let question = text[cmdEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
            return question.isEmpty ? nil : question
        }
        return nil
    }

    public enum PopoverScrollAnchor: Equatable, Sendable {
        case top
        case automatic
        case bottom
    }

    public struct PopoverScrollTarget: Equatable, Sendable {
        public let id: String
        public let anchor: PopoverScrollAnchor

        public init(id: String, anchor: PopoverScrollAnchor) {
            self.id = id
            self.anchor = anchor
        }
    }

    public static let popoverTopAnchorID = "__morphSlashTop"

    public static func popoverHeaderID(for section: Section) -> String {
        "__morphSlashHeader:\(section.rawValue)"
    }

    public static func popoverRowID(for commandID: String) -> String {
        "__morphSlashRow:\(commandID)"
    }

    /// Resolves the scroll target for keyboard navigation so the first item reveals the leading section header,
    /// the last item scrolls its row flush to the bottom edge (never stopping at a preceding section header),
    /// and intermediate items target their distinct row ID.
    public static func popoverScrollTarget(
        for commands: [MorphCodeSlashCommand],
        highlightedIndex: Int
    ) -> PopoverScrollTarget? {
        guard !commands.isEmpty else { return nil }
        let clamped = min(max(0, highlightedIndex), commands.count - 1)
        if clamped == 0 {
            return PopoverScrollTarget(id: popoverTopAnchorID, anchor: .top)
        }
        let rowID = popoverRowID(for: commands[clamped].id)
        let anchor: PopoverScrollAnchor = clamped == commands.count - 1 ? .bottom : .automatic
        return PopoverScrollTarget(id: rowID, anchor: anchor)
    }

    /// Computes the scrollable list height so short result sets shrink-wrap without empty space while long lists cap at `maxHeight`.
    public static func popoverListHeight(
        measuredContentHeight: Double,
        itemCount: Int,
        maxHeight: Double,
        estimatedRowHeight: Double = 30
    ) -> Double {
        guard itemCount > 0, maxHeight > 0 else { return 0 }
        let natural = measuredContentHeight > 0
            ? measuredContentHeight
            : Double(itemCount) * estimatedRowHeight
        return min(natural, maxHeight)
    }
}

/// Prevents keyboard-driven scrolling in the Quick Commands popover from fighting a stationary pointer resting over the list.
public struct CodeSlashPopoverHoverGate: Equatable, Sendable {
    private struct PointerPoint: Equatable, Sendable {
        let x: Double
        let y: Double
    }

    private let movementThreshold: Double
    private var lastPointer: PointerPoint?
    private var lockedPointer: PointerPoint?
    private var isKeyboardLocked = false

    public init(movementThreshold: Double = 1.5) {
        self.movementThreshold = movementThreshold
    }

    public mutating func beginKeyboardNavigation() {
        isKeyboardLocked = true
        lockedPointer = lastPointer
    }

    public mutating func pointerExited() {
        isKeyboardLocked = false
        lastPointer = nil
        lockedPointer = nil
    }

    public mutating func shouldAcceptHover(x: Double, y: Double) -> Bool {
        let current = PointerPoint(x: x, y: y)
        if isKeyboardLocked {
            guard let anchor = lockedPointer else {
                lockedPointer = current
                lastPointer = current
                return false
            }
            let dx = current.x - anchor.x
            let dy = current.y - anchor.y
            if hypot(dx, dy) < movementThreshold {
                return false
            }
            isKeyboardLocked = false
            lockedPointer = nil
        }
        lastPointer = current
        return true
    }
}
