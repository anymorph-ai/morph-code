import SwiftUI
import MorphCore
import AppKit

// MARK: - Morph Code composer menus
//
// The controls on the Morph Code composer, each opening a dropdown drawn as Claude's model menu is: the model and its
// effort in one button, the permission mode, the + menu, and on the new-thread screen the project and where the
// thread works.

@MainActor
private enum CodeModelMenuSectionsCache {
    private struct Key: Hashable {
        let count: Int
        let firstId: String?
        let lastId: String?
        let selection: String
        let languageCode: String
        let statusFingerprint: Int
    }

    private static var cache: [Key: CodeModelMenu.Sections] = [:]
    private static let maxEntries = 32

    static func sections(for options: [CodeModelOption], selection: String) -> CodeModelMenu.Sections {
        var statusFingerprint = 0
        for (idx, opt) in options.enumerated() {
            if opt.available == false {
                statusFingerprint ^= (1 &<< (idx & 63))
                if let reason = opt.unavailableReason {
                    statusFingerprint ^= (reason.utf8.count &* (idx + 1)) &<< 8
                }
            }
            if opt.id == "orchestrator" {
                statusFingerprint ^= opt.detail.utf8.count &<< 20
            }
        }
        let key = Key(
            count: options.count,
            firstId: options.first?.id,
            lastId: options.last?.id,
            selection: selection,
            languageCode: MorphLocalization.activeCode,
            statusFingerprint: statusFingerprint
        )
        if let cached = cache[key] {
            return cached
        }
        let built = CodeModelMenu.sections(options, selection: selection)
        if cache.count >= maxEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = built
        return built
    }
}

/// The composer's model button: clean model title only (effort lives in the standalone gauge button beside it).
/// The menu lists Auto, compact capability tiers (`Best`, `Standard`, `Frontier`, `Stealth`), and `다른 모델`.
struct MorphCodeModelMenu: View {
    @Bindable var state: MorphAppState
    @Binding var model: String
    @Binding var effort: CodeReasoningEffort
    var openSerial: Int = 0

    var body: some View {
        let options = state.availableCodeModels
        let selection = model
        let current = CodeModelMenu.current(selection, in: options)
        let name = current.map(CodeModelMenu.name) ?? CodeModelMenu.name(of: selection, in: options)
        let unavailableReason = current.flatMap(CodeModelMenu.unavailableReason)
        Menu {
            let sections = CodeModelMenuSectionsCache.sections(for: options, selection: selection)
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
        .morphNativeMenuButton(name: "code-model")
        .onChange(of: openSerial) { _, _ in
            MorphNativeMenus.shared.open("code-model")
        }
        .help(unavailableReason.map { "\(name): \($0)" } ?? L("Select Model (⌃⇧M)"))
        .accessibilityLabel(L("Model %@", name))
    }

    /// Picks a model, remembers it as the local default, and restores that engine's last-used effort.
    private func select(_ id: String, in options: [CodeModelOption]) {
        state.rememberCodeDefaultModel(id)
        model = id
        effort = state.preferredCodeEffort(for: id, in: options)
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
            let rememberedEffort = Binding(
                get: { effort },
                set: { next in
                    effort = next
                    state.rememberCodeDefaultEffort(next, for: model)
                }
            )
            MorphDropdown(placement: .aboveTrailing, width: 236, name: "code-effort") {
                MorphEffortGaugeDial(selection: rememberedEffort, levels: levels)
            } label: {
                MorphEffortGaugeButtonLabel(selection: active, levels: levels)
            }
            .help(L("Effort: %@", active.label))
            .accessibilityLabel(L("Effort %@", active.label))
        }
    }
}

/// Hover and open states highlight the background without changing the gauge's contrast.
private struct MorphEffortGaugeButtonLabel: View {
    let selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]
    @State private var hovered = false
    @Environment(\.morphDropdownIsOpen) private var isOpen

    var body: some View {
        let isHighlighted = hovered || isOpen
        MorphEffortGaugeIcon(selection: selection, levels: levels)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHighlighted ? AnymorphColor.bgHover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
            .animation(AnymorphMotion.fast, value: hovered)
            .animation(AnymorphMotion.fast, value: isOpen)
    }
}

/// Minimalist monochrome semi-circle gauge icon rendered directly on the composer bar (no enclosing box).
struct MorphEffortGaugeIcon: View {
    let selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]
    private let tint = AnymorphColor.fgPrimary
    @Environment(\.colorScheme) private var colorScheme

    private var fraction: Double {
        guard levels.count > 1 else { return 0.5 }
        let idx = levels.firstIndex(of: selection) ?? 0
        return Double(idx) / Double(levels.count - 1)
    }

    var body: some View {
        let spec = MorphChromeStyle.resolved(isDark: colorScheme == .dark).composer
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
                with: .color(tint.opacity(spec.effortIconTrackOpacity)),
                style: StrokeStyle(lineWidth: spec.effortIconTrackLineWidth, lineCap: .round)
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
                with: .color(tint.opacity(spec.effortIconActiveArcOpacity)),
                style: StrokeStyle(lineWidth: spec.effortIconActiveArcLineWidth, lineCap: .round)
            )

            // Needle
            let tip = CGPoint(
                x: cx + (r - 1.9) * cos(needleRad),
                y: cy + (r - 1.9) * sin(needleRad)
            )
            var needle = Path()
            needle.move(to: CGPoint(x: cx, y: cy))
            needle.addLine(to: tip)
            context.stroke(
                needle,
                with: .color(tint),
                style: StrokeStyle(lineWidth: spec.effortIconNeedleLineWidth, lineCap: .round)
            )

            // Hub dot
            let hubDiameter = spec.effortIconHubDiameter
            let hub = CGRect(
                x: cx - hubDiameter / 2,
                y: cy - hubDiameter / 2,
                width: hubDiameter,
                height: hubDiameter
            )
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
    @Environment(\.colorScheme) private var colorScheme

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
        let dialWidth: CGFloat = 204
        let dialHeight: CGFloat = 94
        let center = CGPoint(x: dialWidth / 2, y: 82)
        let radius: CGFloat = 65
        let activeAngle = angleForStop(activeIndex)
        let dial = MorphChromeStyle.resolved(isDark: colorScheme == .dark).effortDial
        let activeArcOpacity = dial.activeArcOpacity(progress: progress)

        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("Effort"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(activeEffort.label)
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }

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
                        let innerR = radius + 7.5
                        let outerR = radius + (isMajor ? 12.5 : 10.0)
                        var tick = Path()
                        tick.move(to: CGPoint(x: center.x + innerR * cos(rad), y: center.y + innerR * sin(rad)))
                        tick.addLine(to: CGPoint(x: center.x + outerR * cos(rad), y: center.y + outerR * sin(rad)))
                        context.stroke(
                            tick,
                            with: .color(AnymorphColor.fgPrimary.opacity(isMajor ? dial.majorTickOpacity : dial.minorTickOpacity)),
                            style: StrokeStyle(lineWidth: isMajor ? dial.majorTickLineWidth : dial.minorTickLineWidth, lineCap: .round)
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
                        with: .color(AnymorphColor.fgPrimary.opacity(dial.trackOpacity)),
                        style: StrokeStyle(lineWidth: dial.arcLineWidth, lineCap: .round)
                    )

                    // Inner stop dots for each supported level
                    let dotDiameter = dial.dotDiameter
                    for i in levels.indices {
                        let degFromTop = angleForStop(i)
                        let rad = (degFromTop - 90.0) * .pi / 180.0
                        let dotR = radius - 12.5
                        let pt = CGPoint(x: center.x + dotR * cos(rad), y: center.y + dotR * sin(rad))
                        let isLit = i <= activeIndex
                        let dotRect = CGRect(
                            x: pt.x - dotDiameter / 2,
                            y: pt.y - dotDiameter / 2,
                            width: dotDiameter,
                            height: dotDiameter
                        )
                        context.fill(
                            Path(ellipseIn: dotRect),
                            with: .color(AnymorphColor.fgPrimary.opacity(isLit ? dial.litDotOpacity : dial.unlitDotOpacity))
                        )
                    }
                }
                .frame(width: dialWidth, height: dialHeight)

                // Animated active arc (step-scaled charcoal so low/mid stay airy and max never turns heavy pure black)
                MorphDialArcShape(
                    center: center,
                    radius: radius,
                    startDegrees: -174,
                    endDegrees: -6
                )
                .trim(from: 0, to: max(0.06, progress))
                .stroke(
                    AnymorphColor.fgPrimary.opacity(activeArcOpacity),
                    style: StrokeStyle(lineWidth: dial.arcLineWidth, lineCap: .round)
                )
                .frame(width: dialWidth, height: dialHeight)
                .animation(.spring(response: 0.26, dampingFraction: 0.82), value: progress)

                // Animated tapered precision needle + refined hub
                ZStack {
                    MorphDialNeedleShape(
                        pivot: center,
                        tipY: center.y - (radius - 10),
                        baseHalfWidth: dial.needleBaseHalfWidth
                    )
                        .fill(AnymorphColor.fgPrimary.opacity(dial.needleOpacity))
                        .rotationEffect(
                            .degrees(activeAngle),
                            anchor: UnitPoint(x: center.x / dialWidth, y: center.y / dialHeight)
                        )
                        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: activeAngle)

                    Circle()
                        .fill(AnymorphColor.fgPrimary.opacity(dial.needleOpacity))
                        .frame(width: dial.hubDiameter, height: dial.hubDiameter)
                        .position(center)

                    Circle()
                        .fill(AnymorphColor.fgInverse.opacity(0.92))
                        .frame(width: dial.hubCenterDiameter, height: dial.hubCenterDiameter)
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

            HStack(spacing: 2) {
                ForEach(levels) { level in
                    let isSelected = level == activeEffort
                    Button {
                        selection = level
                    } label: {
                        Text(level.shortLabel)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? AnymorphColor.fgPrimary : AnymorphColor.fgTertiary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                                    .fill(isSelected ? AnymorphColor.glassRowHighlight : .clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
                    }
                    .buttonStyle(.morphPlain)
                    .morphPointerCursor()
                }
            }

            Text(subtitle(for: activeEffort))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(AnymorphColor.fgTertiary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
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
    let baseHalfWidth: CGFloat

    func path(in _: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: pivot.x, y: tipY))
        p.addLine(to: CGPoint(x: pivot.x + baseHalfWidth, y: pivot.y))
        p.addLine(to: CGPoint(x: pivot.x - baseHalfWidth, y: pivot.y))
        p.closeSubpath()
        return p
    }
}

/// Auto and the curated tier groups (`Best`, `Standard`, `Frontier`, `Stealth`), for the composer's model menu and the scheduled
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
        ForEach(groups) { group in
            let headerStatus = group.status
            MorphMenuSection(group.title ?? MorphEngine.name(for: group.provider), status: headerStatus) {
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
}

/// The Effort submenu, as Claude's: what effort changes, then each level the model runs at, Medium marked 추천.
struct MorphEffortRows: View {
    let selection: CodeReasoningEffort
    let levels: [CodeReasoningEffort]
    let onSelect: (CodeReasoningEffort) -> Void

    var body: some View {
        MorphMenuSection(L("Higher effort works more thoroughly, takes longer, and uses more quota.")) {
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
}

/// The permission mode, muted for Default, amber for Full access and indigo for Plan, as Codex marks them. It sets
/// the mode it is given: the composer's own, or a thread window's.
struct MorphCodeAccessModeMenu: View {
    @Binding var mode: CodeAccessMode

    var body: some View {
        Menu {
            MorphAccessModeRows(selection: mode) { option in
                mode = option
            }
            MorphMenuDivider()
            MorphMenuNote(L("Press ⇧⇥ in the composer to cycle modes."))
        } label: {
            MorphComposerControlLabel(
                glyph: mode == .defaultPermissions ? .symbol(mode.systemImage) : .none,
                title: mode.label,
                collapsedSymbol: mode.systemImage,
                tint: mode.composerTint,
                titleWeight: mode == .defaultPermissions ? .emphasis : .strong
            )
        }
        .morphNativeMenuButton(name: "code-access")
        .help(L("Permission Mode · ⇧⇥"))
        .accessibilityLabel(L("Permission Mode %@", mode.label))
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
        Menu {
            ForEach(attachActions) { attach in
                MorphMenuItem(attach.title, icon: .symbol(attach.icon), trailing: attach.shortcut, action: attach.perform)
            }
            MorphMenuDivider()
            MorphMenuItem(L("Open Terminal Panel"), icon: .symbol("terminal"), trailing: "⌃`") {
                state.showCodeInspectorTab(.terminal)
            }
            MorphMenuItem(L("View Docs & Artifacts"), icon: .symbol("doc.text")) {
                state.showCodeInspectorTab(.files)
            }
            MorphMenuDivider()
            MorphMenuItem(L("Harness & MCP Settings"), icon: .symbol("wrench.and.screwdriver")) {
                state.openSettings(.harness)
            }
        } label: {
            MorphComposerPlusLabel()
        }
        .morphNativeMenuButton(name: "code-tools")
        .help(L("Attach · Tools"))
        .accessibilityLabel(L("Attach · Tools"))
    }
}

/// Where the new thread goes, on the new-thread screen's shelf: a folder project, or a folder to add.
struct MorphCodeProjectMenu: View {
    @Bindable var state: MorphAppState
    let project: CodeProject?

    var body: some View {
        Menu {
            MorphCodeProjectRows(state: state, isChecked: { $0 == project?.id }) { projectId in
                state.startNewCodeThread(projectId: projectId)
            }
        } label: {
            MorphComposerControlLabel(
                glyph: .symbol("folder"),
                title: project?.name ?? L("Select a project"),
                tint: AnymorphColor.fgSecondary,
                hoverTint: AnymorphColor.fgPrimary,
                titleWeight: .base
            )
        }
        .morphNativeMenuButton(name: "code-project")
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
            MorphMenuSection(L("Project")) {
                ForEach(projects) { option in
                    MorphMenuItem(
                        option.name,
                        icon: .symbol("folder"),
                        isSelected: isChecked(option.id),
                        id: option.id
                    ) {
                        onSelect(option.id)
                    }
                }
            }
            MorphMenuDivider()
        }
        MorphMenuItem(
            L("Add Folder…"),
            icon: .symbol("folder.badge.plus"),
            id: "add-folder"
        ) {
            state.pickCodeFolder()
        }
    }
}

/// The same places as system menu items, for the sidebar's create menu.
struct MorphCodeProjectMenuItems: View {
    @Bindable var state: MorphAppState
    let onSelect: (String) -> Void

    var body: some View {
        let projects = state.codeFolderProjects
        if !projects.isEmpty {
            Section(L("New Thread")) {
                ForEach(projects) { option in
                    Button {
                        onSelect(option.id)
                    } label: {
                        Label(option.name, systemImage: "folder")
                    }
                }
            }
        }
        Section(L("Project")) {
            Button {
                state.pickCodeFolder()
            } label: {
                Label(L("Add Folder…"), systemImage: "folder.badge.plus")
            }
        }
    }
}

/// How the new thread works, on the new-thread screen's shelf: directly in the project's local folder or in an
/// isolated git worktree.
struct MorphCodeRunModeMenu: View {
    @Bindable var state: MorphAppState

    var body: some View {
        let draft = state.codeNewThreadDraft
        let mode = draft?.mode ?? .local
        Menu {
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
                tint: AnymorphColor.fgSecondary,
                hoverTint: AnymorphColor.fgPrimary
            )
            .symbolRenderingMode(.monochrome)
        }
        .morphNativeMenuButton(name: "code-mode")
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
    /// The logo of a Morph Code model: its maker's, so Claude for a Claude model agy runs, or else its engine's.
    init?(codeModel option: CodeModelOption) {
        let model = option.id.split(separator: "/").last.map(String.init) ?? option.id
        guard let brand = MorphBrand(model: model) ?? MorphBrand(provider: option.provider) else { return nil }
        self = brand
    }

    /// The engine of a model id such as agy/gemini-4-neon-high or claude/claude-opus-5-5, also when the model list
    /// no longer has it; nil for Auto.
    init?(codeModelId id: String) {
        let parts = id.split(separator: "/").map(String.init)
        guard let model = parts.last,
              let brand = MorphBrand(model: model) ?? (parts.count > 1 ? MorphBrand(provider: parts[0]) : nil) else { return nil }
        self = brand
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
        Menu {
            MorphMenuSection(L("Base Branch")) {
                ForEach(branches, id: \.self) { branch in
                    MorphMenuItem(branch, icon: .symbol("arrow.triangle.branch"), isSelected: branch == current, id: "base-\(branch)") {
                        state.codeNewThreadBaseBranch = branch
                    }
                }
            }
        } label: {
            MorphComposerControlLabel(
                glyph: .symbol("arrow.triangle.branch"),
                title: L("Base Branch: %@", current),
                shortTitle: current,
                tint: AnymorphColor.fgSecondary,
                hoverTint: AnymorphColor.fgPrimary,
                titleWeight: .base
            )
        }
        .morphNativeMenuButton(name: "code-base-branch")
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
    @Environment(\.colorScheme) private var colorScheme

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
        let ringLineWidth = CGFloat(MorphChromeStyle.resolved(isDark: colorScheme == .dark).composer.contextRingLineWidth)
        HStack(spacing: 6) {
            ZStack {
                Circle().stroke(AnymorphColor.strokeBase, lineWidth: ringLineWidth)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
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
                .help(L("Summarize the thread to free up context (/compact)"))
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

// MARK: - Slash command popover and @ mentions

/// Scrollable Quick Commands popover shown above the composer when typing `/`.
struct MorphCodeSlashCommandPopover: View {
    private static let coordinateSpaceName = "morphSlashCommandPopover"

    private struct ScrollEdges: Equatable {
        var canScrollUp = false
        var canScrollDown = false
    }

    /// Reference-backed memo held in `@State` so precomputed section headers, hover gate, and latest parent
    /// callbacks stay fresh across `↑`/`↓` highlight changes without invalidating unchanged `Equatable` rows.
    @MainActor
    private final class PopoverMemo {
        var hoverGate = CodeSlashPopoverHoverGate()
        var currentHighlightedIndex: Int = 0
        var onSelect: (MorphCodeSlashCommand) -> Void = { _ in }
        var onHoverIndex: (Int) -> Void = { _ in }

        private var hasCachedHeaders = false
        private var cachedQuery: String = ""
        private var cachedCommandIds: [String] = []
        private var cachedHeaders: [Int: MorphCodeSlashCommand.SectionHeader] = [:]

        func sectionHeaders(
            for commands: [MorphCodeSlashCommand],
            query: String
        ) -> [Int: MorphCodeSlashCommand.SectionHeader] {
            guard query.isEmpty, !commands.isEmpty else { return [:] }
            if hasCachedHeaders,
               cachedQuery == query,
               cachedCommandIds.count == commands.count,
               cachedCommandIds.first == commands.first?.id,
               cachedCommandIds.last == commands.last?.id {
                var allMatch = true
                for idx in commands.indices where !cachedCommandIds[idx].isByteEqual(to: commands[idx].id) {
                    allMatch = false
                    break
                }
                if allMatch {
                    return cachedHeaders
                }
            }
            let built = MorphCodeSlashCommand.sectionHeaders(for: commands, query: query)
            cachedQuery = query
            cachedCommandIds = commands.map(\.id)
            cachedHeaders = built
            hasCachedHeaders = true
            return built
        }
    }

    let commands: [MorphCodeSlashCommand]
    let query: String
    let highlightedIndex: Int
    let keyboardSelectionSeq: Int
    let maxListHeight: CGFloat
    let onSelect: (MorphCodeSlashCommand) -> Void
    let onHoverIndex: (Int) -> Void
    var onManageSkills: (() -> Void)? = nil

    @State private var contentHeight: CGFloat = 0
    @State private var memo = PopoverMemo()
    @State private var scrollEdges = ScrollEdges()

    private var clampedHighlight: Int {
        guard !commands.isEmpty else { return 0 }
        return min(max(0, highlightedIndex), commands.count - 1)
    }

    private var listHeight: CGFloat {
        CGFloat(MorphCodeSlashCommand.popoverListHeight(
            measuredContentHeight: Double(contentHeight),
            itemCount: commands.count,
            maxHeight: Double(maxListHeight)
        ))
    }

    private var commandColumnMinWidth: CGFloat { 128 }

    var body: some View {
        let headers = memo.sectionHeaders(for: commands, query: query)
        let activeHighlight = clampedHighlight
        let minWidth = commandColumnMinWidth
        let _ = {
            memo.currentHighlightedIndex = activeHighlight
            memo.onSelect = onSelect
            memo.onHoverIndex = onHoverIndex
        }()
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 1) {
                    Color.clear
                        .frame(height: 0)
                        .id(MorphCodeSlashCommand.popoverTopAnchorID)
                    ForEach(Array(commands.enumerated()), id: \.element.id) { idx, cmd in
                        if let header = headers[idx] {
                            MorphSlashSectionHeaderView(
                                header: header,
                                hasManageSkills: onManageSkills != nil,
                                onManageSkills: onManageSkills
                            )
                                .equatable()
                                .id(MorphCodeSlashCommand.popoverHeaderID(for: header.section))
                        }
                        MorphSlashCommandRowView(
                            command: cmd,
                            index: idx,
                            isSelected: idx == activeHighlight,
                            commandColumnMinWidth: minWidth,
                            coordinateSpaceName: Self.coordinateSpaceName,
                            onSelect: { [memo] picked in
                                memo.onSelect(picked)
                            },
                            onHoverLocation: { [memo] hoveredIdx, x, y in
                                if memo.hoverGate.shouldAcceptHover(x: x, y: y),
                                   memo.currentHighlightedIndex != hoveredIdx {
                                    memo.onHoverIndex(hoveredIdx)
                                }
                            }
                        )
                        .equatable()
                        .id(MorphCodeSlashCommand.popoverRowID(for: cmd.id))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(contentHeight - height) > 0.5 {
                        contentHeight = height
                    }
                }
                .morphMacScrollLineStep(29)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: ScrollEdges.self) { geo in
                let maxOffset = max(0, geo.contentSize.height - geo.containerSize.height)
                let offsetY = geo.contentOffset.y + geo.contentInsets.top
                return ScrollEdges(
                    canScrollUp: maxOffset > 2 && offsetY > 2,
                    canScrollDown: maxOffset > 2 && (maxOffset - offsetY) > 2
                )
            } action: { _, newValue in
                if scrollEdges != newValue {
                    scrollEdges = newValue
                }
            }
            .mask { scrollEdgeMask }
            .frame(height: listHeight)
            .onHover { inside in
                if !inside {
                    memo.hoverGate.pointerExited()
                }
            }
            .onChange(of: keyboardSelectionSeq) { _, _ in
                memo.hoverGate.beginKeyboardNavigation()
                scrollToHighlighted(proxy: proxy)
            }
            .onChange(of: query) { _, _ in
                proxy.scrollTo(MorphCodeSlashCommand.popoverTopAnchorID, anchor: .top)
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        .padding(6)
        .morphFloatingGlass(.popover, in: RoundedRectangle(cornerRadius: AnymorphRadius.xxl, style: .continuous))
        .morphMacFocusPreserveRegion(.composerAccessory)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Quick Commands"))
    }

    @ViewBuilder
    private var scrollEdgeMask: some View {
        if scrollEdges.canScrollUp || scrollEdges.canScrollDown {
            VStack(spacing: 0) {
                if scrollEdges.canScrollUp {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 10)
                }
                Color.black
                if scrollEdges.canScrollDown {
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                }
            }
        } else {
            Color.black
        }
    }

    private func scrollToHighlighted(proxy: ScrollViewProxy) {
        guard let target = MorphCodeSlashCommand.popoverScrollTarget(
            for: commands,
            highlightedIndex: clampedHighlight
        ) else { return }
        let anchor: UnitPoint?
        switch target.anchor {
        case .top: anchor = .top
        case .automatic: anchor = nil
        case .bottom: anchor = .bottom
        }
        proxy.scrollTo(target.id, anchor: anchor)
    }
}

private struct MorphSlashSectionHeaderView: View, Equatable {
    let header: MorphCodeSlashCommand.SectionHeader
    let hasManageSkills: Bool
    let onManageSkills: (() -> Void)?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.header == rhs.header && lhs.hasManageSkills == rhs.hasManageSkills
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if header.showDivider {
                Rectangle()
                    .fill(AnymorphColor.glassDivider)
                    .frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.top, 5)
                    .padding(.bottom, 6)
            }
            HStack(spacing: 4) {
                Text(header.section.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .lineLimit(1)
                if header.section == .skills {
                    Text("\(header.count)")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(AnymorphColor.fgQuaternary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                if header.section == .skills, let onManageSkills {
                    Button {
                        onManageSkills()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10, weight: .medium))
                            Text(L("Manage"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(AnymorphColor.fgTertiary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L("Manage skills"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, header.showDivider ? 0 : 2)
            .padding(.bottom, 3)
        }
    }
}

private struct MorphSlashCommandRowView: View, Equatable {
    let command: MorphCodeSlashCommand
    let index: Int
    let isSelected: Bool
    let commandColumnMinWidth: CGFloat
    let coordinateSpaceName: String
    let onSelect: (MorphCodeSlashCommand) -> Void
    let onHoverLocation: (Int, Double, Double) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.command == rhs.command
            && lhs.index == rhs.index
            && lhs.isSelected == rhs.isSelected
            && lhs.commandColumnMinWidth == rhs.commandColumnMinWidth
            && lhs.coordinateSpaceName == rhs.coordinateSpaceName
    }

    var body: some View {
        Button {
            onSelect(command)
        } label: {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: command.icon)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(isSelected ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary)
                        .frame(width: 16, alignment: .center)
                    commandLabel
                }
                .frame(minWidth: commandColumnMinWidth, alignment: .leading)
                .layoutPriority(1)

                if !command.detail.isEmpty {
                    Text(command.detail)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                    .fill(isSelected ? AnymorphColor.glassRowHighlight : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .morphPointerCursor()
        .accessibilityLabel(command.detail.isEmpty ? command.command : "\(command.command), \(command.detail)")
        .onContinuousHover(coordinateSpace: .named(coordinateSpaceName)) { phase in
            if case .active(let location) = phase {
                onHoverLocation(index, Double(location.x), Double(location.y))
            }
        }
    }

    @ViewBuilder
    private var commandLabel: some View {
        if command.command.hasPrefix("/") {
            HStack(spacing: 0.5) {
                Text("/")
                    .anymorphText(
                        .footnote,
                        weight: .emphasis,
                        color: isSelected ? AnymorphColor.fgSecondary : AnymorphColor.fgTertiary
                    )
                Text(command.command.dropFirst())
                    .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else {
            Text(command.command)
                .anymorphText(.footnote, weight: .emphasis, color: AnymorphColor.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

extension CodeComposerChip {
    var composerTitle: String {
        switch self {
        case .goal: return L("Goal")
        case .boost: return "Boost"
        case .swarm: return "Swarm"
        case .teamwork: return "Teamwork"
        case .grillMe: return "Grill Me"
        case .learn: return "Learn"
        case .loop(let interval): return "Loop · \(interval)"
        case .review: return "Review"
        case .skill(let name, _): return name
        }
    }

    var composerIcon: String {
        switch self {
        case .goal: return "target"
        case .boost: return "flame"
        case .swarm: return "person.3.sequence"
        case .teamwork: return "person.2.wave.2"
        case .grillMe: return "questionmark.bubble"
        case .learn: return "sparkles.rectangle.stack"
        case .loop: return "repeat"
        case .review: return "checklist"
        case .skill: return "book.closed"
        }
    }

    var composerPlaceholder: String {
        switch self {
        case .goal: return L("Describe your goal")
        case .boost: return L("Describe what to analyze and verify")
        case .swarm: return L("Describe the work to split across agents")
        case .teamwork: return L("Describe the work for the team")
        case .grillMe: return L("Describe the idea or plan to review")
        case .learn: return L("Add what to capture (optional)")
        case .loop: return L("Describe what to repeat")
        case .review: return L("Add review focus (optional)")
        case .skill: return L("Describe the task")
        }
    }
}

/// The character that opened a composer mention: `@` for files, folders, threads, projects and models, `#` for pull
/// requests.
enum MorphComposerMentionTrigger: Equatable {
    case at
    case hash

    var character: Character {
        switch self {
        case .at: return "@"
        case .hash: return "#"
        }
    }
}

/// An `@` or `#` mention being typed in the composer: where its trigger starts, where it ends, and what follows the
/// trigger. Offsets count characters of the composer's text.
struct MorphComposerMention: Equatable {
    /// Offsets are stored as UTF-16 code-unit offsets so lookup and replacement stay O(1) even on 200KB drafts.
    /// Legacy callers passing Character-based offsets can still use `active(in:caret:)` / `caret(old:new:)`.
    let start: Int
    let end: Int
    let query: String
    let trigger: MorphComposerMentionTrigger
    let usesUTF16Offsets: Bool

    init(start: Int, end: Int, query: String, trigger: MorphComposerMentionTrigger = .at, usesUTF16Offsets: Bool = false) {
        self.start = start
        self.end = end
        self.query = query
        self.trigger = trigger
        self.usesUTF16Offsets = usesUTF16Offsets
    }

    /// The prefix that turns a mention into a folder search, as in `@folder:src`.
    static let folderPrefix = "folder:"

    var isFolderSearch: Bool { trigger == .at && query.lowercased().hasPrefix(Self.folderPrefix) }

    /// What the search looks for: the query, or the part after `folder:`.
    var searchText: String {
        isFolderSearch ? String(query.dropFirst(Self.folderPrefix.count)) : query
    }

    /// O(1) mention detection around a UTF-16 caret position reported by `NSTextView` / `UITextView`.
    /// Walks at most 66 characters backward/forward from the caret with zero full-string allocations.
    static func active(in text: String, utf16Caret: Int) -> MorphComposerMention? {
        let utf16 = text.utf16
        let clamped = min(max(0, utf16Caret), utf16.count)
        let caretUTF16 = utf16.index(utf16.startIndex, offsetBy: clamped)
        let caretIdx: String.Index
        if let exact = caretUTF16.samePosition(in: text) {
            caretIdx = exact
        } else {
            var probe = caretUTF16
            while probe > utf16.startIndex && probe.samePosition(in: text) == nil {
                probe = utf16.index(before: probe)
            }
            caretIdx = probe.samePosition(in: text) ?? text.startIndex
        }
        return active(in: text, around: caretIdx, usesUTF16Offsets: true)
    }

    /// Finds the active mention by diffing `old` and `new` directly on UTF-8/String indices without allocating `[Character]`.
    static func active(old: String, new: String) -> MorphComposerMention? {
        let caretIdx = caretIndex(old: old, new: new)
        return active(in: new, around: caretIdx, usesUTF16Offsets: true)
    }

    private static func caretIndex(old: String, new: String) -> String.Index {
        let oldUTF8 = old.utf8
        let newUTF8 = new.utf8
        var oStart = oldUTF8.startIndex
        var nStart = newUTF8.startIndex
        while oStart < oldUTF8.endIndex, nStart < newUTF8.endIndex, oldUTF8[oStart] == newUTF8[nStart] {
            oStart = oldUTF8.index(after: oStart)
            nStart = newUTF8.index(after: nStart)
        }
        var oEnd = oldUTF8.endIndex
        var nEnd = newUTF8.endIndex
        while oEnd > oStart, nEnd > nStart {
            let oPrev = oldUTF8.index(before: oEnd)
            let nPrev = newUTF8.index(before: nEnd)
            if oldUTF8[oPrev] != newUTF8[nPrev] { break }
            oEnd = oPrev
            nEnd = nPrev
        }
        if let exact = nEnd.samePosition(in: new) {
            return exact
        }
        var probe = nEnd
        while probe < newUTF8.endIndex && probe.samePosition(in: new) == nil {
            probe = newUTF8.index(after: probe)
        }
        return probe.samePosition(in: new) ?? new.endIndex
    }

    private static func active(in text: String, around caretIdx: String.Index, usesUTF16Offsets: Bool) -> MorphComposerMention? {
        var startIdx = caretIdx
        var backSteps = 0
        while startIdx > text.startIndex {
            let prev = text.index(before: startIdx)
            if text[prev].isWhitespace { break }
            startIdx = prev
            backSteps += 1
            if backSteps > 66 { return nil }
        }
        guard startIdx < text.endIndex else { return nil }
        let trigger: MorphComposerMentionTrigger
        switch text[startIdx] {
        case "@": trigger = .at
        case "#": trigger = .hash
        default: return nil
        }
        var endIdx = caretIdx
        var forwardSteps = 0
        while endIdx < text.endIndex, !text[endIdx].isWhitespace {
            endIdx = text.index(after: endIdx)
            forwardSteps += 1
            if backSteps + forwardSteps > 66 { return nil }
        }
        let queryStart = text.index(after: startIdx)
        guard queryStart <= endIdx else { return nil }
        let querySlice = text[queryStart..<endIdx]
        guard querySlice.count <= 64 else { return nil }
        switch trigger {
        case .at:
            guard !querySlice.dropFirst().contains("@") else { return nil }
        case .hash:
            guard !querySlice.contains("#") else { return nil }
        }
        let startOffset: Int
        let endOffset: Int
        if usesUTF16Offsets {
            startOffset = text.utf16.distance(from: text.utf16.startIndex, to: startIdx)
            endOffset = text.utf16.distance(from: text.utf16.startIndex, to: endIdx)
        } else {
            startOffset = text.distance(from: text.startIndex, to: startIdx)
            endOffset = text.distance(from: text.startIndex, to: endIdx)
        }
        return MorphComposerMention(
            start: startOffset,
            end: endOffset,
            query: String(querySlice),
            trigger: trigger,
            usesUTF16Offsets: usesUTF16Offsets
        )
    }

    /// Where the caret is after an edit turned `old` into `new`: the end of what the edit inserted.
    static func caret(old: String, new: String) -> Int {
        let idx = caretIndex(old: old, new: new)
        return new.distance(from: new.startIndex, to: idx)
    }

    /// The mention the caret is in: the word before the caret starts with `@` or `#` at the start of the text or
    /// after whitespace, and runs to the next whitespace. A `#` mention holds no second `#`.
    static func active(in text: String, caret: Int) -> MorphComposerMention? {
        let clamped = max(0, caret)
        let caretIdx = text.index(text.startIndex, offsetBy: clamped, limitedBy: text.endIndex) ?? text.endIndex
        return active(in: text, around: caretIdx, usesUTF16Offsets: false)
    }

    /// The text with this mention replaced, and a space after the replacement unless one follows already or
    /// `addsSpace` is false.
    func replacing(in text: String, with replacement: String, addsSpace: Bool = true) -> String {
        let startIdx: String.Index?
        let endIdx: String.Index?
        if usesUTF16Offsets {
            let utf16 = text.utf16
            if start >= 0, end >= start, end <= utf16.count {
                startIdx = utf16.index(utf16.startIndex, offsetBy: start).samePosition(in: text)
                endIdx = utf16.index(utf16.startIndex, offsetBy: end).samePosition(in: text)
            } else {
                startIdx = nil
                endIdx = nil
            }
        } else {
            if start >= 0, end >= start {
                startIdx = text.index(text.startIndex, offsetBy: start, limitedBy: text.endIndex)
                endIdx = text.index(text.startIndex, offsetBy: end, limitedBy: text.endIndex)
            } else {
                startIdx = nil
                endIdx = nil
            }
        }
        guard let startIdx, let endIdx, startIdx <= endIdx else { return text + replacement + " " }
        let after = text[endIdx...]
        let separator = !addsSpace || after.first?.isWhitespace == true ? "" : " "
        var result = text
        result.replaceSubrange(startIdx..<endIdx, with: replacement + separator)
        return result
    }
}

/// A row of the `@` / `#` popover.
enum MorphComposerMentionItem: Identifiable, Equatable {
    /// `@diff`: the working tree's changes.
    case diff
    /// `@folder`: switches the mention to a folder search.
    case folderSearch
    case folder(String)
    case file(String)
    /// `@thread`: another of the member's threads.
    case thread(CodeThread)
    /// `@project`: one of the member's projects.
    case project(CodeProject)
    /// `@model`: a model the request names.
    case model(id: String, name: String)
    /// `#123`: one of the project's pull requests.
    case pullRequest(CodeGitPRSummary)

    var id: String {
        switch self {
        case .diff: return "special:diff"
        case .folderSearch: return "special:folder"
        case .folder(let path): return "folder:" + path
        case .file(let path): return "file:" + path
        case .thread(let thread): return "thread:" + thread.id
        case .project(let project): return "project:" + project.id
        case .model(let id, _): return "model:" + id
        case .pullRequest(let pr): return "pr:\(pr.number)"
        }
    }

    var label: String {
        switch self {
        case .diff: return "@diff"
        case .folderSearch: return "@folder"
        case .folder(let path), .file(let path): return path
        case .thread(let thread):
            let title = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? thread.id : title
        case .project(let project): return project.name
        case .model(let id, let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? id : trimmed
        case .pullRequest(let pr): return "#\(pr.number) \(pr.title)"
        }
    }

    var detail: String? {
        switch self {
        case .diff: return L("Current Changes")
        case .folderSearch: return L("Mention Folder")
        case .folder, .file: return nil
        case .thread(let thread):
            if let branch = thread.branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
                return branch
            }
            return L("Threads")
        case .project: return L("Projects")
        case .model: return L("Models")
        case .pullRequest(let pr):
            let parts = [pr.isDraft == true ? L("Draft") : pr.state.lowercased(), pr.headRefName ?? ""]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? L("Pull Requests") : parts.joined(separator: " · ")
        }
    }

    var icon: String {
        switch self {
        case .diff: return "plus.forwardslash.minus"
        case .folderSearch, .folder: return "folder"
        case .file: return "doc.text"
        case .thread: return "bubble.left"
        case .project: return "folder"
        case .model: return "cpu"
        case .pullRequest: return "arrow.triangle.pull"
        }
    }

    /// The reference the row adds to the composer: a thread, project, model or pull request. Diff, folder and file
    /// rows complete as text and have none.
    var contextReference: CodeContextReference? {
        switch self {
        case .diff, .folderSearch, .folder, .file:
            return nil
        case .thread(let thread):
            return CodeContextReference(kind: .thread, id: thread.id, label: label, title: thread.title, branch: thread.branch)
        case .project(let project):
            return CodeContextReference(kind: .project, id: project.id, label: project.name, workspacePath: project.workspacePath)
        case .model(let id, _):
            return CodeContextReference(kind: .model, id: id, label: label, modelId: id)
        case .pullRequest(let pr):
            return CodeContextReference(pullRequest: pr)
        }
    }

    private final class MentionSearchCache: @unchecked Sendable {
        struct IndexedThread {
            let thread: CodeThread
            let lowerTitle: String
            let lowerBranch: String?
        }

        struct IndexedProject {
            let project: CodeProject
            let lowerName: String
        }

        struct IndexedFolder {
            let folder: String
            let lowerFolder: String
        }

        static let shared = MentionSearchCache()
        private let lock = NSLock()

        private var cachedThreadsSource: [CodeThread] = []
        private var cachedThreadsBufferAddress: UnsafeRawPointer?
        private var cachedIndexedThreads: [IndexedThread] = []

        private var cachedProjectsSource: [CodeProject] = []
        private var cachedProjectsBufferAddress: UnsafeRawPointer?
        private var cachedIndexedProjects: [IndexedProject] = []

        private var cachedFilesSource: [String] = []
        private var cachedFilesBufferAddress: UnsafeRawPointer?
        private var cachedAncestorFolders: [IndexedFolder] = []

        private static func bufferAddress<T>(_ array: [T]) -> UnsafeRawPointer? {
            array.withUnsafeBufferPointer { $0.baseAddress.map(UnsafeRawPointer.init) }
        }

        func indexedThreads(for threads: [CodeThread]) -> [IndexedThread] {
            guard !threads.isEmpty else { return [] }
            let addr = Self.bufferAddress(threads)
            lock.lock()
            if cachedThreadsSource.count == threads.count, addr != nil, cachedThreadsBufferAddress == addr {
                let hit = cachedIndexedThreads
                lock.unlock()
                return hit
            }
            lock.unlock()

            var built: [IndexedThread] = []
            built.reserveCapacity(threads.count)
            for thread in threads where !thread.isArchived && !thread.isSideChat {
                built.append(IndexedThread(
                    thread: thread,
                    lowerTitle: thread.title.lowercased(),
                    lowerBranch: thread.branch?.lowercased()
                ))
            }

            lock.lock()
            cachedThreadsSource = threads
            cachedThreadsBufferAddress = Self.bufferAddress(cachedThreadsSource)
            cachedIndexedThreads = built
            lock.unlock()
            return built
        }

        func indexedProjects(for projects: [CodeProject]) -> [IndexedProject] {
            guard !projects.isEmpty else { return [] }
            let addr = Self.bufferAddress(projects)
            lock.lock()
            if cachedProjectsSource.count == projects.count, addr != nil, cachedProjectsBufferAddress == addr {
                let hit = cachedIndexedProjects
                lock.unlock()
                return hit
            }
            lock.unlock()

            let built = projects.map { IndexedProject(project: $0, lowerName: $0.name.lowercased()) }

            lock.lock()
            cachedProjectsSource = projects
            cachedProjectsBufferAddress = Self.bufferAddress(cachedProjectsSource)
            cachedIndexedProjects = built
            lock.unlock()
            return built
        }

        func ancestorFolders(for files: [String]) -> [IndexedFolder] {
            guard !files.isEmpty else { return [] }
            let addr = Self.bufferAddress(files)
            lock.lock()
            if cachedFilesSource.count == files.count {
                if (addr != nil && cachedFilesBufferAddress == addr)
                    || (cachedFilesSource.first == files.first && cachedFilesSource.last == files.last && cachedFilesSource == files) {
                    let hit = cachedAncestorFolders
                    lock.unlock()
                    return hit
                }
            }
            lock.unlock()

            var seenFolders = Set<String>()
            var folders: [IndexedFolder] = []
            for file in files {
                var parts = file.split(separator: "/").dropLast()
                while !parts.isEmpty {
                    let folder = parts.joined(separator: "/") + "/"
                    if seenFolders.insert(folder).inserted {
                        folders.append(IndexedFolder(folder: folder, lowerFolder: folder.lowercased()))
                    }
                    parts = parts.dropLast()
                }
            }
            folders.sort { $0.folder.count < $1.folder.count }

            lock.lock()
            cachedFilesSource = files
            cachedFilesBufferAddress = Self.bufferAddress(cachedFilesSource)
            cachedAncestorFolders = folders
            lock.unlock()
            return folders
        }
    }

    /// The rows for a mention.
    ///
    /// `#` lists pull requests: every one for a bare `#`, numbers starting with a typed number first, then titles and
    /// head branches holding the query. A folder search (`@folder:`) lists the folders that hold the matching files.
    /// Any other `@` lists `@diff` and `@folder` while the query could still name them, the matching files, and the
    /// matching threads (not archived, not side chats, not the current one), projects and models; files take at most
    /// half the rows left when any of those match, so they stay in reach.
    static func items(
        for mention: MorphComposerMention,
        files: [String],
        threads: [CodeThread] = [],
        projects: [CodeProject] = [],
        models: [(id: String, name: String)] = [],
        pullRequests: [CodeGitPRSummary] = [],
        currentThreadId: String? = nil,
        limit: Int = 10,
        codeCatalogIndex: CodeCatalogIndex? = nil
    ) -> [MorphComposerMentionItem] {
        let needle = mention.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard limit > 0 else { return [] }

        if mention.trigger == .hash {
            return pullRequestItems(needle: needle, pullRequests: pullRequests, limit: limit)
        }

        if mention.isFolderSearch {
            let cachedFolders = MentionSearchCache.shared.ancestorFolders(for: files)
            if needle.isEmpty {
                return cachedFolders.prefix(limit).map { .folder($0.folder) }
            }
            var matched: [MorphComposerMentionItem] = []
            matched.reserveCapacity(min(limit, cachedFolders.count))
            for entry in cachedFolders where entry.lowerFolder.contains(needle) {
                matched.append(.folder(entry.folder))
                if matched.count >= limit { break }
            }
            return matched
        }

        var specials: [MorphComposerMentionItem] = []
        if "diff".hasPrefix(needle) {
            specials.append(.diff)
        }
        if "folder".hasPrefix(needle) {
            specials.append(.folderSearch)
        }
        if specials.count > limit {
            specials = Array(specials.prefix(limit))
        }

        let remaining = limit - specials.count
        guard remaining > 0 else { return specials }

        var threadItems: [MorphComposerMentionItem] = []
        if let codeCatalogIndex {
            let searchLimit = remaining + (currentThreadId == nil ? 0 : 1) + 2
            let matches = codeCatalogIndex.search(query: needle, includeArchived: false, limit: searchLimit)
            threadItems.reserveCapacity(min(remaining, matches.count))
            for match in matches {
                let thread = match.thread
                guard !thread.isArchived, !thread.isSideChat, thread.id != currentThreadId else { continue }
                threadItems.append(.thread(thread))
                if threadItems.count >= remaining { break }
            }
        } else {
            let indexedThreads = MentionSearchCache.shared.indexedThreads(for: threads)
            threadItems.reserveCapacity(min(remaining, indexedThreads.count))
            for entry in indexedThreads {
                guard entry.thread.id != currentThreadId else { continue }
                if needle.isEmpty
                    || entry.lowerTitle.contains(needle)
                    || entry.lowerBranch?.contains(needle) == true {
                    threadItems.append(.thread(entry.thread))
                    if threadItems.count >= remaining { break }
                }
            }
        }

        let indexedProjects = MentionSearchCache.shared.indexedProjects(for: projects)
        var projectItems: [MorphComposerMentionItem] = []
        projectItems.reserveCapacity(min(remaining, indexedProjects.count))
        for entry in indexedProjects {
            if needle.isEmpty || entry.lowerName.contains(needle) {
                projectItems.append(.project(entry.project))
                if projectItems.count >= remaining { break }
            }
        }

        var seenModels = Set<String>()
        var modelItems: [MorphComposerMentionItem] = []
        modelItems.reserveCapacity(min(remaining, models.count))
        for model in models {
            if (needle.isEmpty || model.name.lowercased().contains(needle) || model.id.lowercased().contains(needle)),
               seenModels.insert(model.id).inserted {
                modelItems.append(.model(id: model.id, name: model.name))
                if modelItems.count >= remaining { break }
            }
        }

        let others = threadItems.count + projectItems.count + modelItems.count
        let fileBudget = others == 0 ? remaining : max(remaining - others, remaining / 2)
        let fileItems = files.prefix(max(0, fileBudget)).map { MorphComposerMentionItem.file($0) }

        // Threads, projects and models share what files leave, one of each in turn, so no kind crowds out the rest.
        var otherBudget = remaining - fileItems.count
        var taken = [0, 0, 0]
        let groups = [threadItems, projectItems, modelItems]
        while otherBudget > 0 {
            var tookAny = false
            for index in groups.indices where otherBudget > 0 && taken[index] < groups[index].count {
                taken[index] += 1
                otherBudget -= 1
                tookAny = true
            }
            if !tookAny { break }
        }
        let otherItems = groups.indices.flatMap { groups[$0].prefix(taken[$0]) }
        return specials + fileItems + otherItems
    }

    /// The pull requests for a `#` mention: all of them for a bare `#`; numbers starting with a typed number first,
    /// then titles and head branches holding the query.
    private static func pullRequestItems(
        needle: String,
        pullRequests: [CodeGitPRSummary],
        limit: Int
    ) -> [MorphComposerMentionItem] {
        var seen = Set<Int>()
        let unique = pullRequests.filter { seen.insert($0.number).inserted }
        guard !needle.isEmpty else { return unique.prefix(limit).map { .pullRequest($0) } }
        let byNumber = needle.allSatisfy(\.isNumber)
            ? unique.filter { String($0.number).hasPrefix(needle) }
            : []
        let numbered = Set(byNumber.map(\.number))
        let byText = unique.filter { pr in
            !numbered.contains(pr.number)
                && (pr.title.lowercased().contains(needle) || pr.headRefName?.lowercased().contains(needle) == true)
        }
        return (byNumber + byText).prefix(limit).map { .pullRequest($0) }
    }
}
