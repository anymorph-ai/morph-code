import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

#if os(macOS)

// MARK: - Cache

@MainActor
final class MorphCodeTurnTrackerEntryCache {
    static let shared = MorphCodeTurnTrackerEntryCache()

    struct Key: Equatable {
        let threadId: String
        let messagesRevision: Int
        let hidingMessageId: String?
        let liveAnchorId: String?
        let livePrompt: String?
        let liveImageCount: Int
        let liveQuoteText: String?
        let isRunning: Bool
        let languageCode: String
    }

    private struct HistoricalKey: Equatable {
        let threadId: String
        let messagesRevision: Int
        let hidingMessageId: String?
        let languageCode: String
    }

    private struct HistoricalBox {
        let key: HistoricalKey
        let entries: [CodeTurnTrackerEntry]
    }

    private struct CombinedBox {
        let key: Key
        let entries: [CodeTurnTrackerEntry]
    }

    private struct ReplyPreviewKey: Hashable {
        let replyMessageId: String
        let contentUTF8Count: Int
        let blocksCount: Int
    }

    private var historicalByThread: [String: HistoricalBox] = [:]
    private var combinedByThread: [String: CombinedBox] = [:]
    private var replyPreviewByKey: [ReplyPreviewKey: String?] = [:]
    private var replyPreviewOrder: [ReplyPreviewKey] = []
    private static let maxReplyPreviewEntries = 128

    func entries(
        key: Key,
        messages: () -> [CodeMessage],
        imageFallback: String
    ) -> [CodeTurnTrackerEntry] {
        if let cached = combinedByThread[key.threadId], cached.key == key {
            return cached.entries
        }

        let histKey = HistoricalKey(
            threadId: key.threadId,
            messagesRevision: key.messagesRevision,
            hidingMessageId: key.hidingMessageId,
            languageCode: key.languageCode
        )
        let historical: [CodeTurnTrackerEntry]
        if let cachedHist = historicalByThread[key.threadId], cachedHist.key == histKey {
            historical = cachedHist.entries
        } else {
            let computedHistorical = CodeTurnTracker.entries(
                from: messages(),
                hidingMessageId: key.hidingMessageId,
                liveTurn: nil,
                isRunning: false,
                imageFallback: imageFallback,
                includeReplyPreviews: false
            )
            historicalByThread[key.threadId] = HistoricalBox(key: histKey, entries: computedHistorical)
            if historicalByThread.count > 24 {
                let dropKey = historicalByThread.keys.first { $0 != key.threadId }
                if let dropKey {
                    historicalByThread.removeValue(forKey: dropKey)
                }
            }
            historical = computedHistorical
        }

        let computed: [CodeTurnTrackerEntry]
        if let anchorId = key.liveAnchorId {
            var next = historical
            let title = CodeTurnTracker.formatPromptTitle(
                content: key.livePrompt ?? "",
                quoteText: key.liveQuoteText,
                imageCount: key.liveImageCount,
                imageFallback: imageFallback
            )
            next.append(
                CodeTurnTrackerEntry(
                    id: anchorId,
                    userMessageId: anchorId,
                    replyMessageId: nil,
                    turnIndex: historical.count,
                    promptTitle: title,
                    replyPreview: nil,
                    isLive: true
                )
            )
            computed = next
        } else if key.isRunning, let last = historical.last, last.replyMessageId == nil {
            var next = historical
            next[next.count - 1] = CodeTurnTrackerEntry(
                id: last.id,
                userMessageId: last.userMessageId,
                replyMessageId: last.replyMessageId,
                turnIndex: last.turnIndex,
                promptTitle: last.promptTitle,
                replyPreview: last.replyPreview,
                isLive: true
            )
            computed = next
        } else {
            computed = historical
        }

        combinedByThread[key.threadId] = CombinedBox(key: key, entries: computed)
        if combinedByThread.count > 24 {
            let dropKey = combinedByThread.keys.first { $0 != key.threadId }
            if let dropKey {
                combinedByThread.removeValue(forKey: dropKey)
            }
        }
        return computed
    }

    /// Formats and memoizes a single historical reply preview on demand when hovered.
    func replyPreview(for replyMessageId: String, in messages: [CodeMessage]) -> String? {
        guard let msg = messages.last(where: { $0.id == replyMessageId }) else { return nil }
        return replyPreview(for: msg)
    }

    func replyPreview(for message: CodeMessage) -> String? {
        let key = ReplyPreviewKey(
            replyMessageId: message.id,
            contentUTF8Count: message.content.utf8.count,
            blocksCount: message.blocks?.count ?? 0
        )
        if let cached = replyPreviewByKey[key] {
            return cached
        }
        let formatted = CodeTurnTracker.replyPreview(for: message)
        replyPreviewByKey[key] = formatted
        replyPreviewOrder.append(key)
        if replyPreviewOrder.count > Self.maxReplyPreviewEntries {
            let evicted = replyPreviewOrder.removeFirst()
            replyPreviewByKey.removeValue(forKey: evicted)
        }
        return formatted
    }
}

// MARK: - AppKit Anchor & Scroll Coordinator (Zero AttributeGraph cost during scroll)

@MainActor
@Observable
final class MorphCodeTurnTrackerStore {
    var visibleTurnIndices: Set<Int> = []
}

@MainActor
final class MorphCodeTurnTrackerCoordinator: NSObject {
    private final class WeakAnchor {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    let store = MorphCodeTurnTrackerStore()

    private var anchorsById: [String: WeakAnchor] = [:]
    private var orderedTurnIds: [String] = []
    private var cachedSpans: [CodeTurnSpan] = []
    private var spansDirty = true
    private var cachedDocHeight: Double = 0
    private var topClearance: CGFloat = 18
    private var isActiveCheck: (() -> Bool)?
    private weak var observedScrollView: NSScrollView?
    private weak var observedClipView: NSClipView?
    private weak var observedDocumentView: NSView?
    private var recomputeScheduled = false
    private var docFrameDebounceWork: DispatchWorkItem?
    private var pendingJumpTask: Task<Void, Never>?

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func updateConfiguration(
        entries: [CodeTurnTrackerEntry],
        topClearance: CGFloat,
        isActiveCheck: (() -> Bool)?
    ) {
        let clearanceChanged = abs(self.topClearance - topClearance) > 0.5
        let idsChanged: Bool = {
            if orderedTurnIds.count != entries.count { return true }
            for i in entries.indices where orderedTurnIds[i] != entries[i].userMessageId {
                return true
            }
            return false
        }()
        if idsChanged {
            orderedTurnIds = entries.map(\.userMessageId)
            spansDirty = true
        }
        self.topClearance = topClearance
        self.isActiveCheck = isActiveCheck
        if orderedTurnIds.isEmpty {
            cachedSpans.removeAll(keepingCapacity: true)
            spansDirty = true
            if !store.visibleTurnIndices.isEmpty {
                store.visibleTurnIndices = []
            }
            return
        }
        if idsChanged || clearanceChanged {
            scheduleRecompute()
        }
    }

    func updateConfiguration(
        turnIds: [String],
        topClearance: CGFloat,
        isActiveCheck: (() -> Bool)?
    ) {
        let idsChanged = (orderedTurnIds != turnIds)
        let clearanceChanged = abs(self.topClearance - topClearance) > 0.5
        if idsChanged {
            self.orderedTurnIds = turnIds
            self.spansDirty = true
        }
        self.topClearance = topClearance
        self.isActiveCheck = isActiveCheck
        if turnIds.isEmpty {
            cachedSpans.removeAll(keepingCapacity: true)
            spansDirty = true
            if !store.visibleTurnIndices.isEmpty {
                store.visibleTurnIndices = []
            }
            return
        }
        if idsChanged || clearanceChanged {
            scheduleRecompute()
        }
    }

    func attach(scrollView: NSScrollView) {
        if observedScrollView === scrollView,
           observedClipView === scrollView.contentView,
           observedDocumentView === scrollView.documentView {
            scheduleRecompute()
            return
        }
        detachObserversOnly()
        observedScrollView = scrollView
        let clip = scrollView.contentView
        observedClipView = clip
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
        attachDocumentObserver(scrollView.documentView)
        spansDirty = true
        scheduleRecompute()
    }

    private func attachDocumentObserver(_ doc: NSView?) {
        let center = NotificationCenter.default
        if let prevDoc = observedDocumentView {
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: prevDoc)
        }
        observedDocumentView = doc
        spansDirty = true
        guard let doc else { return }
        doc.postsFrameChangedNotifications = true
        center.addObserver(
            self,
            selector: #selector(handleDocFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: doc
        )
    }

    func detach() {
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        docFrameDebounceWork?.cancel()
        docFrameDebounceWork = nil
        detachObserversOnly()
        anchorsById.removeAll()
        cachedSpans.removeAll()
        spansDirty = true
        cachedDocHeight = 0
    }

    private func detachObserversOnly() {
        let center = NotificationCenter.default
        if let clip = observedClipView {
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
        }
        if let doc = observedDocumentView {
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: doc)
        }
        observedScrollView = nil
        observedClipView = nil
        observedDocumentView = nil
    }

    func registerAnchor(turnId: String, view: NSView) {
        if anchorsById[turnId]?.view === view, observedScrollView != nil {
            return
        }
        anchorsById[turnId] = WeakAnchor(view)
        spansDirty = true
        if observedScrollView == nil, let sv = view.enclosingScrollView {
            attach(scrollView: sv)
        } else {
            scheduleRecompute()
        }
    }

    func unregisterAnchor(turnId: String, view: NSView) {
        if anchorsById[turnId]?.view === view {
            anchorsById.removeValue(forKey: turnId)
            spansDirty = true
            scheduleRecompute()
        }
    }

    func anchorView(for turnId: String) -> NSView? {
        guard let view = anchorsById[turnId]?.view, view.window != nil else { return nil }
        return view
    }

    @objc private func handleClipBoundsDidChange(_ note: Notification) {
        scheduleRecompute()
    }

    @objc private func handleDocFrameDidChange(_ note: Notification) {
        spansDirty = true
        scheduleDebouncedDocRecompute()
    }

    func scheduleRecompute() {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recomputeScheduled = false
            self.recomputeVisibleTurns()
        }
    }

    private func scheduleDebouncedDocRecompute() {
        if store.visibleTurnIndices.isEmpty {
            scheduleRecompute()
            return
        }
        docFrameDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.recomputeVisibleTurns()
            }
        }
        docFrameDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func rebuildSpans(in sv: NSScrollView, doc: NSView, docHeight: Double) {
        var mounted: [(turnIndex: Int, topY: Double)] = []
        mounted.reserveCapacity(orderedTurnIds.count)
        for (idx, turnId) in orderedTurnIds.enumerated() {
            guard let anchor = anchorsById[turnId]?.view,
                  anchor.window === sv.window,
                  anchor.isDescendant(of: doc) else {
                continue
            }
            let rectInDoc = doc.convert(anchor.bounds, from: anchor)
            let topY: Double = doc.isFlipped
                ? Double(rectInDoc.minY)
                : Double(doc.bounds.maxY - rectInDoc.maxY)
            mounted.append((idx, topY))
        }
        guard !mounted.isEmpty else {
            cachedSpans.removeAll(keepingCapacity: true)
            spansDirty = true
            return
        }

        var spans: [CodeTurnSpan] = []
        spans.reserveCapacity(mounted.count)
        for i in mounted.indices {
            let startY = mounted[i].topY
            let endY: Double = (i + 1 < mounted.count)
                ? mounted[i + 1].topY
                : docHeight
            spans.append(
                CodeTurnSpan(
                    turnIndex: mounted[i].turnIndex,
                    minY: startY,
                    maxY: max(startY + 1, endY)
                )
            )
        }
        cachedSpans = spans
        cachedDocHeight = docHeight
        spansDirty = false
    }

    func recomputeVisibleTurns() {
        guard isActiveCheck?() ?? true else { return }
        guard !orderedTurnIds.isEmpty,
              let sv = observedScrollView,
              sv.window != nil,
              let doc = sv.documentView else {
            return
        }
        if doc !== observedDocumentView {
            attachDocumentObserver(doc)
        }

        let docHeight = Double(doc.bounds.height)
        guard docHeight > 1 else { return }

        if spansDirty || abs(docHeight - cachedDocHeight) > 0.5 {
            rebuildSpans(in: sv, doc: doc, docHeight: docHeight)
        }
        guard !cachedSpans.isEmpty else { return }

        let clip = sv.contentView
        let insets = sv.contentInsets
        let rawVisibleTop: Double
        let rawVisibleBottom: Double
        if doc.isFlipped {
            rawVisibleTop = Double(clip.bounds.minY + insets.top)
            rawVisibleBottom = Double(clip.bounds.maxY - insets.bottom)
        } else {
            let visTopFromBottom = clip.bounds.maxY - insets.top
            let visBotFromBottom = clip.bounds.minY + insets.bottom
            rawVisibleTop = Double(doc.bounds.maxY - visTopFromBottom)
            rawVisibleBottom = Double(doc.bounds.maxY - visBotFromBottom)
        }
        let clearance = Double(topClearance)
        let effectiveTop = (rawVisibleBottom - rawVisibleTop > clearance + 40)
            ? (rawVisibleTop + clearance)
            : rawVisibleTop

        let next = CodeTurnTracker.visibleTurnIndices(
            spans: cachedSpans,
            viewportMinY: effectiveTop,
            viewportMaxY: rawVisibleBottom
        )
        if store.visibleTurnIndices != next {
            store.visibleTurnIndices = next
        }
    }

    func scrollToTurn(
        turnId: String,
        topClearance: CGFloat,
        pauseFollow: @escaping () -> Void,
        expandRenderWindow: @escaping () -> Bool,
        fallbackScrollTo: @escaping (String) -> Void
    ) {
        pendingJumpTask?.cancel()
        pauseFollow()
        let didExpand = expandRenderWindow()
        pendingJumpTask = Task { @MainActor [weak self] in
            // Let SwiftUI apply `pauseFollowTrigger` (and mount expanded rows if needed) before scrolling.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }

            if didExpand {
                for _ in 0..<10 {
                    if let anchor = self.anchorView(for: turnId), anchor.superview != nil {
                        await Task.yield()
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled else { return }
                }
            }

            guard !Task.isCancelled else { return }
            if let anchor = self.anchorView(for: turnId) {
                MorphAppKitScroll.scrollRectToTop(
                    anchor.bounds,
                    in: anchor,
                    topClearance: topClearance
                )
            } else {
                fallbackScrollTo(turnId)
            }

            try? await Task.sleep(for: .milliseconds(240))
            guard !Task.isCancelled else { return }
            self.recomputeVisibleTurns()
        }
    }
}

// MARK: - Environment & Bridges

private struct MorphMacTurnTrackerCoordinatorKey: EnvironmentKey {
    static let defaultValue: MorphCodeTurnTrackerCoordinator? = nil
}

extension EnvironmentValues {
    var morphMacTurnTrackerCoordinator: MorphCodeTurnTrackerCoordinator? {
        get { self[MorphMacTurnTrackerCoordinatorKey.self] }
        set { self[MorphMacTurnTrackerCoordinatorKey.self] = newValue }
    }
}

struct MorphMacTurnTrackerScrollBridge: NSViewRepresentable {
    let coordinator: MorphCodeTurnTrackerCoordinator

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView(frame: .zero)
        view.coordinator = coordinator
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.coordinator = coordinator
        nsView.attachIfNeeded()
    }

    static func dismantleNSView(_ nsView: BridgeView, coordinator: ()) {
        nsView.coordinator?.detach()
    }

    @MainActor
    final class BridgeView: NSView {
        weak var coordinator: MorphCodeTurnTrackerCoordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.attachIfNeeded()
                }
            }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, let sv = enclosingScrollView ?? findAncestorScrollView() else { return }
            coordinator?.attach(scrollView: sv)
        }

        private func findAncestorScrollView() -> NSScrollView? {
            var cursor = superview
            while let current = cursor {
                if let sv = current as? NSScrollView {
                    return sv
                }
                cursor = current.superview
            }
            return nil
        }
    }
}

struct MorphMacTurnAnchorBridge: View {
    let turnId: String
    @Environment(\.morphMacTurnTrackerCoordinator) private var coordinator

    var body: some View {
        if let coordinator {
            AnchorRepresentable(turnId: turnId, coordinator: coordinator)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
    }

    private struct AnchorRepresentable: NSViewRepresentable {
        let turnId: String
        let coordinator: MorphCodeTurnTrackerCoordinator

        func makeNSView(context: Context) -> AnchorNSView {
            let view = AnchorNSView(frame: .zero)
            view.configure(turnId: turnId, coordinator: coordinator)
            return view
        }

        func updateNSView(_ nsView: AnchorNSView, context: Context) {
            nsView.configure(turnId: turnId, coordinator: coordinator)
        }

        static func dismantleNSView(_ nsView: AnchorNSView, coordinator: ()) {
            nsView.unregister()
        }

        @MainActor
        final class AnchorNSView: NSView {
            private var turnId: String = ""
            private weak var coordinator: MorphCodeTurnTrackerCoordinator?
            private var isRegistered = false

            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            func configure(turnId: String, coordinator: MorphCodeTurnTrackerCoordinator) {
                if self.turnId == turnId && self.coordinator === coordinator && isRegistered {
                    return
                }
                if self.turnId != turnId || self.coordinator !== coordinator {
                    unregister()
                    self.turnId = turnId
                    self.coordinator = coordinator
                }
                if window != nil && !isRegistered && !turnId.isEmpty {
                    isRegistered = true
                    coordinator.registerAnchor(turnId: turnId, view: self)
                }
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if window != nil, !turnId.isEmpty {
                    if !isRegistered {
                        isRegistered = true
                        coordinator?.registerAnchor(turnId: turnId, view: self)
                    }
                } else {
                    unregister()
                }
            }

            func unregister() {
                guard isRegistered, !turnId.isEmpty else {
                    isRegistered = false
                    return
                }
                isRegistered = false
                coordinator?.unregisterAnchor(turnId: turnId, view: self)
            }
        }
    }
}

// MARK: - Turn Tracker Rail & Floating Preview Overlay

struct MorphCodeTurnTrackerOverlay: View {
    private enum RailItem: Identifiable, Equatable {
        case loadOlder
        case turn(CodeTurnTrackerEntry)

        var id: String {
            switch self {
            case .loadOlder: return "__turn_tracker_load_older__"
            case .turn(let entry): return entry.id
            }
        }
    }

    private struct HoverSelection: Equatable {
        let index: Int
        let cardAnchorY: CGFloat
    }

    @MainActor
    private final class RailFrameBox {
        var frame: CGRect = .zero
    }

    nonisolated private static let overlaySpaceName = "MorphCodeTurnTrackerOverlaySpace"
    private static let railVerticalPadding: CGFloat = 10
    private static let previewCardWidth: CGFloat = 308

    let entries: [CodeTurnTrackerEntry]
    let coordinator: MorphCodeTurnTrackerCoordinator
    let topClearance: CGFloat
    let hasMoreFromServer: Bool
    let isLoadingOlder: Bool
    let isActive: Bool
    let isActiveCheck: (() -> Bool)?
    let liveReplyPreviewProvider: () -> String?
    var historicalReplyPreviewProvider: (CodeTurnTrackerEntry) -> String? = { $0.replyPreview }
    let onSelectTurn: (CodeTurnTrackerEntry) -> Void
    let onLoadOlderFromServer: () -> Void

    @State private var containerSize: CGSize = .zero
    @State private var hoverSelection: HoverSelection? = nil
    @State private var hoverResetToken = 0
    @State private var railFrameBox = RailFrameBox()
    @State private var measuredCardHeight: CGFloat = 108
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var railItems: [RailItem] {
        var items: [RailItem] = []
        items.reserveCapacity(entries.count + (hasMoreFromServer ? 1 : 0))
        if hasMoreFromServer {
            items.append(.loadOlder)
        }
        for entry in entries {
            items.append(.turn(entry))
        }
        return items
    }

    var body: some View {
        let items = railItems
        let availableHeight = max(0, Double(containerSize.height - topClearance - 16))
        let layout = CodeTurnTracker.layout(
            itemCount: items.count,
            paneWidth: Double(containerSize.width),
            availableHeight: availableHeight
        )
        let hoveredItem: RailItem? = hoverSelection.flatMap { sel in
            items.indices.contains(sel.index) ? items[sel.index] : nil
        }

        ZStack(alignment: .topLeading) {
            Color.clear
                .allowsHitTesting(false)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if abs(containerSize.width - size.width) > 0.5 || abs(containerSize.height - size.height) > 0.5 {
                        containerSize = size
                    }
                }

            if let layout {
                let maxRailHeight = max(80, availableHeight * 0.72)

                // Narrow interactive rail anchored on the left gutter, vertically centered in the safe area.
                VStack(spacing: 0) {
                    Spacer(minLength: topClearance + 8)
                    railHost(
                        items: items,
                        layout: layout,
                        maxRailHeight: maxRailHeight
                    )
                    Spacer(minLength: 12)
                }
                .padding(.leading, CGFloat(layout.railLeadingInset))

                // Floating read-only preview card positioned beside the hovered tick.
                if let sel = hoverSelection, let hoveredItem {
                    let cardY = CodeTurnTracker.popoverOriginY(
                        tickCenterY: Double(sel.cardAnchorY),
                        cardHeight: Double(measuredCardHeight),
                        containerHeight: Double(containerSize.height),
                        topInset: Double(topClearance + 8),
                        bottomInset: 14
                    )
                    let cardX = CGFloat(layout.railLeadingInset + layout.expandedWidth + 14)
                    let resolvedCardWidth = min(
                        Self.previewCardWidth,
                        max(200, containerSize.width - cardX - 24)
                    )

                    previewCard(for: hoveredItem)
                        .frame(width: resolvedCardWidth, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height > 1, abs(measuredCardHeight - height) > 1 {
                                measuredCardHeight = height
                            }
                        }
                        .offset(x: cardX, y: CGFloat(cardY))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
        }
        .coordinateSpace(name: Self.overlaySpaceName)
        .animation(reduceMotion ? nil : AnymorphMotion.fast, value: hoveredItem?.id)
        .onChange(of: isActive) { _, active in
            if !active {
                clearHover()
            } else {
                coordinator.scheduleRecompute()
            }
        }
        .modifier(MorphMacTurnTrackerActivity(isActive: { isActive && (isActiveCheck?() ?? true) }) { active in
            if !active {
                clearHover()
            } else {
                coordinator.scheduleRecompute()
            }
        })
        .onDisappear {
            clearHover()
        }
    }

    private func clearHover() {
        if hoverSelection != nil {
            hoverSelection = nil
        }
        hoverResetToken &+= 1
    }

    @ViewBuilder
    private func railHost(
        items: [RailItem],
        layout: CodeTurnTrackerLayout,
        maxRailHeight: Double
    ) -> some View {
        let spaceName = Self.overlaySpaceName
        let strip = MorphCodeTurnTrackerTickStrip(
            items: items,
            store: coordinator.store,
            layout: layout,
            verticalPadding: Self.railVerticalPadding,
            isLoadingOlder: isLoadingOlder,
            reduceMotion: reduceMotion,
            hoverResetToken: hoverResetToken,
            railFrameBox: railFrameBox,
            onHoveredTurnChange: { nextIndex, cardAnchorY in
                if let nextIndex {
                    let next = HoverSelection(index: nextIndex, cardAnchorY: cardAnchorY)
                    if hoverSelection != next {
                        hoverSelection = next
                    }
                } else if hoverSelection != nil {
                    hoverSelection = nil
                }
            },
            onSelectItemIndex: { index in
                guard items.indices.contains(index) else { return }
                switch items[index] {
                case .loadOlder:
                    if !isLoadingOlder {
                        onLoadOlderFromServer()
                    }
                case .turn(let entry):
                    onSelectTurn(entry)
                }
            }
        )
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(spaceName)) } action: { frame in
            if abs(railFrameBox.frame.minY - frame.minY) > 0.5 || abs(railFrameBox.frame.height - frame.height) > 0.5 {
                railFrameBox.frame = frame
                if let current = hoverSelection {
                    let nextAnchorY = frame.minY
                        + Self.railVerticalPadding
                        + (CGFloat(current.index) + 0.5) * CGFloat(layout.pitch)
                    if abs(current.cardAnchorY - nextAnchorY) > 1 {
                        hoverSelection = HoverSelection(index: current.index, cardAnchorY: nextAnchorY)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Conversation turns"))

        if layout.requiresInternalScroll {
            ScrollView(.vertical, showsIndicators: false) {
                strip
            }
            .frame(width: CGFloat(layout.expandedWidth + 12), height: CGFloat(maxRailHeight))
        } else {
            strip
        }
    }

    @ViewBuilder
    private func previewCard(for item: RailItem) -> some View {
        switch item {
        case .loadOlder:
            MorphCodeTurnTrackerPreviewCard(
                isLoadOlder: true,
                isLoadingOlder: isLoadingOlder,
                promptTitle: "",
                replyText: nil,
                isLive: false
            )
            .equatable()
        case .turn(let entry):
            MorphCodeTurnTrackerPreviewCard(
                isLoadOlder: false,
                isLoadingOlder: false,
                promptTitle: entry.promptTitle,
                replyText: resolvedReplyPreview(for: entry),
                isLive: entry.isLive
            )
            .equatable()
        }
    }

    private func resolvedReplyPreview(for entry: CodeTurnTrackerEntry) -> String? {
        if let stored = entry.replyPreview, !stored.isEmpty {
            return stored
        }
        if entry.isLive {
            guard let liveRaw = liveReplyPreviewProvider() else {
                return nil
            }
            return CodeTurnTracker.formatReplyPreview(liveRaw)
        }
        if entry.replyMessageId != nil {
            return historicalReplyPreviewProvider(entry)
        }
        return nil
    }

    /// Equatable preview card so continuous hover movement within the same turn never re-parses inline Markdown.
    private struct MorphCodeTurnTrackerPreviewCard: View, Equatable {
        let isLoadOlder: Bool
        let isLoadingOlder: Bool
        let promptTitle: String
        let replyText: String?
        let isLive: Bool

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.isLoadOlder == rhs.isLoadOlder
                && lhs.isLoadingOlder == rhs.isLoadingOlder
                && lhs.promptTitle == rhs.promptTitle
                && lhs.replyText == rhs.replyText
                && lhs.isLive == rhs.isLive
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous)
            VStack(alignment: .leading, spacing: 8) {
                if isLoadOlder {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgSecondary)
                        Text(isLoadingOlder ? L("Working..") : L("Load Older Messages"))
                            .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                            .lineLimit(1)
                    }
                } else {
                    Text(promptTitle.isEmpty ? L("Image") : promptTitle)
                        .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)

                    if let replyText {
                        Text(MorphCodeTurnTrackerOverlay.inlineMarkdownAttributedString(replyText))
                            .lineSpacing(AnymorphTypeScale.footnote.lineSpacing)
                            .lineLimit(4)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if isLive {
                        Text(L("Working.."))
                            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .morphFloatingGlass(.popover, in: shape, interactive: false)
        }
    }

    /// Parses inline markdown (`**bold**`, `*italic*`, `` `code` ``) while enforcing Anymorph's semibold (600) ceiling.
    private static func inlineMarkdownAttributedString(_ text: String) -> AttributedString {
        let baseFont = AnymorphFonts.font(.footnote, weight: .base)
        let strongFont = AnymorphFonts.font(.footnote, weight: .strong)
        let codeFont = AnymorphFonts.font(.footnote, weight: .base, monospaced: true)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard var attributed = try? AttributedString(markdown: text, options: options) else {
            var plain = AttributedString(text)
            plain.font = baseFont
            plain.foregroundColor = AnymorphColor.fgReading
            return plain
        }
        attributed.font = baseFont
        attributed.foregroundColor = AnymorphColor.fgReading
        for run in attributed.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                attributed[run.range].font = codeFont
                attributed[run.range].foregroundColor = AnymorphColor.fgPrimary
            } else if intent.contains(.stronglyEmphasized) {
                attributed[run.range].font = strongFont
                attributed[run.range].foregroundColor = AnymorphColor.fgPrimary
            }
        }
        return attributed
    }

    // Single-pass Canvas minimap isolating `store.visibleTurnIndices` and continuous `hoverLocationY`
    // so hovering within the same turn never invalidates `MorphCodeTurnTrackerOverlay` or allocates per-turn views.
    private struct MorphCodeTurnTrackerTickStrip: View {
        let items: [RailItem]
        let store: MorphCodeTurnTrackerStore
        let layout: CodeTurnTrackerLayout
        let verticalPadding: CGFloat
        let isLoadingOlder: Bool
        let reduceMotion: Bool
        let hoverResetToken: Int
        let railFrameBox: RailFrameBox
        let onHoveredTurnChange: (Int?, CGFloat) -> Void
        let onSelectItemIndex: (Int) -> Void

        @State private var hoverLocationY: CGFloat? = nil
        @State private var lastPublishedIndex: Int? = nil
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            let _ = colorScheme
            let visibleTurns = store.visibleTurnIndices
            let hoverHit: (index: Int, continuousPosition: Double)? = hoverLocationY.flatMap { y in
                CodeTurnTracker.hoveredIndex(
                    pointerY: Double(y),
                    topPadding: Double(verticalPadding),
                    pitch: layout.pitch,
                    itemCount: items.count
                )
            }
            let hoverPos = reduceMotion ? nil : hoverHit?.continuousPosition
            let hoveredIdx = hoverHit?.index
            let hitWidth = CGFloat(layout.expandedWidth + 10)
            let totalHeight = CGFloat(items.count) * CGFloat(layout.pitch) + verticalPadding * 2

            Canvas { context, _ in
                let pitch = CGFloat(layout.pitch)
                let tickHeight = CGFloat(layout.tickHeight)
                let tickRadius = tickHeight * 0.5
                let restingWidth = layout.restingWidth
                let expandedWidth = layout.expandedWidth
                let fgPrimary = context.resolve(.color(AnymorphColor.fgPrimary))
                let fgPrimaryLoading = context.resolve(.color(AnymorphColor.fgPrimary.opacity(0.45)))
                let fgSecondary = context.resolve(.color(AnymorphColor.fgSecondary))
                let fgQuaternary = context.resolve(.color(AnymorphColor.fgQuaternary))
                let fgQuaternaryDim = context.resolve(.color(AnymorphColor.fgQuaternary.opacity(0.65)))
                let fgQuaternaryLoading = context.resolve(.color(AnymorphColor.fgQuaternary.opacity(0.45)))

                for (index, item) in items.enumerated() {
                    let isHovered = (hoveredIdx == index)
                    let width: CGFloat = (isHovered && reduceMotion)
                        ? CGFloat(expandedWidth)
                        : CGFloat(CodeTurnTracker.tickWidth(
                            index: index,
                            hoverPosition: hoverPos,
                            baseWidth: restingWidth,
                            maxWidth: expandedWidth
                        ))
                    let centerY = verticalPadding + (CGFloat(index) + 0.5) * pitch

                    switch item {
                    case .loadOlder:
                        let shading: GraphicsContext.Shading
                        if isHovered {
                            shading = isLoadingOlder ? fgPrimaryLoading : fgPrimary
                        } else {
                            shading = isLoadingOlder ? fgQuaternaryLoading : fgQuaternary
                        }
                        let chevronW: CGFloat = isHovered ? 7.5 : 6.0
                        let chevronH: CGFloat = isHovered ? 4.0 : 3.2
                        let originX: CGFloat = 1.0
                        var path = Path()
                        path.move(to: CGPoint(x: originX, y: centerY + chevronH * 0.5))
                        path.addLine(to: CGPoint(x: originX + chevronW * 0.5, y: centerY - chevronH * 0.5))
                        path.addLine(to: CGPoint(x: originX + chevronW, y: centerY + chevronH * 0.5))
                        context.stroke(
                            path,
                            with: shading,
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                        )
                    case .turn(let entry):
                        let shading: GraphicsContext.Shading
                        if isHovered {
                            shading = fgPrimary
                        } else if visibleTurns.contains(entry.turnIndex) {
                            shading = fgSecondary
                        } else {
                            shading = fgQuaternaryDim
                        }
                        let rect = CGRect(
                            x: 0,
                            y: centerY - tickHeight * 0.5,
                            width: width,
                            height: tickHeight
                        )
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: tickRadius, style: .continuous),
                            with: shading
                        )
                    }
                }
            }
            .frame(width: hitWidth, height: totalHeight, alignment: .topLeading)
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    if MorphLiveScrollState.isAnyConversationLiveScrolling {
                        return
                    }
                    if MorphAnimationRenderPolicy.shouldUpdateHoverCoordinate(
                        previous: hoverLocationY.map(Double.init),
                        next: Double(location.y)
                    ) {
                        hoverLocationY = location.y
                        let nextIdx = CodeTurnTracker.hoveredIndex(
                            pointerY: Double(location.y),
                            topPadding: Double(verticalPadding),
                            pitch: layout.pitch,
                            itemCount: items.count
                        )?.index
                        publishHoverIndexIfChanged(nextIdx)
                    }
                case .ended:
                    if hoverLocationY != nil {
                        hoverLocationY = nil
                    }
                    publishHoverIndexIfChanged(nil)
                }
            }
            .pointerStyle(hoverHit != nil ? .link : .default)
            .onTapGesture {
                guard let hit = hoverHit else { return }
                onSelectItemIndex(hit.index)
            }
            .onChange(of: hoverResetToken) { _, _ in
                if hoverLocationY != nil {
                    hoverLocationY = nil
                }
                lastPublishedIndex = nil
            }
        }

        private func publishHoverIndexIfChanged(_ nextIndex: Int?) {
            guard lastPublishedIndex != nextIndex else { return }
            lastPublishedIndex = nextIndex
            if let nextIndex {
                let cardAnchorY = railFrameBox.frame.minY
                    + verticalPadding
                    + (CGFloat(nextIndex) + 0.5) * CGFloat(layout.pitch)
                onHoveredTurnChange(nextIndex, cardAnchorY)
            } else {
                onHoveredTurnChange(nil, 0)
            }
        }
    }
}

private struct MorphMacTurnTrackerActivity: ViewModifier {
    let isActive: () -> Bool
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: isActive()) { _, active in
            onChange(active)
        }
    }
}

#else

struct MorphMacTurnAnchorBridge: View {
    let turnId: String
    var body: some View { EmptyView() }
}

#endif
