import SwiftUI
import UniformTypeIdentifiers
import MorphCore
#if os(macOS)
import AppKit
#endif

// MARK: - Morph Code composer menus
//
// The controls on the Morph Code composer, each opening a dropdown drawn as Claude's model menu is: the model and its
// effort in one button, the permission mode, the + menu, and on the new-thread screen the project and where the
// thread works.

/// The composer's model button: clean model title only (effort lives in the standalone gauge button beside it).
/// The menu lists Auto, compact capability tiers (`Best`, `Standard`, `Stealth`), and `다른 모델` (including GPT).
struct MorphCodeModelMenu: View {
    @Bindable var state: MorphAppState
    @Binding var model: String
    @Binding var effort: CodeReasoningEffort

    var body: some View {
        let options = state.availableCodeModels
        let selection = model
        let current = CodeModelMenu.current(selection, in: options)
        let name = current.map(CodeModelMenu.name) ?? CodeModelMenu.name(of: selection, in: options)
        let unavailableReason = current.flatMap(CodeModelMenu.unavailableReason)
        MorphDropdown(placement: .aboveTrailing, width: 300, name: "code-model") {
            let sections = CodeModelMenu.sections(options, selection: selection)
            MorphCodeModelRows(sections: sections, selection: selection) { id in
                select(id, in: options)
            }
            MorphCodeMoreModels(groups: sections.more, selection: selection) { id in
                select(id, in: options)
            }
        } label: {
            MorphComposerControlLabel(
                glyph: selection == "orchestrator"
                    ? .symbol("point.3.connected.trianglepath.dotted")
                    : (current.flatMap(MorphBrand.init(codeModel:)).map { .brand($0) } ?? .symbol("sparkles")),
                title: name,
                tint: unavailableReason == nil ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary,
                showsChevron: false
            )
        }
        .help(unavailableReason.map { "\(name): \($0)" } ?? L("Select Model"))
        .accessibilityLabel(L("Model %@", name))
    }

    /// Picks a model. An effort the model does not run at moves to the model's nearest level.
    private func select(_ id: String, in options: [CodeModelOption]) {
        model = id
        effort = effort.nearest(in: CodeModelMenu.efforts(of: id, in: options))
    }
}

/// Standalone Effort gauge icon button on the composer bar (no box/border — bare precision gauge icon).
/// Opens a clean interactive dial popover adapted to the active model's supported effort levels.
struct MorphCodeEffortMenu: View {
    @Bindable var state: MorphAppState
    let model: String
    @Binding var effort: CodeReasoningEffort

    var body: some View {
        let levels = CodeModelMenu.efforts(of: model, in: state.availableCodeModels)
        if !levels.isEmpty {
            let active = effort.nearest(in: levels)
            MorphDropdown(placement: .aboveTrailing, width: 252, name: "code-effort") {
                MorphEffortGaugeDial(selection: $effort, levels: levels)
            } label: {
                MorphEffortGaugeIcon(selection: active, levels: levels)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .modifier(MorphComposerHoverPlate())
            }
            .help(L("Effort: %@", active.label))
            .accessibilityLabel(L("Effort %@", active.label))
        }
    }
}

/// Minimalist monochrome semi-circle gauge icon rendered directly on the composer bar (no enclosing box).
struct MorphEffortGaugeIcon: View {
    let selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]
    var tint: Color = AnymorphColor.fgPrimary

    private var fraction: Double {
        guard levels.count > 1 else { return 0.5 }
        let idx = levels.firstIndex(of: selection) ?? 0
        return Double(idx) / Double(levels.count - 1)
    }

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let cx = w / 2
            let cy = h * 0.72
            let r = min(w * 0.41, h * 0.56)
            let startDeg = -175.0
            let sweepDeg = 170.0
            let activeSweep = max(14.0, sweepDeg * (fraction == 0 ? 0.12 : fraction))
            let needleRad = (startDeg + sweepDeg * fraction) * .pi / 180.0

            // Background arc
            var track = Path()
            track.addArc(
                center: CGPoint(x: cx, y: cy),
                radius: r,
                startAngle: .degrees(startDeg),
                endAngle: .degrees(startDeg + sweepDeg),
                clockwise: false
            )
            context.stroke(
                track,
                with: .color(tint.opacity(0.26)),
                style: StrokeStyle(lineWidth: 1.85, lineCap: .round)
            )

            // Active progress arc
            var fill = Path()
            fill.addArc(
                center: CGPoint(x: cx, y: cy),
                radius: r,
                startAngle: .degrees(startDeg),
                endAngle: .degrees(startDeg + activeSweep),
                clockwise: false
            )
            context.stroke(
                fill,
                with: .color(tint),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
            )

            // Needle
            let tip = CGPoint(
                x: cx + (r - 1.6) * cos(needleRad),
                y: cy + (r - 1.6) * sin(needleRad)
            )
            var needle = Path()
            needle.move(to: CGPoint(x: cx, y: cy))
            needle.addLine(to: tip)
            context.stroke(
                needle,
                with: .color(tint),
                style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
            )

            // Hub dot
            let hub = CGRect(x: cx - 1.5, y: cy - 1.5, width: 3.0, height: 3.0)
            context.fill(Path(ellipseIn: hub), with: .color(tint))
        }
        .frame(width: 20, height: 18)
    }
}

/// Interactive precision tachometer dial for picking reasoning effort (supports click and drag right on the dial).
/// Automatically adapts its major ticks and stop dots to the active model's supported effort levels.
private struct MorphEffortGaugeDial: View {
    @Binding var selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]

    private var activeIndex: Int {
        guard !levels.isEmpty else { return 0 }
        let clamped = selection.nearest(in: levels)
        return levels.firstIndex(of: clamped) ?? 0
    }

    private var activeEffort: CodeReasoningEffort {
        guard levels.indices.contains(activeIndex) else { return selection }
        return levels[activeIndex]
    }

    private var progress: Double {
        guard levels.count > 1 else { return 0.5 }
        return Double(activeIndex) / Double(levels.count - 1)
    }

    /// Angle in degrees relative to straight up (0° = top, -84° = far left, +84° = far right).
    private func angleForStop(_ index: Int) -> Double {
        guard levels.count > 1 else { return 0 }
        let t = Double(index) / Double(levels.count - 1)
        return -84.0 + 168.0 * t
    }

    private func subtitle(for effort: CodeReasoningEffort) -> String {
        switch effort {
        case .low: return L("Fast, lightweight responses")
        case .medium: return L("Balanced speed and quality")
        case .high: return L("Complex debugging and architecture")
        case .xhigh: return L("Thorough verification across paths")
        case .max: return L("Maximum reasoning depth")
        }
    }

    var body: some View {
        let dialWidth: CGFloat = 216
        let dialHeight: CGFloat = 114
        let center = CGPoint(x: dialWidth / 2, y: 100)
        let radius: CGFloat = 76
        let activeAngle = angleForStop(activeIndex)

        VStack(spacing: 10) {
            ZStack {
                Canvas { context, _ in
                    // Outer radial ticks: major ticks aligned with every supported effort stop + minor subdivisions.
                    let intervals = max(1, levels.count - 1)
                    let subdivisionsPerInterval = 4
                    let totalTicks = intervals * subdivisionsPerInterval
                    for i in 0...totalTicks {
                        let t = Double(i) / Double(totalTicks)
                        let degFromTop = -84.0 + 168.0 * t
                        let rad = (degFromTop - 90.0) * .pi / 180.0
                        let isMajor = (i % subdivisionsPerInterval == 0)
                        let innerR = radius + 9
                        let outerR = radius + (isMajor ? 15.5 : 12.0)
                        var tick = Path()
                        tick.move(to: CGPoint(x: center.x + innerR * cos(rad), y: center.y + innerR * sin(rad)))
                        tick.addLine(to: CGPoint(x: center.x + outerR * cos(rad), y: center.y + outerR * sin(rad)))
                        context.stroke(
                            tick,
                            with: .color(AnymorphColor.fgPrimary.opacity(isMajor ? 0.55 : 0.2)),
                            style: StrokeStyle(lineWidth: isMajor ? 1.7 : 1.0, lineCap: .round)
                        )
                    }

                    // Background track arc
                    var track = Path()
                    track.addArc(
                        center: center,
                        radius: radius,
                        startAngle: .degrees(-174),
                        endAngle: .degrees(-6),
                        clockwise: false
                    )
                    context.stroke(
                        track,
                        with: .color(AnymorphColor.fgPrimary.opacity(0.14)),
                        style: StrokeStyle(lineWidth: 7.5, lineCap: .round)
                    )

                    // Inner stop dots for each supported level
                    for i in levels.indices {
                        let degFromTop = angleForStop(i)
                        let rad = (degFromTop - 90.0) * .pi / 180.0
                        let dotR = radius - 14.5
                        let pt = CGPoint(x: center.x + dotR * cos(rad), y: center.y + dotR * sin(rad))
                        let isLit = i <= activeIndex
                        let dotRect = CGRect(x: pt.x - 2.2, y: pt.y - 2.2, width: 4.4, height: 4.4)
                        context.fill(
                            Path(ellipseIn: dotRect),
                            with: .color(AnymorphColor.fgPrimary.opacity(isLit ? 0.9 : 0.22))
                        )
                    }
                }
                .frame(width: dialWidth, height: dialHeight)

                // Animated active arc
                MorphDialArcShape(
                    center: center,
                    radius: radius,
                    startDegrees: -174,
                    endDegrees: -6
                )
                .trim(from: 0, to: max(0.06, progress))
                .stroke(AnymorphColor.fgPrimary, style: StrokeStyle(lineWidth: 7.5, lineCap: .round))
                .frame(width: dialWidth, height: dialHeight)
                .animation(.spring(response: 0.26, dampingFraction: 0.82), value: progress)

                // Animated tapered precision needle + hub
                ZStack {
                    MorphDialNeedleShape(pivot: center, tipY: center.y - (radius - 11))
                        .fill(AnymorphColor.fgPrimary)
                        .rotationEffect(
                            .degrees(activeAngle),
                            anchor: UnitPoint(x: center.x / dialWidth, y: center.y / dialHeight)
                        )
                        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: activeAngle)

                    Circle()
                        .fill(AnymorphColor.fgPrimary)
                        .frame(width: 11, height: 11)
                        .position(center)

                    Circle()
                        .fill(AnymorphColor.menuSurface)
                        .frame(width: 4.5, height: 4.5)
                        .position(center)
                }
                .frame(width: dialWidth, height: dialHeight)
            }
            .frame(width: dialWidth, height: dialHeight)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        pickLevel(at: value.location, center: center)
                    }
            )
            .sensoryFeedback(.selection, trigger: activeIndex)

            VStack(spacing: 3) {
                Text(activeEffort.label)
                    .anymorphText(.callout, weight: .strong, color: AnymorphColor.fgPrimary)
                    .contentTransition(.numericText())
                Text(subtitle(for: activeEffort))
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private func pickLevel(at point: CGPoint, center: CGPoint) {
        guard levels.count > 1 else { return }
        let dx = Double(point.x - center.x)
        let dy = Double(point.y - center.y)
        var degFromTop = atan2(dy, dx) * 180.0 / .pi + 90.0
        if degFromTop > 180.0 { degFromTop -= 360.0 }
        let clamped = max(-84.0, min(84.0, degFromTop))
        let ratio = (clamped + 84.0) / 168.0
        let idx = Int(round(ratio * Double(levels.count - 1)))
        let safeIdx = max(0, min(levels.count - 1, idx))
        if levels[safeIdx] != selection {
            selection = levels[safeIdx]
        }
    }
}

private struct MorphDialArcShape: Shape {
    let center: CGPoint
    let radius: CGFloat
    let startDegrees: Double
    let endDegrees: Double

    func path(in _: CGRect) -> Path {
        var p = Path()
        p.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startDegrees),
            endAngle: .degrees(endDegrees),
            clockwise: false
        )
        return p
    }
}

private struct MorphDialNeedleShape: Shape {
    let pivot: CGPoint
    let tipY: CGFloat

    func path(in _: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: pivot.x, y: tipY))
        p.addLine(to: CGPoint(x: pivot.x + 2.4, y: pivot.y))
        p.addLine(to: CGPoint(x: pivot.x - 2.4, y: pivot.y))
        p.closeSubpath()
        return p
    }
}

/// Auto and the curated tier groups (`Best`, `Standard`, `Stealth`), for the composer's model menu and the scheduled
/// task editor. Unavailable models stay in the list, drawn quieter, with the reason on their subtitle (or header for
/// single-engine groups).
struct MorphCodeModelRows: View {
    let sections: CodeModelMenu.Sections
    let selection: String
    let onSelect: (String) -> Void

    var body: some View {
        if let auto = sections.auto {
            MorphMenuItem(
                auto.name,
                subtitle: CodeModelMenu.unavailableReason(auto) ?? CodeModelMenu.purpose(auto),
                isSelected: selection == auto.id,
                isMuted: auto.available == false,
                id: auto.id
            ) {
                onSelect(auto.id)
            }
            MorphMenuDivider()
        }
        MorphCodeModelGroups(groups: sections.main, selection: selection, onSelect: onSelect)
    }
}

/// 다른 모델 at the end of a model menu: the models Morph does not feature up front, opening beside it.
struct MorphCodeMoreModels: View {
    let groups: [CodeModelMenu.EngineGroup]
    let selection: String
    let onSelect: (String) -> Void

    var body: some View {
        if !groups.isEmpty {
            MorphMenuDivider()
            MorphMenuSubmenu(L("More Models"), width: 280, id: "more-models") {
                MorphCodeModelGroups(groups: groups, selection: selection, onSelect: onSelect)
            }
        }
    }
}

/// Each tier or engine group header over its models.
private struct MorphCodeModelGroups: View {
    let groups: [CodeModelMenu.EngineGroup]
    let selection: String
    let onSelect: (String) -> Void

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
            if index > 0 {
                MorphMenuDivider()
            }
            let headerStatus = group.status
            MorphMenuSectionHeader(group.title ?? MorphEngine.name(for: group.provider), status: headerStatus)
            ForEach(group.options) { option in
                let defaultSubtitle: String? = {
                    if option.id == "orchestrator" {
                        let live = option.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                        return live.isEmpty ? CodeModelMenu.purpose(option) : live
                    }
                    return CodeModelMenu.purpose(option)
                }()
                let itemSubtitle: String? = {
                    if headerStatus == nil, let reason = CodeModelMenu.unavailableReason(option) {
                        return reason
                    }
                    return defaultSubtitle
                }()
                MorphMenuItem(
                    CodeModelMenu.name(option),
                    subtitle: itemSubtitle,
                    isSelected: CodeModelMenu.isSameModel(option.id, selection),
                    isMuted: option.available == false,
                    id: option.id
                ) {
                    onSelect(option.id)
                }
            }
        }
    }
}

/// The Effort submenu, as Claude's: what effort changes, then each level the model runs at, Medium marked 추천.
struct MorphEffortRows: View {
    let selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]
    let onSelect: (CodeReasoningEffort) -> Void

    var body: some View {
        MorphMenuNote(L("Higher effort works more thoroughly, takes longer, and uses more quota."))
        ForEach(levels) { effort in
            MorphMenuItem(
                effort.label,
                tag: effort == .medium ? MorphMenuTag(L("Recommended")) : nil,
                isSelected: effort == selection,
                id: "effort-\(effort.rawValue)"
            ) {
                onSelect(effort)
            }
        }
    }
}

/// The permission mode, muted for Default, amber for Full access and indigo for Plan, as Codex marks them. It sets
/// the mode it is given: the composer's own, or a thread window's.
struct MorphCodeAccessModeMenu: View {
    @Binding var mode: CodeAccessMode
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    var body: some View {
        MorphDropdown(placement: .aboveLeading, width: 304, name: "code-access") {
            MorphAccessModeRows(selection: mode) { option in
                mode = option
            }
            #if os(macOS)
            MorphMenuDivider()
            MorphMenuNote(L("Press ⇧⇥ in the composer to cycle modes."))
            #endif
        } label: {
            MorphComposerControlLabel(
                glyph: mode == .defaultPermissions ? .symbol(mode.systemImage) : .none,
                title: title(mode),
                collapsedSymbol: mode.systemImage,
                tint: mode.composerTint,
                titleWeight: mode == .defaultPermissions ? .emphasis : .strong
            )
        }
        #if os(macOS)
        .help(L("Permission Mode · ⇧⇥"))
        #else
        .help(L("Permission Mode"))
        #endif
        .accessibilityLabel(L("Permission Mode %@", mode.label))
    }

    /// An iPhone's composer has room for the model and its effort only with the mode's short name, Default.
    private func title(_ mode: CodeAccessMode) -> String {
        #if os(iOS)
        if sizeClass == .compact {
            return mode.shortLabel
        }
        #endif
        return mode.label
    }
}

/// Each permission mode with what it lets the agent do, for the composer and the scheduled task editor.
struct MorphAccessModeRows: View {
    let selection: CodeAccessMode
    let onSelect: (CodeAccessMode) -> Void

    var body: some View {
        ForEach(CodeAccessMode.allCases) { option in
            MorphMenuItem(
                option.label,
                subtitle: option.detail,
                icon: .symbol(option.systemImage),
                isSelected: option == selection,
                id: option.rawValue
            ) {
                onSelect(option)
            }
        }
    }
}

/// One way the + menu attaches images.
struct MorphComposerAttachAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    var shortcut: String?
    let perform: () -> Void
}

/// The + at the start of the action bar: attach images, open a pane, or manage plugins.
struct MorphCodeToolsMenu: View {
    @Bindable var state: MorphAppState
    let attachActions: [MorphComposerAttachAction]

    var body: some View {
        MorphDropdown(placement: .aboveLeading, width: 248, name: "code-tools") {
            ForEach(attachActions) { attach in
                MorphMenuItem(attach.title, icon: .symbol(attach.icon), trailing: attach.shortcut, action: attach.perform)
            }
            MorphMenuDivider()
            MorphMenuItem(L("Open Terminal Panel"), icon: .symbol("terminal")) {
                state.codeInspectorSection = .terminal
                state.isCodeInspectorPresented = true
            }
            MorphMenuItem(L("View Docs & Artifacts"), icon: .symbol("doc.text")) {
                state.codeInspectorSection = .artifacts
                state.isCodeInspectorPresented = true
            }
            MorphMenuDivider()
            MorphMenuItem("Harness & MCP Settings", icon: .symbol("wrench.and.screwdriver")) {
                state.openSettings(.harness)
            }
        } label: {
            MorphComposerPlusLabel()
        }
        .help(L("Attach · Tools"))
        .accessibilityLabel(L("Attach · Tools"))
    }
}

/// Where the new thread goes, on the new-thread screen's shelf: a folder project, or a folder to add.
struct MorphCodeProjectMenu: View {
    @Bindable var state: MorphAppState
    let project: CodeProject?

    var body: some View {
        MorphDropdown(placement: .aboveLeading, width: 256, name: "code-project") {
            MorphCodeProjectRows(state: state, isChecked: { $0 == project?.id }) { projectId in
                state.startNewCodeThread(projectId: projectId)
            }
        } label: {
            MorphComposerControlLabel(
                glyph: .symbol("folder"),
                title: project?.name ?? "Select project",
                tint: AnymorphColor.fgSecondary,
                titleWeight: .base
            )
        }
        .help(L("Project"))
    }
}

/// The places a new thread can go, for the sidebar's new-thread button and the new-thread screen's project menu:
/// the folder projects, and 폴더 추가…, which adds a folder as a project and opens the new-thread screen there.
struct MorphCodeProjectRows: View {
    @Bindable var state: MorphAppState
    /// Whether a project carries the check, by its id. The sidebar's button checks none.
    var isChecked: (String) -> Bool = { _ in false }
    let onSelect: (String) -> Void

    var body: some View {
        let projects = state.codeFolderProjects
        if !projects.isEmpty {
            MorphMenuSectionHeader(L("Project"))
            ForEach(projects) { option in
                MorphMenuItem(option.name, icon: .symbol("folder"), isSelected: isChecked(option.id), id: option.id) {
                    onSelect(option.id)
                }
            }
            MorphMenuDivider()
        }
        MorphMenuItem(L("Add Folder…"), icon: .symbol("folder.badge.plus"), id: "add-folder") {
            state.pickCodeFolder()
        }
    }
}

/// How the new thread works: directly in the project's local folder or in an isolated git worktree.
struct MorphCodeRunModeMenu: View {
    @Bindable var state: MorphAppState

    var body: some View {
        let draft = state.codeNewThreadDraft
        let mode = draft?.mode ?? .local
        MorphDropdown(placement: .aboveLeading, width: 280, name: "code-mode") {
            ForEach(state.codeNewThreadChoices(projectId: draft?.projectId)) { option in
                MorphMenuItem(
                    state.codeNewThreadModeLabel(option),
                    subtitle: detail(option),
                    icon: .symbol(option.systemImage),
                    isSelected: option == mode,
                    id: option.rawValue
                ) {
                    state.setCodeNewThreadMode(option)
                }
            }
        } label: {
            MorphComposerControlLabel(
                glyph: .symbol(mode.systemImage),
                title: state.codeNewThreadModeLabel(mode),
                collapsedSymbol: mode.systemImage,
                tint: AnymorphColor.fgPrimary
            )
            .symbolRenderingMode(.monochrome)
        }
        .help(L("Execution mode"))
        .task(id: draft?.projectId) {
            guard let projectId = draft?.projectId else { return }
            await state.refreshCodeGitStatus(projectId: projectId)
        }
    }

    private func detail(_ mode: CodeNewThreadMode) -> String {
        switch mode {
        case .local:
            return L("Work directly in the local repository folder")
        case .worktree:
            return L("Create an isolated git worktree on a new branch")
        case .cloud:
            return L("Run on a remote daemon")
        }
    }
}

extension MorphBrand {
    /// The logo of a Morph Code model: its maker's or its provider's.
    init?(codeModel option: CodeModelOption) {
        let model = option.id.split(separator: "/").last.map(String.init) ?? option.id
        guard let brand = MorphBrand(model: model) ?? MorphBrand(provider: option.provider) else { return nil }
        self = brand
    }

    /// The engine of a model id such as claude/claude-opus-5-5 or codex/gpt-6.2-astra, also when the model list
    /// no longer has it; nil for Auto.
    init?(codeModelId id: String) {
        let parts = id.split(separator: "/").map(String.init)
        guard let model = parts.last,
              let brand = MorphBrand(model: model) ?? (parts.count > 1 ? MorphBrand(provider: parts[0]) : nil) else { return nil }
        self = brand
    }
}

/// The open thread's actions beside its title in the header, as Codex keeps them under … at the top of a chat. The
/// main window and a thread's own window both head the thread with it.
struct MorphCodeThreadActionsMenu: View {
    @Bindable var state: MorphAppState
    let thread: CodeThread
    /// Renaming, scheduling and deleting ask over the main window, so a thread's own window leaves them out.
    var includesMainWindowActions = true

    var body: some View {
        MorphDropdown(placement: .belowLeading, width: 236, name: "code-thread-actions") {
            if includesMainWindowActions {
                MorphMenuItem(L("Rename…"), icon: .symbol("pencil")) {
                    state.codeThreadPendingRename = thread
                }
                MorphMenuItem(L("Regenerate Title"), icon: .symbol("sparkles")) {
                    Task { await state.regenerateCodeThreadTitle(id: thread.id) }
                }
                if thread.isSnoozed {
                    MorphMenuItem(L("Unsnooze"), icon: .symbol("sun.max")) {
                        Task { await state.snoozeCodeThread(id: thread.id, until: nil) }
                    }
                } else {
                    MorphMenuItem(L("Snooze for 1 Hour"), icon: .symbol("moon.zzz")) {
                        Task { await state.snoozeCodeThread(id: thread.id, until: MorphAppState.snoozeOneHourISO()) }
                    }
                    MorphMenuItem(L("Snooze Until Tomorrow 9 AM"), icon: .symbol("sunrise")) {
                        Task { await state.snoozeCodeThread(id: thread.id, until: MorphAppState.snoozeTomorrowMorningISO()) }
                    }
                }
                MorphMenuItem(L("Start Delegated Task…"), icon: .symbol("arrow.triangle.branch")) {
                    state.codeThreadPendingDelegate = thread
                }
                MorphMenuItem(L("Schedule in This Thread…"), icon: .symbol("clock")) {
                    state.editCodeSchedule(threadId: thread.id)
                }
            }
            MorphMenuItem(L("Export Markdown"), icon: .symbol("square.and.arrow.down")) {
                exportMarkdown()
            }
            if thread.provider.lowercased() == "claude" || thread.provider.lowercased() == "codex" {
                MorphMenuItem(L("Continue in Terminal CLI"), icon: .symbol("terminal")) {
                    continueInCLI()
                }
            }
            MorphMenuDivider()
            MorphMenuItem(L("Fork Conversation"), icon: .symbol("arrow.triangle.branch")) {
                Task { await state.forkCodeThread(threadId: thread.id) }
            }
            if state.codeGitStatusByProject[thread.projectId]?.isRepo != false {
                MorphMenuItem(L("Fork into New Worktree"), icon: .symbol("arrow.triangle.pull")) {
                    Task { await state.forkCodeThreadWithOptions(threadId: thread.id, createWorktree: true) }
                }
            }
            MorphMenuDivider()
            MorphMenuItem(
                thread.isEffectivelyArchived ? L("Unarchive") : L("Archive__v2"),
                icon: .symbol(thread.isEffectivelyArchived ? "tray.and.arrow.up" : "archivebox")
            ) {
                Task { await state.archiveCodeThread(id: thread.id, archived: !thread.isEffectivelyArchived) }
            }
            if includesMainWindowActions {
                MorphMenuDivider()
                MorphMenuItem(L("Remove"), icon: .symbol("trash")) {
                    state.codeThreadPendingDelete = thread
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AnymorphColor.fgSecondary)
                .frame(width: 26, height: 26)
                .modifier(MorphComposerHoverPlate(cornerRadius: AnymorphRadius.xxl))
        }
        .help(L("Thread Actions"))
        .accessibilityLabel(L("Thread Actions"))
    }

    private func continueInCLI() {
        let threadId = thread.id
        Task {
            guard let handoff = await state.fetchCodeCLIHandoff(threadId: threadId) else { return }
            let command = handoff.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard handoff.available, !command.isEmpty else {
                let reason = handoff.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                state.showInfo(reason.isEmpty ? L("This thread can't be continued in Terminal CLI.") : reason)
                return
            }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            #else
            UIPasteboard.general.string = command
            #endif
            state.showInfo(L("Copied Terminal CLI resume command."))
        }
    }

    /// Saves the conversation as a Markdown file on a Mac; iPhone and iPad copy it to the clipboard.
    private func exportMarkdown() {
        let threadId = thread.id
        Task {
            guard let export = await state.exportCodeThreadMarkdown(threadId: threadId) else { return }
            #if os(macOS)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = export.filename
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.canCreateDirectories = true
            panel.prompt = L("Save")
            let save: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { return }
                do {
                    try export.markdown.write(to: url, atomically: true, encoding: .utf8)
                    state.showInfo(L("Exported to %@.", url.lastPathComponent))
                } catch {
                    state.showError(L("Couldn't save Markdown file. %@", error.localizedDescription))
                }
            }
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: save)
            } else {
                save(panel.runModal())
            }
            #else
            MorphClipboard.copy(export.markdown)
            state.showInfo(L("Copied conversation as Markdown."))
            #endif
        }
    }
}

/// The branch a new worktree thread starts from, on the new-thread screen's shelf.
struct MorphCodeBaseBranchMenu: View {
    @Bindable var state: MorphAppState
    let projectId: String

    var body: some View {
        let status = state.codeGitStatusByProject[projectId]
        let branches = status?.branches ?? []
        let current = state.codeNewThreadBaseBranch ?? status?.branch ?? "main"
        MorphDropdown(placement: .aboveLeading, width: 260, name: "code-base-branch") {
            MorphMenuSectionHeader(L("Base Branch"))
            ForEach(branches, id: \.self) { branch in
                MorphMenuItem(branch, icon: .symbol("arrow.triangle.branch"), isSelected: branch == current, id: "base-\(branch)") {
                    state.codeNewThreadBaseBranch = branch
                }
            }
        } label: {
            MorphComposerControlLabel(
                glyph: .symbol("arrow.triangle.branch"),
                title: L("Base Branch: %@", current),
                shortTitle: current,
                tint: AnymorphColor.fgSecondary,
                titleWeight: .base
            )
        }
        .disabled(branches.isEmpty)
        .help(L("Base branch for the new Worktree"))
    }
}

/// How full the open thread's context window is, "42% · 84k/200k", amber from 75%, with 압축 to summarize the
/// conversation and free room.
struct MorphCodeContextMeter: View {
    @Bindable var state: MorphAppState
    let threadId: String
    let usage: CodeTokenUsage
    var compact = false

    static func tokens(_ count: Int64) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return "\(Int((Double(count) / 1_000).rounded()))k"
        }
        return String(count)
    }

    var body: some View {
        let fraction = usage.contextFraction
        let percent = Int((fraction * 100).rounded())
        let tint = fraction > 0.75 ? AnymorphColor.caution : AnymorphColor.fgTertiary
        HStack(spacing: 6) {
            ZStack {
                Circle().stroke(AnymorphColor.strokeBase, lineWidth: 2)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 12, height: 12)
            Text(compact ? "\(percent)%" : "\(percent)% · \(Self.tokens(usage.contextTokens))/\(Self.tokens(usage.contextWindow))")
                .anymorphText(.caption, weight: .base, color: tint, tabular: true)
                .lineLimit(1)
            if state.isCompactingCodeThread {
                ProgressView().controlSize(.mini)
            } else {
                Button(L("Compact")) {
                    Task { await state.compactCodeThread(threadId: threadId) }
                }
                .buttonStyle(.morphPlain)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
                .help(L("Summarize the conversation to free up context (/compact)"))
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .fixedSize()
        .modifier(MorphComposerHoverPlate())
        .help(L("Context: %1$@ / %2$@ tokens", Self.tokens(usage.contextTokens), Self.tokens(usage.contextWindow)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("%@%% context used", percent))
    }
}

// MARK: - Slash commands and @ mentions

/// A `/` command in the composer: a built-in mode, effort or action, or a skill found for the project.
struct MorphCodeSlashCommand: Identifiable {
    enum Action {
        case accessMode(CodeAccessMode)
        case effort(CodeReasoningEffort)
        case compact
        case loop
        case review
        case clear
        case diff
        case terminal
        case fork
        case newThread
        case sideChat
        case skill(CodeSkillItem)
    }

    let id: String
    let command: String
    let title: String
    let detail: String
    let icon: String
    let action: Action

    static var builtIns: [MorphCodeSlashCommand] {
        [
            MorphCodeSlashCommand(id: "plan", command: "/plan", title: L("Plan Mode"), detail: L("Read-only analysis and planning; implement after approval"), icon: "list.bullet.clipboard", action: .accessMode(.plan)),
            MorphCodeSlashCommand(id: "default", command: "/default", title: L("Default Permission Mode"), detail: L("Ask for approval before running risky actions"), icon: "checkmark.shield", action: .accessMode(.defaultPermissions)),
            MorphCodeSlashCommand(id: "full", command: "/full", title: L("Full Access Mode"), detail: L("Allow automatic execution within the workspace"), icon: "bolt", action: .accessMode(.fullAccess)),
            MorphCodeSlashCommand(id: "low", command: "/low", title: L("Reasoning Effort: Low"), detail: L("Fastest responses"), icon: "gauge.low", action: .effort(.low)),
            MorphCodeSlashCommand(id: "medium", command: "/medium", title: L("Reasoning Effort: Medium"), detail: L("Balanced speed and quality (default)"), icon: "gauge.medium", action: .effort(.medium)),
            MorphCodeSlashCommand(id: "high", command: "/high", title: L("Reasoning Effort: High"), detail: L("Complex design and debugging"), icon: "gauge.high", action: .effort(.high)),
            MorphCodeSlashCommand(id: "xhigh", command: "/xhigh", title: L("Reasoning Effort: Extra High"), detail: L("More thorough than High"), icon: "gauge.with.dots.needle.67percent", action: .effort(.xhigh)),
            MorphCodeSlashCommand(id: "max", command: "/max", title: L("Reasoning Effort: Max"), detail: L("Maximum thoroughness"), icon: "gauge.with.dots.needle.100percent", action: .effort(.max)),
            MorphCodeSlashCommand(id: "compact", command: "/compact", title: L("Compact Conversation"), detail: L("Summarize the conversation to free up context"), icon: "arrow.down.right.and.arrow.up.left", action: .compact),
            MorphCodeSlashCommand(id: "loop", command: "/loop", title: L("Repeat Loop"), detail: L("Run periodically · /loop 5m check CI · /loop stop"), icon: "repeat", action: .loop),
            MorphCodeSlashCommand(id: "review", command: "/review", title: L("Review Changes"), detail: L("Request a review of working tree or branch Diff"), icon: "checklist", action: .review),
            MorphCodeSlashCommand(id: "clear", command: "/clear", title: L("New Conversation"), detail: L("Start a new thread in the current project"), icon: "square.and.pencil", action: .clear),
            MorphCodeSlashCommand(id: "diff", command: "/diff", title: L("Changes (Git Diff)__v2"), detail: L("File and hunk diffs, staging, and commits"), icon: "doc.badge.gearshape", action: .diff),
            MorphCodeSlashCommand(id: "terminal", command: "/terminal", title: L("Interactive Terminal"), detail: L("Open a live PTY shell"), icon: "terminal", action: .terminal),
            MorphCodeSlashCommand(id: "fork", command: "/fork", title: L("Fork Conversation"), detail: L("Duplicate into a new thread from here"), icon: "arrow.triangle.branch", action: .fork),
            MorphCodeSlashCommand(id: "side", command: "/side", title: L("Side Chat"), detail: L("Ask on the side without interrupting the thread · /side <question>"), icon: "bubble.left.and.bubble.right", action: .sideChat),
            MorphCodeSlashCommand(id: "btw", command: "/btw", title: L("Side Chat"), detail: L("Ask on the side without interrupting the thread · /btw <question>"), icon: "bubble.left.and.bubble.right", action: .sideChat),
            MorphCodeSlashCommand(id: "new", command: "/new", title: L("New Thread__v2"), detail: L("Start a new thread in the current project"), icon: "plus.bubble", action: .newThread),
        ]
    }

    /// The built-ins, then one command per skill whose name no built-in takes.
    static func all(skills: [CodeSkillItem]) -> [MorphCodeSlashCommand] {
        let taken = Set(builtIns.map(\.id))
        var seen = Set<String>()
        let skillCommands = skills.compactMap { skill -> MorphCodeSlashCommand? in
            let name = skill.name.lowercased()
            guard !taken.contains(name), seen.insert(name).inserted else { return nil }
            return MorphCodeSlashCommand(
                id: "skill:\(skill.id)",
                command: "/\(skill.name)",
                title: skill.name,
                detail: skill.description,
                icon: "book.closed",
                action: .skill(skill)
            )
        }
        return builtIns + skillCommands
    }

    /// The commands the composer's text calls up: the text is one `/word` with nothing after it. A side chat only
    /// reads, so it offers the effort levels and skills alone.
    static func matching(_ text: String, skills: [CodeSkillItem], limit: Int = 8, inSideChat: Bool = false) -> [MorphCodeSlashCommand] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.contains(" "), !trimmed.contains("\n") else { return [] }
        let needle = String(trimmed.dropFirst()).lowercased()
        let commands = all(skills: skills).filter { command in
            guard inSideChat else { return true }
            switch command.action {
            case .effort, .skill: return true
            default: return false
            }
        }
        guard !needle.isEmpty else { return Array(commands.prefix(limit)) }
        // Commands whose name starts with the text come first, then ones that mention it.
        let prefixed = commands.filter { $0.command.dropFirst().lowercased().hasPrefix(needle) }
        let mentioned = commands.filter { command in
            !command.command.dropFirst().lowercased().hasPrefix(needle)
                && (command.command.lowercased().contains(needle)
                    || command.title.lowercased().contains(needle)
                    || command.detail.lowercased().contains(needle))
        }
        return Array((prefixed + mentioned).prefix(limit))
    }

    /// The request a skill command starts: the agent reads the skill's SKILL.md and follows it.
    static func skillPrompt(_ skill: CodeSkillItem) -> String {
        L("Read the %1$@ skill (`%2$@`) and follow its instructions for the following task: ", skill.name, skill.path)
    }

    static var reviewPrompt: String {
        L("Please review the current changes. Inspect both the working tree `git diff` and all branch changes against the base branch, and list bugs, behavioral regressions, security issues, and missing tests in order of severity with file:line references.")
    }

    /// The question in `/side <question>` or `/btw <question>`, which goes to a new side chat instead of the thread.
    static func sideChatQuestion(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for command in ["/side", "/btw"] {
            guard trimmed.lowercased().hasPrefix(command) else { continue }
            let rest = trimmed.dropFirst(command.count)
            guard let first = rest.first, first.isWhitespace else { continue }
            let question = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            return question.isEmpty ? nil : question
        }
        return nil
    }
}

/// An `@` mention being typed in the composer: where its `@` starts, where it ends, and what follows the `@`.
/// Offsets count characters of the composer's text.
struct MorphComposerMention: Equatable {
    let start: Int
    let end: Int
    let query: String

    /// The prefix that turns a mention into a folder search, as in `@folder:src`.
    static let folderPrefix = "folder:"

    var isFolderSearch: Bool { query.lowercased().hasPrefix(Self.folderPrefix) }

    /// What the search looks for: the query, or the part after `folder:`.
    var searchText: String {
        isFolderSearch ? String(query.dropFirst(Self.folderPrefix.count)) : query
    }

    /// Where the caret is after an edit turned `old` into `new`: the end of what the edit inserted. The field
    /// does not report its caret, and typing happens at the caret, so the edit marks it.
    static func caret(old: String, new: String) -> Int {
        let oldChars = Array(old)
        let newChars = Array(new)
        var prefix = 0
        while prefix < oldChars.count, prefix < newChars.count, oldChars[prefix] == newChars[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < oldChars.count - prefix, suffix < newChars.count - prefix,
              oldChars[oldChars.count - 1 - suffix] == newChars[newChars.count - 1 - suffix] {
            suffix += 1
        }
        return newChars.count - suffix
    }

    /// The mention the caret is in: the word before the caret starts with `@` at the start of the text or after
    /// whitespace, and runs to the next whitespace.
    static func active(in text: String, caret: Int) -> MorphComposerMention? {
        let chars = Array(text)
        let caret = min(max(0, caret), chars.count)
        var start = caret
        while start > 0, !chars[start - 1].isWhitespace {
            start -= 1
        }
        guard start < chars.count, chars[start] == "@" else { return nil }
        var end = caret
        while end < chars.count, !chars[end].isWhitespace {
            end += 1
        }
        let query = String(chars[(start + 1)..<end])
        guard query.count <= 64, !query.dropFirst().contains("@") else { return nil }
        return MorphComposerMention(start: start, end: end, query: query)
    }

    /// The text with this mention replaced, and a space after the replacement unless one follows already or
    /// `addsSpace` is false.
    func replacing(in text: String, with replacement: String, addsSpace: Bool = true) -> String {
        let chars = Array(text)
        guard start <= end, end <= chars.count else { return text + replacement + " " }
        let before = String(chars[..<start])
        let after = String(chars[end...])
        let separator = !addsSpace || after.first?.isWhitespace == true ? "" : " "
        return before + replacement + separator + after
    }
}

/// A row of the `@` popover.
enum MorphComposerMentionItem: Identifiable, Equatable {
    /// `@diff`: the working tree's changes.
    case diff
    /// `@folder`: switches the mention to a folder search.
    case folderSearch
    case folder(String)
    case file(String)

    var id: String {
        switch self {
        case .diff: return "special:diff"
        case .folderSearch: return "special:folder"
        case .folder(let path): return "folder:" + path
        case .file(let path): return "file:" + path
        }
    }

    var label: String {
        switch self {
        case .diff: return "@diff"
        case .folderSearch: return "@folder"
        case .folder(let path), .file(let path): return path
        }
    }

    var detail: String? {
        switch self {
        case .diff: return L("Current Changes")
        case .folderSearch: return L("Mention Folder")
        case .folder, .file: return nil
        }
    }

    var icon: String {
        switch self {
        case .diff: return "plus.forwardslash.minus"
        case .folderSearch, .folder: return "folder"
        case .file: return "doc.text"
        }
    }

    /// The rows for a mention: `@diff` and `@folder` while the query could still name them, then the matching
    /// files; a folder search lists the folders that hold the matching files.
    static func items(for mention: MorphComposerMention, files: [String], limit: Int = 7) -> [MorphComposerMentionItem] {
        let needle = mention.searchText.lowercased()
        if mention.isFolderSearch {
            var folders: [String] = []
            for file in files {
                var parts = file.split(separator: "/").dropLast()
                while !parts.isEmpty {
                    let folder = parts.joined(separator: "/") + "/"
                    if (needle.isEmpty || folder.lowercased().contains(needle)), !folders.contains(folder) {
                        folders.append(folder)
                    }
                    parts = parts.dropLast()
                }
            }
            return folders.sorted { $0.count < $1.count }.prefix(limit).map { .folder($0) }
        }
        var specials: [MorphComposerMentionItem] = []
        if "diff".hasPrefix(needle) {
            specials.append(.diff)
        }
        if "folder".hasPrefix(needle) {
            specials.append(.folderSearch)
        }
        return Array((specials + files.map { .file($0) }).prefix(limit))
    }
}
