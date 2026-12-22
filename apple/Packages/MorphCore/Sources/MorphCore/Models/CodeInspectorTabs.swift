import Foundation

/// What a tab in Morph Code's right panel shows. The panel holds any number of tabs per thread, the way Codex's and
/// Antigravity's side panels do: Changes and Files once each, and as many terminals, browsers, side chats and files as
/// the member opens.
public enum CodeInspectorTabKind: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case changes
    case files
    case terminal
    case browser
    case sideChat
    case subagent
    case file
    case launcher

    public var id: String { rawValue }

    /// Changes, Files and the New Tab launcher show at most once; opening them again brings their tab forward.
    public var isSingleton: Bool { self == .changes || self == .files || self == .launcher }

    public var title: String {
        switch self {
        case .changes: return L("Changes__v2")
        case .files: return L("Files")
        case .terminal: return L("Terminal")
        case .browser: return L("Browser")
        case .sideChat: return L("Side Chat")
        case .subagent: return L("Subagent")
        case .file: return L("File")
        case .launcher: return L("New Tab")
        }
    }

    public var systemImage: String {
        switch self {
        case .changes: return "arrow.triangle.branch"
        case .files: return "folder"
        case .terminal: return "terminal"
        case .browser: return "globe"
        case .sideChat: return "bubble.left.and.bubble.right"
        case .subagent: return "person.2"
        case .file: return "doc"
        case .launcher: return "square.grid.2x2"
        }
    }

    /// What an empty panel's New Tab launcher offers, in Codex's and Antigravity's order: review first, then files,
    /// a terminal, a page and a side question. A panel never opens a tab on its own; the member picks one here.
    public static let launcherKinds: [Self] = [.changes, .files, .terminal, .browser, .sideChat]
}

/// A file open in a tab, described well enough to load it again after relaunch.
public struct CodeInspectorFileRef: Equatable, Codable, Sendable {
    /// One tab per file: opening the same file again reuses its tab.
    public var fileId: String
    public var name: String
    public var path: String?
    /// Where the file loads from: a workspace path or an artifact URL. Nil when only its bytes are in hand.
    public var source: String?
    public var mimeType: String?
    /// The file on this Mac, when it is one.
    public var localPath: String?
    /// The 1-based line to reveal.
    public var line: Int?
    public var projectId: String?
    public var threadId: String?
    public var isLocal: Bool

    public init(
        fileId: String,
        name: String,
        path: String?,
        source: String?,
        mimeType: String? = nil,
        localPath: String? = nil,
        line: Int? = nil,
        projectId: String?,
        threadId: String?,
        isLocal: Bool
    ) {
        self.fileId = fileId
        self.name = name
        self.path = path
        self.source = source
        self.mimeType = mimeType
        self.localPath = localPath
        self.line = line
        self.projectId = projectId
        self.threadId = threadId
        self.isLocal = isLocal
    }

    /// Whether the file can load again from what the tab keeps, after relaunch. Bytes only in hand (an attachment
    /// not sent yet) can't.
    public var isRestorable: Bool {
        (source != nil && projectId != nil) || localPath != nil
    }
}

/// One tab in Morph Code's right panel.
public struct CodeInspectorTab: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let kind: CodeInspectorTabKind
    /// The number in "Terminal 2" or "Browser 2".
    public var ordinal: Int?
    /// The page title a browser shows.
    public var title: String?
    /// The address a browser shows.
    public var url: String?
    /// The side chat the tab shows; nil until one is made for it.
    public var sideChatId: String?
    /// The read-only subagent child thread this tab shows; nil for legacy cards without a dedicated thread.
    public var subagentThreadId: String?
    /// The parent turn's tool call id (or block id) that spawned this subagent, used for deduplication and live sync.
    public var subagentToolCallId: String?
    /// Role label shown on the subagent tab chip and pane header.
    public var subagentRole: String?
    /// Model id used by the subagent.
    public var subagentModel: String?
    /// Reasoning effort used by the subagent.
    public var subagentEffort: CodeReasoningEffort?
    public var file: CodeInspectorFileRef?
    /// Pinned tabs lead the strip and stay through Close Other Tabs.
    public var isPinned: Bool
    /// A file shown from the files tree or search, which the next one replaces until the member keeps it.
    public var isPreview: Bool
    /// Bumped when the tab's file opens again, at a new line, so its reader rebuilds there.
    public var revision: Int

    public init(
        id: String,
        kind: CodeInspectorTabKind,
        ordinal: Int? = nil,
        title: String? = nil,
        url: String? = nil,
        sideChatId: String? = nil,
        subagentThreadId: String? = nil,
        subagentToolCallId: String? = nil,
        subagentRole: String? = nil,
        subagentModel: String? = nil,
        subagentEffort: CodeReasoningEffort? = nil,
        file: CodeInspectorFileRef? = nil,
        isPinned: Bool = false,
        isPreview: Bool = false,
        revision: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.ordinal = ordinal
        self.title = title
        self.url = url
        self.sideChatId = sideChatId
        self.subagentThreadId = subagentThreadId
        self.subagentToolCallId = subagentToolCallId
        self.subagentRole = subagentRole
        self.subagentModel = subagentModel
        self.subagentEffort = subagentEffort
        self.file = file
        self.isPinned = isPinned
        self.isPreview = isPreview
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, ordinal, title, url, sideChatId
        case subagentThreadId, subagentToolCallId, subagentRole, subagentModel, subagentEffort
        case file, isPinned, isPreview, revision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(CodeInspectorTabKind.self, forKey: .kind)
        ordinal = try container.decodeIfPresent(Int.self, forKey: .ordinal)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        url = try container.decodeIfPresent(String.self, forKey: .url)
        sideChatId = try container.decodeIfPresent(String.self, forKey: .sideChatId)
        subagentThreadId = try container.decodeIfPresent(String.self, forKey: .subagentThreadId)
        subagentToolCallId = try container.decodeIfPresent(String.self, forKey: .subagentToolCallId)
        subagentRole = try container.decodeIfPresent(String.self, forKey: .subagentRole)
        subagentModel = try container.decodeIfPresent(String.self, forKey: .subagentModel)
        subagentEffort = try container.decodeIfPresent(CodeReasoningEffort.self, forKey: .subagentEffort)
        file = try container.decodeIfPresent(CodeInspectorFileRef.self, forKey: .file)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isPreview = try container.decodeIfPresent(Bool.self, forKey: .isPreview) ?? false
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }

    public static func newId(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    public static func changes() -> Self {
        Self(id: CodeInspectorTabKind.changes.rawValue, kind: .changes)
    }

    public static func files() -> Self {
        Self(id: CodeInspectorTabKind.files.rawValue, kind: .files)
    }

    public static func terminal(ordinal: Int, id: String = newId("terminal")) -> Self {
        Self(id: id, kind: .terminal, ordinal: ordinal)
    }

    public static func browser(url: String?, ordinal: Int, id: String = newId("browser")) -> Self {
        Self(id: id, kind: .browser, ordinal: ordinal, url: url)
    }

    public static func sideChat(_ sideChatId: String?, id: String = newId("side")) -> Self {
        Self(id: id, kind: .sideChat, sideChatId: sideChatId)
    }

    public static func subagent(
        threadId: String?,
        toolCallId: String?,
        role: String? = nil,
        title: String? = nil,
        model: String? = nil,
        effort: CodeReasoningEffort? = nil,
        id: String = newId("subagent")
    ) -> Self {
        Self(
            id: id,
            kind: .subagent,
            title: title,
            subagentThreadId: threadId,
            subagentToolCallId: toolCallId,
            subagentRole: role,
            subagentModel: model,
            subagentEffort: effort
        )
    }

    public static func file(_ ref: CodeInspectorFileRef, preview: Bool, id: String = newId("file")) -> Self {
        Self(id: id, kind: .file, file: ref, isPreview: preview)
    }

    public static func launcher() -> Self {
        Self(id: CodeInspectorTabKind.launcher.rawValue, kind: .launcher)
    }

    /// A tab of the given kind as the New Tab launcher opens it.
    public static func make(_ kind: CodeInspectorTabKind, in list: CodeInspectorTabList) -> Self {
        switch kind {
        case .changes: return .changes()
        case .files: return .files()
        case .terminal: return .terminal(ordinal: list.nextOrdinal(for: .terminal))
        case .browser: return .browser(url: nil, ordinal: list.nextOrdinal(for: .browser))
        case .sideChat: return .sideChat(nil)
        case .subagent: return .subagent(threadId: nil, toolCallId: nil)
        case .file: return Self(id: newId("file"), kind: .file)
        case .launcher: return .launcher()
        }
    }
}

/// The tabs of one thread's right panel, in strip order with pinned tabs first, the one showing, and the ones closed
/// this session for ⌘⇧T.
///
/// Opening Changes or Files again, a file already open, or a side chat already shown brings its tab forward instead of
/// adding one. A file opened as a preview replaces the previous preview. Closing the tab that shows moves to its right
/// neighbor, or its left one at the end of the strip. Past `fileLimit` file tabs, the least recently shown file closes.
public struct CodeInspectorTabList: Equatable, Sendable, Codable {
    public struct ClosedTab: Equatable, Sendable {
        public let tab: CodeInspectorTab
        public let index: Int
    }

    public static let fileLimit = 8
    public static let closedLimit = 20

    public private(set) var tabs: [CodeInspectorTab] = []
    public private(set) var activeId: String?
    /// Tab ids from least to most recently shown.
    private var recency: [String] = []
    /// Closed this session, newest last. Not kept across launches.
    public private(set) var recentlyClosed: [ClosedTab] = []

    public init() {}

    public init(tabs: [CodeInspectorTab], activeId: String?) {
        var seen = Set<String>()
        let unique = tabs.filter { seen.insert($0.id).inserted }
        self.tabs = unique.filter(\.isPinned) + unique.filter { !$0.isPinned }
        self.recency = self.tabs.map(\.id)
        if let activeId, seen.contains(activeId) {
            markShown(activeId)
        } else if let last = self.tabs.last {
            markShown(last.id)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, activeId, recency
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tabs = try container.decodeIfPresent([CodeInspectorTab].self, forKey: .tabs) ?? []
        let activeId = try container.decodeIfPresent(String.self, forKey: .activeId)
        self.init(tabs: tabs, activeId: nil)
        let ids = Set(self.tabs.map(\.id))
        let savedRecency = (try container.decodeIfPresent([String].self, forKey: .recency) ?? []).filter { ids.contains($0) }
        recency = self.tabs.map(\.id).filter { !savedRecency.contains($0) } + savedRecency
        if let activeId, ids.contains(activeId) {
            markShown(activeId)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tabs, forKey: .tabs)
        try container.encodeIfPresent(activeId, forKey: .activeId)
        try container.encode(recency, forKey: .recency)
    }

    // MARK: Reading

    public var isEmpty: Bool { tabs.isEmpty }
    public var count: Int { tabs.count }
    public var pinnedCount: Int { tabs.filter(\.isPinned).count }
    public var hasContentTabs: Bool { tabs.contains { $0.kind != .launcher } }

    public var active: CodeInspectorTab? {
        activeId.flatMap { tab($0) }
    }

    public func tab(_ id: String) -> CodeInspectorTab? {
        tabs.first { $0.id == id }
    }

    public func index(of id: String) -> Int? {
        tabs.firstIndex { $0.id == id }
    }

    public func first(_ kind: CodeInspectorTabKind) -> CodeInspectorTab? {
        tabs.first { $0.kind == kind }
    }

    public func tabs(of kind: CodeInspectorTabKind) -> [CodeInspectorTab] {
        tabs.filter { $0.kind == kind }
    }

    public func tab(showingSideChat sideChatId: String) -> CodeInspectorTab? {
        tabs.first { $0.kind == .sideChat && $0.sideChatId == sideChatId }
    }

    public func tab(showingSubagentThreadId threadId: String?, toolCallId: String?) -> CodeInspectorTab? {
        if let threadId, !threadId.isEmpty,
           let match = tabs.first(where: { $0.kind == .subagent && $0.subagentThreadId == threadId }) {
            return match
        }
        if let toolCallId, !toolCallId.isEmpty,
           let match = tabs.first(where: { $0.kind == .subagent && $0.subagentToolCallId == toolCallId }) {
            return match
        }
        return nil
    }

    /// The tab of a kind shown most recently.
    public func mostRecent(_ kind: CodeInspectorTabKind) -> CodeInspectorTab? {
        for id in recency.reversed() {
            if let tab = tab(id), tab.kind == kind { return tab }
        }
        return first(kind)
    }

    /// The next number for a new terminal or browser: one past the highest open.
    public func nextOrdinal(for kind: CodeInspectorTabKind) -> Int {
        (tabs(of: kind).compactMap(\.ordinal).max() ?? 0) + 1
    }

    // MARK: Opening

    /// Opens a tab, or brings forward the one already showing the same thing, and returns the id of the tab that shows.
    /// A tab opened without `activate` stays behind the one showing, unless nothing shows yet.
    @discardableResult
    public mutating func open(_ tab: CodeInspectorTab, activate: Bool = true) -> String {
        let replacingLauncherId: String? = (activate && tab.kind != .launcher && active?.kind == .launcher)
            ? activeId
            : nil
        if let existingId = existingTabId(for: tab) {
            if tab.kind == .file, let index = index(of: existingId) {
                tabs[index].file = tab.file
                tabs[index].revision += 1
                if !tab.isPreview { tabs[index].isPreview = false }
            } else if tab.kind == .subagent, let index = index(of: existingId) {
                if let tid = tab.subagentThreadId, !tid.isEmpty {
                    tabs[index].subagentThreadId = tid
                }
                if let callId = tab.subagentToolCallId, !callId.isEmpty {
                    tabs[index].subagentToolCallId = callId
                }
                if let role = tab.subagentRole, !role.isEmpty {
                    tabs[index].subagentRole = role
                }
                if let title = tab.title, !title.isEmpty {
                    tabs[index].title = title
                }
                if let model = tab.subagentModel, !model.isEmpty {
                    tabs[index].subagentModel = model
                }
                if let effort = tab.subagentEffort {
                    tabs[index].subagentEffort = effort
                }
            }
            if let launcherId = replacingLauncherId {
                removeWithoutRecording(launcherId)
            }
            if activate || activeId == nil { markShown(existingId) }
            return existingId
        }
        if tab.kind == .file, tab.isPreview,
           let previewIndex = tabs.firstIndex(where: { $0.kind == .file && $0.isPreview && !$0.isPinned }) {
            let replaced = tabs[previewIndex].id
            tabs[previewIndex] = tab
            recency.removeAll { $0 == replaced }
            if activeId == replaced { activeId = nil }
            if let launcherId = replacingLauncherId {
                removeWithoutRecording(launcherId)
            }
        } else if tab.isPinned {
            if let launcherId = replacingLauncherId {
                removeWithoutRecording(launcherId)
            }
            tabs.insert(tab, at: pinnedCount)
        } else if let launcherId = replacingLauncherId, let launcherIndex = index(of: launcherId) {
            tabs[launcherIndex] = tab
            recency.removeAll { $0 == launcherId }
            activeId = nil
        } else {
            tabs.append(tab)
        }
        if activate || activeId == nil {
            markShown(tab.id)
        } else {
            recency.insert(tab.id, at: 0)
        }
        evictFiles(keeping: tab.id)
        return tab.id
    }

    private func existingTabId(for tab: CodeInspectorTab) -> String? {
        if tab.kind.isSingleton {
            return first(tab.kind)?.id
        }
        switch tab.kind {
        case .file:
            guard let fileId = tab.file?.fileId else { return nil }
            return tabs.first { $0.kind == .file && $0.file?.fileId == fileId }?.id
        case .sideChat:
            guard let sideChatId = tab.sideChatId else { return nil }
            return self.tab(showingSideChat: sideChatId)?.id
        case .subagent:
            return self.tab(showingSubagentThreadId: tab.subagentThreadId, toolCallId: tab.subagentToolCallId)?.id
        default:
            return self.tab(tab.id)?.id
        }
    }

    private mutating func evictFiles(keeping keptId: String) {
        while tabs(of: .file).count > Self.fileLimit,
              let oldest = recency.first(where: { id in
                  id != keptId && id != activeId && tab(id).map { $0.kind == .file && !$0.isPinned } == true
              }) {
            removeWithoutRecording(oldest)
        }
    }

    public mutating func activate(_ id: String) {
        guard tab(id) != nil else { return }
        markShown(id)
    }

    /// Moves the active tab by `delta`, wrapping around, and returns the tab now showing.
    @discardableResult
    public mutating func selectAdjacent(_ delta: Int) -> String? {
        guard !tabs.isEmpty else { return nil }
        let current = activeId.flatMap(index) ?? 0
        let next = ((current + delta) % tabs.count + tabs.count) % tabs.count
        markShown(tabs[next].id)
        return tabs[next].id
    }

    // MARK: Changing

    public mutating func update(_ id: String, _ body: (inout CodeInspectorTab) -> Void) {
        guard let index = index(of: id) else { return }
        body(&tabs[index])
    }

    /// Keeps a preview tab open when the next preview opens.
    public mutating func keep(_ id: String) {
        update(id) { $0.isPreview = false }
    }

    public mutating func setPinned(_ pinned: Bool, for id: String) {
        guard let index = index(of: id), tabs[index].kind != .launcher, tabs[index].isPinned != pinned else { return }
        var tab = tabs.remove(at: index)
        tab.isPinned = pinned
        if pinned { tab.isPreview = false }
        tabs.insert(tab, at: pinnedCount)
    }

    /// Moves a tab to a place in the strip, within its group: pinned tabs stay before the others.
    public mutating func move(_ id: String, to index: Int) {
        guard let from = self.index(of: id) else { return }
        let tab = tabs.remove(at: from)
        let pinned = pinnedCount
        let range = tab.isPinned ? 0...pinned : pinned...tabs.count
        tabs.insert(tab, at: min(max(index, range.lowerBound), range.upperBound))
    }

    // MARK: Closing

    /// Closes a tab and returns it. The tab showing moves to the right neighbor, or the left one at the end.
    @discardableResult
    public mutating func close(_ id: String) -> CodeInspectorTab? {
        guard let index = index(of: id) else { return nil }
        let wasActive = activeId == id
        let removed = tabs.remove(at: index)
        recency.removeAll { $0 == id }
        if removed.kind != .launcher {
            recordClosed(removed, at: index)
        }
        if wasActive {
            activeId = nil
            if !tabs.isEmpty {
                markShown(tabs[min(index, tabs.count - 1)].id)
            }
        }
        return removed
    }

    /// Closes the unpinned tabs other than `id`, which shows.
    @discardableResult
    public mutating func closeOthers(keeping id: String) -> [CodeInspectorTab] {
        guard tab(id) != nil else { return [] }
        let closed = closeAll { $0.id != id && !$0.isPinned }
        activate(id)
        return closed
    }

    /// Closes the unpinned tabs to the right of `id`.
    @discardableResult
    public mutating func closeToRight(of id: String) -> [CodeInspectorTab] {
        guard let index = index(of: id) else { return [] }
        let rightIds = Set(tabs[(index + 1)...].filter { !$0.isPinned }.map(\.id))
        return closeAll { rightIds.contains($0.id) }
    }

    /// Closes every unpinned tab.
    @discardableResult
    public mutating func closeAll() -> [CodeInspectorTab] {
        closeAll { !$0.isPinned }
    }

    @discardableResult
    public mutating func closeAll(where shouldClose: (CodeInspectorTab) -> Bool) -> [CodeInspectorTab] {
        let ids = tabs.filter(shouldClose).map(\.id)
        return ids.compactMap { close($0) }
    }

    /// Opens the tab closed last again, where it was, and returns it.
    @discardableResult
    public mutating func reopenClosed() -> CodeInspectorTab? {
        guard let closed = recentlyClosed.popLast() else { return nil }
        if active?.kind == .launcher, let launcherId = activeId {
            removeWithoutRecording(launcherId)
        }
        let tab = closed.tab
        if let existingId = existingTabId(for: tab) {
            markShown(existingId)
            return self.tab(existingId)
        }
        let pinned = pinnedCount
        let index = tab.isPinned ? min(closed.index, pinned) : min(max(closed.index, pinned), tabs.count)
        tabs.insert(tab, at: index)
        markShown(tab.id)
        evictFiles(keeping: tab.id)
        return tab
    }

    // MARK: Private

    private mutating func markShown(_ id: String) {
        recency.removeAll { $0 == id }
        recency.append(id)
        activeId = id
    }

    private mutating func recordClosed(_ tab: CodeInspectorTab, at index: Int) {
        recentlyClosed.append(ClosedTab(tab: tab, index: index))
        if recentlyClosed.count > Self.closedLimit {
            recentlyClosed.removeFirst(recentlyClosed.count - Self.closedLimit)
        }
    }

    private mutating func removeWithoutRecording(_ id: String) {
        tabs.removeAll { $0.id == id }
        recency.removeAll { $0 == id }
        if activeId == id { activeId = recency.last }
    }

    /// Drops tabs that can't load again after relaunch: files whose bytes were only in hand and empty New Tab launchers.
    func sanitizedForPersistence() -> CodeInspectorTabList {
        var copy = self
        let unrestorable = tabs.filter {
            $0.kind == .launcher || ($0.kind == .file && !($0.file?.isRestorable ?? false))
        }.map(\.id)
        for id in unrestorable {
            guard let index = copy.index(of: id) else { continue }
            let wasActive = copy.activeId == id
            copy.tabs.remove(at: index)
            copy.recency.removeAll { $0 == id }
            if wasActive {
                copy.activeId = nil
                if !copy.tabs.isEmpty { copy.markShown(copy.tabs[min(index, copy.tabs.count - 1)].id) }
            }
        }
        copy.recentlyClosed = []
        return copy
    }
}
