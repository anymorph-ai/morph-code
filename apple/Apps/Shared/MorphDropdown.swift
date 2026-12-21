import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Native Menu Rows & Floating Interactive Popovers
//
// List-style pickers and command menus use system `Menu` (`.morphNativeMenuButton(name:)`) with `MorphMenuItem`,
// `MorphMenuSubmenu`, `MorphMenuSection`, and `MorphMenuDivider` so macOS 26+ / iOS 26+ draw native Liquid Glass
// refraction, 13pt/11pt menu typography, checkmarks, badges, submenus, and type-to-select.
//
// Rich interactive surfaces that a system menu cannot host (the Effort tachometer dial and Context usage breakdown)
// use `MorphDropdown` as a floating Liquid Glass popover matched to the Overview panel's surface and typography.

/// Where a floating popover opens from its trigger button.
public struct MorphDropdownPlacement: Equatable, Sendable {
    enum Edge: Equatable, Sendable {
        case above, below
    }

    enum Side: Equatable, Sendable {
        case leading, trailing
    }

    let edge: Edge
    let side: Side

    /// Over the button, lined up with its leading edge.
    public static let aboveLeading = MorphDropdownPlacement(edge: .above, side: .leading)
    /// Over the button, lined up with its trailing edge.
    public static let aboveTrailing = MorphDropdownPlacement(edge: .above, side: .trailing)
    /// Under the button, lined up with its leading edge.
    public static let belowLeading = MorphDropdownPlacement(edge: .below, side: .leading)
    /// Under the button, lined up with its trailing edge.
    public static let belowTrailing = MorphDropdownPlacement(edge: .below, side: .trailing)
}

extension EnvironmentValues {
    /// Whether the popover this label opens is showing, so the label keeps its hover plate while open.
    @Entry var morphDropdownIsOpen = false
    /// Actions a custom popover's rows can invoke on its hosting popover.
    @Entry var morphMenuActions = MorphMenuActions()
}

/// Actions a view inside `MorphDropdown` can invoke on its hosting popover.
struct MorphMenuActions {
    /// Closes the open popover.
    var dismiss: @MainActor () -> Void = {}
}

// MARK: - Native Menu Rows (for SwiftUI `Menu` / `.contextMenu`)

/// The mark in front of a menu row.
public enum MorphMenuIcon {
    case none
    case symbol(String)
    case brand(MorphBrand)
}

/// A small tag attached to a menu row, such as Medium's Recommended badge.
public struct MorphMenuTag {
    let text: String

    public init(_ text: String) {
        self.text = text
    }
}

/// Renders template-sized monochrome brand glyphs cached for native system `Menu` rows.
@MainActor
private enum MorphBrandMenuImage {
    #if os(macOS)
    private static var cache: [MorphBrand: NSImage] = [:]

    static func swiftUIImage(for brand: MorphBrand) -> Image? {
        if let cached = cache[brand] {
            return Image(nsImage: cached)
        }
        guard brand != .morph, let source = NSImage(named: brand.assetName) else {
            return nil
        }
        let targetSize = NSSize(width: 14, height: 14)
        let resized = NSImage(size: targetSize, flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        resized.isTemplate = true
        cache[brand] = resized
        return Image(nsImage: resized)
    }
    #else
    private static var cache: [MorphBrand: UIImage] = [:]

    static func swiftUIImage(for brand: MorphBrand) -> Image? {
        if let cached = cache[brand] {
            return Image(uiImage: cached)
        }
        guard brand != .morph, let source = UIImage(named: brand.assetName) else {
            return nil
        }
        let targetSize = CGSize(width: 16, height: 16)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let rendered = renderer.image { _ in
            source.draw(in: CGRect(origin: .zero, size: targetSize))
        }.withRenderingMode(.alwaysTemplate)
        cache[brand] = rendered
        return Image(uiImage: rendered)
    }
    #endif
}

/// One choice or action inside a native system `Menu`: native checkmark when selected, optional SF Symbol or template
/// brand glyph, optional second-line subtitle, and optional macOS trailing badge.
public struct MorphMenuItem: View {
    private let id: String
    private let title: String
    private let subtitle: String?
    private let icon: MorphMenuIcon
    private let tag: MorphMenuTag?
    private let trailing: String?
    private let isSelected: Bool
    private let isMuted: Bool
    private let isEnabled: Bool
    private let action: () -> Void

    public init(
        _ title: String,
        subtitle: String? = nil,
        icon: MorphMenuIcon = .none,
        tag: MorphMenuTag? = nil,
        trailing: String? = nil,
        isSelected: Bool = false,
        isMuted: Bool = false,
        isEnabled: Bool = true,
        id: String? = nil,
        action: @escaping () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.tag = tag
        self.trailing = trailing
        self.isSelected = isSelected
        self.isMuted = isMuted
        self.isEnabled = isEnabled
        self.action = action
    }

    public var body: some View {
        #if os(macOS)
        let badge = MorphNativeMenuFormatting.badgeText(tag: tag?.text, trailing: trailing)
        if let badge {
            rowControl
                .disabled(!isEnabled)
                .badge(Text(badge))
        } else {
            rowControl
                .disabled(!isEnabled)
        }
        #else
        rowControl
            .disabled(!isEnabled)
        #endif
    }

    @ViewBuilder
    private var rowControl: some View {
        if isSelected {
            Toggle(isOn: Binding(get: { true }, set: { _ in action() })) {
                rowLabel
            }
        } else {
            Button(action: action) {
                rowLabel
            }
        }
    }

    @ViewBuilder
    private var rowLabel: some View {
        let cleanTitle = MorphNativeMenuFormatting.singleLine(title)
        #if os(macOS)
        let cleanSubtitle: String? = subtitle.flatMap {
            let line = MorphNativeMenuFormatting.singleLine($0)
            return line.isEmpty ? nil : line
        }
        #else
        let cleanSubtitle = MorphNativeMenuFormatting.iosSubtitle(subtitle: subtitle, tag: tag?.text, trailing: trailing)
        #endif

        switch icon {
        case .none:
            Text(cleanTitle)
            if let cleanSubtitle {
                Text(cleanSubtitle)
            }
        case .symbol(let name):
            Label(cleanTitle, systemImage: name)
            if let cleanSubtitle {
                Text(cleanSubtitle)
            }
        case .brand(let brand):
            if let brandImage = MorphBrandMenuImage.swiftUIImage(for: brand) {
                Label {
                    Text(cleanTitle)
                } icon: {
                    brandImage
                }
            } else {
                Text(cleanTitle)
            }
            if let cleanSubtitle {
                Text(cleanSubtitle)
            }
        }
    }
}

/// A native submenu inside a system `Menu`. Shows its current value as a trailing badge on macOS and as a second line
/// on iPhone and iPad.
public struct MorphMenuSubmenu<Content: View>: View {
    private let id: String
    private let title: String
    private let value: String?
    private let icon: MorphMenuIcon
    private let content: () -> Content

    public init(
        _ title: String,
        value: String? = nil,
        icon: MorphMenuIcon = .none,
        width: CGFloat = 280,
        id: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.id = id ?? title
        self.title = title
        self.value = value
        self.icon = icon
        self.content = content
    }

    public var body: some View {
        let cleanTitle = MorphNativeMenuFormatting.singleLine(title)
        let cleanValue: String? = value.flatMap {
            let line = MorphNativeMenuFormatting.singleLine($0, limit: 36)
            return line.isEmpty ? nil : line
        }
        let submenu = Menu {
            content()
        } label: {
            switch icon {
            case .none:
                Text(cleanTitle)
            case .symbol(let name):
                Label(cleanTitle, systemImage: name)
            case .brand(let brand):
                if let brandImage = MorphBrandMenuImage.swiftUIImage(for: brand) {
                    Label {
                        Text(cleanTitle)
                    } icon: {
                        brandImage
                    }
                } else {
                    Text(cleanTitle)
                }
            }
            #if os(iOS)
            if let cleanValue {
                Text(cleanValue)
            }
            #endif
        }
        #if os(macOS)
        if let cleanValue {
            submenu.badge(Text(cleanValue))
        } else {
            submenu
        }
        #else
        submenu
        #endif
    }
}

/// A native section inside a system `Menu`, pairing a section header title with an optional status suffix.
public struct MorphMenuSection<Content: View>: View {
    private let header: String
    private let content: Content

    public init(_ title: String, status: String? = nil, @ViewBuilder content: () -> Content) {
        self.header = MorphNativeMenuFormatting.sectionTitle(title, status: status)
        self.content = content()
    }

    public var body: some View {
        Section(header) {
            content
        }
    }
}

/// A native divider between groups of system menu items.
public struct MorphMenuDivider: View {
    public init() {}

    public var body: some View {
        Divider()
    }
}

/// Standalone header fallback for callers that place a header outside a `MorphMenuSection`.
public struct MorphMenuSectionHeader: View {
    private let header: String

    public init(_ title: String, status: String? = nil) {
        self.header = MorphNativeMenuFormatting.sectionTitle(title, status: status)
    }

    public var body: some View {
        Text(header)
            .disabled(true)
    }
}

/// A quiet informational line inside a native system `Menu` (non-selectable hint or footer).
public struct MorphMenuNote: View {
    private let text: String

    public init(_ text: String) {
        self.text = MorphNativeMenuFormatting.singleLine(text, limit: 96)
    }

    public var body: some View {
        Text(text)
            .disabled(true)
    }
}

// MARK: - Popover Chrome Rows (for rich custom popovers like Context Usage)

/// Hairline divider inside a floating Liquid Glass popover (`MorphDropdown`).
public struct MorphPopoverDivider: View {
    public init() {}

    public var body: some View {
        Rectangle()
            .fill(AnymorphColor.glassDivider)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

/// Overview-matched interactive row inside a floating Liquid Glass popover (`CodeContextUsageMeter`):
/// 13pt title, 11pt optional subtitle, 11.5pt leading symbol, quiet 12pt trailing hint, and r6 glass hover plate.
public struct MorphPopoverActionRow: View {
    private let title: String
    private let subtitle: String?
    private let systemImage: String?
    private let trailing: String?
    private let isEnabled: Bool
    private let action: () -> Void

    @State private var isHovered = false
    @Environment(\.morphMenuActions) private var actions

    public init(
        _ title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        trailing: String? = nil,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.trailing = trailing
        self.isEnabled = isEnabled
        self.action = action
    }

    public var body: some View {
        Button {
            actions.dismiss()
            action()
        } label: {
            HStack(alignment: subtitle == nil ? .center : .top, spacing: 7) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(isEnabled ? AnymorphColor.fgTertiary : AnymorphColor.fgDisabled)
                        .frame(width: 14, height: subtitle == nil ? 14 : 16)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .anymorphText(
                            .footnote,
                            weight: .base,
                            color: isEnabled ? AnymorphColor.fgPrimary : AnymorphColor.fgDisabled
                        )
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(isEnabled ? AnymorphColor.fgTertiary : AnymorphColor.fgDisabled)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                if let trailing, !trailing.isEmpty {
                    Text(trailing)
                        .anymorphText(
                            .caption,
                            weight: .base,
                            color: isEnabled ? AnymorphColor.fgQuaternary : AnymorphColor.fgDisabled,
                            tabular: true
                        )
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, subtitle == nil ? 5 : 4.5)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous)
                    .fill(isEnabled && isHovered ? AnymorphColor.glassRowHighlight : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.sm, style: .continuous))
        }
        .buttonStyle(.morphPlain)
        .disabled(!isEnabled)
        .onHover { isHovered = $0 }
        .morphPointerCursor()
    }
}

// MARK: - Floating Interactive Popover Button

/// A button that opens a floating Liquid Glass popover for rich interactive content (Effort dial, Context meter).
public struct MorphDropdown<Label: View, Content: View>: View {
    @MainActor
    private final class HoverCoordinator {
        var openedByHover = false
        var hoveredTrigger = false
        var hoveredPanel = false
        var hoverRevision = 0
    }

    private let placement: MorphDropdownPlacement
    private let width: CGFloat
    private let name: String?
    private let openSerial: Int
    private let openOnHover: Bool
    private let onPresentationChange: ((Bool) -> Void)?
    private let content: () -> Content
    private let label: Label
    @State private var isPresented = false
    @State private var hover = HoverCoordinator()

    public init(
        placement: MorphDropdownPlacement = .belowLeading,
        width: CGFloat = 248,
        name: String? = nil,
        openSerial: Int = 0,
        openOnHover: Bool = false,
        onPresentationChange: ((Bool) -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: () -> Label
    ) {
        self.placement = placement
        self.width = width
        self.name = name
        self.openSerial = openSerial
        self.openOnHover = openOnHover
        self.onPresentationChange = onPresentationChange
        self.content = content
        self.label = label()
    }

    public var body: some View {
        Button {
            if openOnHover {
                if isPresented && !hover.openedByHover {
                    isPresented = false
                } else {
                    hover.openedByHover = false
                    hover.hoverRevision &+= 1
                    isPresented = true
                }
            } else {
                isPresented.toggle()
            }
        } label: {
            label.environment(\.morphDropdownIsOpen, isPresented)
        }
        .buttonStyle(.morphPlain)
        .accessibilityIdentifier(name ?? "")
        .onHover { inside in
            guard openOnHover else { return }
            hover.hoveredTrigger = inside
            hover.hoverRevision &+= 1
            let revision = hover.hoverRevision
            if inside {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(140))
                    guard hover.hoverRevision == revision, hover.hoveredTrigger, !isPresented else { return }
                    hover.openedByHover = true
                    isPresented = true
                }
            } else {
                scheduleHoverClose(revision: revision)
            }
        }
        .morphDropdown(
            isPresented: $isPresented,
            placement: placement,
            width: width
        ) {
            if openOnHover {
                content()
                    .contentShape(Rectangle())
                    .onHover { inside in
                        hover.hoveredPanel = inside
                        hover.hoverRevision &+= 1
                        let revision = hover.hoverRevision
                        if !inside {
                            scheduleHoverClose(revision: revision)
                        }
                    }
            } else {
                content()
            }
        }
        .onChange(of: openSerial) { _, _ in
            isPresented.toggle()
        }
        .onChange(of: isPresented) { _, presented in
            onPresentationChange?(presented)
            if !presented {
                hover.openedByHover = false
                hover.hoveredPanel = false
                hover.hoverRevision &+= 1
            }
        }
    }

    private func scheduleHoverClose(revision: Int) {
        guard openOnHover, hover.openedByHover else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard hover.hoverRevision == revision, !hover.hoveredTrigger, !hover.hoveredPanel else { return }
            hover.openedByHover = false
            isPresented = false
        }
    }
}

extension View {
    /// Shows a floating Liquid Glass popover from this view while `isPresented` is true.
    func morphDropdown<Content: View>(
        isPresented: Binding<Bool>,
        placement: MorphDropdownPlacement,
        width: CGFloat,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(macOS)
        background(
            MorphDropdownAnchor(
                isPresented: isPresented,
                placement: placement,
                width: width,
                content: content
            )
        )
        #else
        popover(isPresented: isPresented, attachmentAnchor: .rect(.bounds), arrowEdge: placement.edge == .above ? .bottom : .top) {
            MorphDropdownPopover(isPresented: isPresented, width: width, content: content)
        }
        #endif
    }
}

// MARK: - Popover Card Container

/// The card a floating popover's content sits on. On macOS, sizes its panel from content height and scrolls when the
/// screen is shorter than the popover.
struct MorphDropdownCard<Content: View>: View {
    let width: CGFloat
    let layout: MorphDropdownLayout?
    var usesExternalGlassBacking: Bool = false
    @ViewBuilder let content: Content

    static var radius: CGFloat { CGFloat(MorphFloatingGlassStyle.light.popoverCornerRadius) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        if usesExternalGlassBacking {
            bodyStack
                .frame(width: width)
                .clipShape(shape)
        } else {
            bodyStack
                .frame(width: width)
                .morphFloatingGlass(.popover, in: shape)
        }
    }

    @ViewBuilder
    private var bodyStack: some View {
        let stack = VStack(alignment: .leading, spacing: 0) {
            content
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            layout?.contentHeightChanged(height)
        }
        if let maxHeight = layout?.maxContentHeight {
            ScrollView(.vertical) {
                stack
            }
            .frame(height: maxHeight)
        } else {
            stack
        }
    }
}

/// The height a Mac popover's content wants, and the height it scrolls in when the screen has less room.
@MainActor
@Observable
final class MorphDropdownLayout {
    private(set) var maxContentHeight: CGFloat?
    @ObservationIgnored private(set) var contentHeight: CGFloat = 0
    @ObservationIgnored var onContentHeightChange: (() -> Void)?

    func contentHeightChanged(_ height: CGFloat) {
        guard abs(height - contentHeight) > 0.5 else { return }
        contentHeight = height
        onContentHeightChange?()
    }

    func setMaxContentHeight(_ height: CGFloat?) {
        if maxContentHeight != height {
            maxContentHeight = height
        }
    }

    func reset() {
        maxContentHeight = nil
        contentHeight = 0
    }
}

// MARK: - iPhone and iPad Popover

#if os(iOS)
private struct MorphDropdownPopover<Content: View>: View {
    @Binding var isPresented: Bool
    let width: CGFloat
    let content: () -> Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            innerStack
            ScrollView(.vertical) {
                innerStack
            }
        }
        .frame(width: width)
        .environment(\.morphMenuActions, MorphMenuActions(dismiss: { isPresented = false }))
        .presentationCompactAdaptation(.popover)
        .modifier(MorphPopoverGlassPresentationBackground())
    }

    private var innerStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MorphPopoverGlassPresentationBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), !reduceTransparency {
            content
        } else {
            content.presentationBackground(AnymorphColor.menuSurface)
        }
        #else
        content.presentationBackground(AnymorphColor.menuSurface)
        #endif
    }
}
#endif

// MARK: - Mac Floating Popover Panel

#if os(macOS)
/// Sits behind the trigger button and shows the floating popover panel while `isPresented` is true.
private struct MorphDropdownAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let placement: MorphDropdownPlacement
    let width: CGFloat
    let content: () -> Content

    func makeCoordinator() -> MorphDropdownController {
        MorphDropdownController()
    }

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        let controller = context.coordinator
        guard isPresented || controller.isActive else { return }
        let binding = $isPresented
        controller.onClose = { binding.wrappedValue = false }
        controller.request(
            isPresented: isPresented,
            anchor: view,
            placement: placement,
            width: width,
            contentBuilder: isPresented ? { AnyView(content()) } : nil
        )
    }

    static func dismantleNSView(_ view: NSView, coordinator: MorphDropdownController) {
        coordinator.close(notify: false)
    }
}

/// A borderless panel that never steals keyboard focus from the window so the composer keeps its text and selection.
private final class MorphDropdownPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click act immediately though the panel is not the key window.
private final class MorphDropdownHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Observable content box so live popover updates refresh inside the existing `NSHostingView`
/// without reassigning `hosting.rootView` or tearing down `MorphDropdownCard`.
@MainActor
@Observable
private final class MorphDropdownContentBox {
    var width: CGFloat
    var content: AnyView

    init(width: CGFloat, content: AnyView) {
        self.width = width
        self.content = content
    }
}

private struct MorphDropdownRootHostView: View {
    let box: MorphDropdownContentBox
    let layout: MorphDropdownLayout

    var body: some View {
        MorphDropdownCard(width: box.width, layout: layout, usesExternalGlassBacking: true) {
            box.content
        }
        .environment(\.morphMenuActions, MorphMenuActions(dismiss: { MorphDropdownStack.shared.closeAll() }))
    }
}

/// Opens, sizes, places, and closes one floating popover panel.
@MainActor
final class MorphDropdownController {
    var onClose: (() -> Void)?
    let layout = MorphDropdownLayout()
    fileprivate private(set) var panel: NSPanel?
    private var glassContainer: MorphMacGlassContainerView?
    private var hosting: MorphDropdownHostingView?
    private var contentBox: MorphDropdownContentBox?
    private weak var anchor: NSView?
    private var placement = MorphDropdownPlacement.belowLeading
    private var width: CGFloat = 248
    private var wantsOpen = false
    private var pendingContentBuilder: (() -> AnyView)?
    private var isApplyScheduled = false
    private var isLayoutScheduled = false

    var isActive: Bool {
        wantsOpen || panel != nil || isApplyScheduled
    }

    var cardScreenFrame: NSRect? {
        guard let panel else { return nil }
        let inset = glassContainer?.currentShadowInset ?? 0
        return panel.frame.insetBy(dx: inset, dy: inset)
    }

    func containsWindowPoint(_ point: NSPoint) -> Bool {
        guard let glassContainer else { return true }
        return glassContainer.cardBounds.contains(point)
    }

    init() {
        layout.onContentHeightChange = { [weak self] in
            self?.scheduleLayout()
        }
    }

    func request(
        isPresented: Bool,
        anchor: NSView,
        placement: MorphDropdownPlacement,
        width: CGFloat,
        contentBuilder: (() -> AnyView)?
    ) {
        if !isPresented && !wantsOpen && panel == nil && !isApplyScheduled {
            return
        }
        let geometryChanged = self.placement != placement || abs(self.width - width) > 0.5 || self.anchor !== anchor
        self.anchor = anchor
        self.placement = placement
        self.width = width
        wantsOpen = isPresented
        pendingContentBuilder = contentBuilder
        if geometryChanged && panel != nil && isPresented {
            scheduleLayout()
        }
        guard !isApplyScheduled else { return }
        isApplyScheduled = true
        Task { @MainActor [weak self] in
            self?.apply()
        }
    }

    private func apply() {
        isApplyScheduled = false
        let builder = pendingContentBuilder
        pendingContentBuilder = nil
        guard wantsOpen, let builder, let anchor, let window = anchor.window, window.isVisible else {
            close(notify: wantsOpen)
            return
        }
        let builtContent = builder()
        if let contentBox, hosting != nil {
            if abs(contentBox.width - width) > 0.5 {
                contentBox.width = width
            }
            contentBox.content = builtContent
            return
        }
        let box = MorphDropdownContentBox(width: width, content: builtContent)
        contentBox = box
        let root = AnyView(MorphDropdownRootHostView(box: box, layout: layout))
        open(root: root, from: window)
    }

    private func open(root: AnyView, from window: NSWindow) {
        let panel = MorphDropdownPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 10),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.appearance = window.effectiveAppearance
        panel.setAccessibilityRole(.popover)

        let hosting = MorphDropdownHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        let glassContainer = MorphMacGlassContainerView(
            contentView: hosting,
            cornerRadius: MorphDropdownCard<EmptyView>.radius,
            isCapsule: false,
            isInteractive: false
        )
        glassContainer.appearance = window.effectiveAppearance
        glassContainer.rebuildBackingIfNeeded(force: false)
        glassContainer.onShadowMetricsChanged = { [weak self] in
            self?.scheduleLayout()
        }
        panel.hasShadow = glassContainer.usesNativeWindowShadow
        panel.contentView = glassContainer
        self.glassContainer = glassContainer
        self.hosting = hosting
        self.panel = panel

        layout.reset()
        layout.contentHeightChanged(hosting.fittingSize.height)
        MorphDropdownStack.shared.push(self, over: window)
        layoutPanel()

        panel.alphaValue = 0
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
        if panel.hasShadow {
            Task { @MainActor [weak panel] in
                try? await Task.sleep(for: .milliseconds(60))
                if panel?.hasShadow == true {
                    panel?.invalidateShadow()
                }
            }
        }
    }

    func close(notify: Bool) {
        wantsOpen = false
        pendingContentBuilder = nil
        guard let panel else { return }
        self.panel = nil
        glassContainer?.onShadowMetricsChanged = nil
        glassContainer = nil
        hosting = nil
        contentBox = nil
        MorphDropdownStack.shared.remove(self)
        panel.orderOut(nil)
        panel.contentView = nil
        layout.reset()
        if notify {
            onClose?()
        }
    }

    private func scheduleLayout() {
        guard !isLayoutScheduled else { return }
        isLayoutScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLayoutScheduled = false
            self.layoutPanel()
        }
    }

    private func layoutPanel() {
        guard let panel, let anchor, let window = anchor.window else { return }
        let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        let natural = max(layout.contentHeight, 1)
        var size = CGSize(width: width, height: natural)

        let roomAbove = screen.maxY - button.maxY - gap - margin
        let roomBelow = button.minY - screen.minY - gap - margin
        let goesAbove = placement.edge == .above
            ? natural <= roomAbove || roomAbove >= roomBelow
            : natural > roomBelow && roomAbove > roomBelow
        size.height = min(natural, goesAbove ? roomAbove : roomBelow)
        var origin = CGPoint(
            x: placement.side == .leading ? button.minX : button.maxX - size.width,
            y: goesAbove ? button.maxY + gap : button.minY - gap - size.height
        )
        origin.x = min(max(origin.x, screen.minX + margin), screen.maxX - margin - size.width)
        origin.y = min(max(origin.y, screen.minY + margin), screen.maxY - margin - size.height)

        layout.setMaxContentHeight(size.height < natural - 0.5 ? size.height : nil)
        let shadowInset = glassContainer?.currentShadowInset ?? 0
        let panelFrame = NSRect(origin: origin, size: size).insetBy(dx: -shadowInset, dy: -shadowInset)
        let usesNativeShadow = glassContainer?.usesNativeWindowShadow ?? true
        if panel.hasShadow != usesNativeShadow {
            panel.hasShadow = usesNativeShadow
        }
        panel.setFrame(panelFrame, display: true)
        if usesNativeShadow {
            panel.invalidateShadow()
        }
    }
}

/// Tracks open floating popovers (`code-effort`, `code-context`) and dismisses them on Esc, outside clicks, outside
/// scroll, or window/app resignation.
@MainActor
final class MorphDropdownStack {
    static let shared = MorphDropdownStack()

    private var levels: [MorphDropdownController] = []
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    var isOpen: Bool { !levels.isEmpty }

    private enum Key {
        static let escape: UInt16 = 53
    }

    func push(_ controller: MorphDropdownController, over window: NSWindow) {
        if let parent = levels.firstIndex(where: { $0.panel === window }) {
            for level in levels[(parent + 1)...].reversed() {
                level.close(notify: true)
            }
        } else {
            closeAll()
        }
        levels.append(controller)
        if monitors.isEmpty {
            install(watching: window)
        }
    }

    func remove(_ controller: MorphDropdownController) {
        guard let index = levels.firstIndex(where: { $0 === controller }) else { return }
        let deeper = Array(levels[(index + 1)...])
        levels.removeSubrange(index...)
        for level in deeper.reversed() {
            level.close(notify: true)
        }
        if levels.isEmpty {
            uninstall()
        }
    }

    func closeAll() {
        for level in levels.reversed() {
            level.close(notify: true)
        }
    }

    func cardScreenFrame(for window: NSWindow) -> NSRect? {
        levels.first(where: { $0.panel === window })?.cardScreenFrame
    }

    private func isInsidePopoverCard(_ event: NSEvent) -> Bool {
        guard let window = event.window,
              let controller = levels.first(where: { $0.panel === window }) else {
            return false
        }
        return controller.containsWindowPoint(event.locationInWindow)
    }

    private func install(watching window: NSWindow) {
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] event in
            guard let self else { return event }
            return self.handleMouseDown(event)
        }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel], handler: { [weak self] event in
            guard let self else { return event }
            if !self.isInsidePopoverCard(event) {
                self.closeAll()
            }
            return event
        }) {
            monitors.append(monitor)
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeAll()
            }
        }) {
            monitors.append(monitor)
        }
        let center = NotificationCenter.default
        let closeAll: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closeAll()
            }
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: closeAll))
        for name in [NSWindow.didResignKeyNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main, using: closeAll))
        }
    }

    private func uninstall() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        if isInsidePopoverCard(event) {
            return event
        }
        closeAll()
        return nil
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let top = levels.last else { return event }
        if event.keyCode == Key.escape {
            top.close(notify: true)
            return nil
        }
        closeAll()
        return event
    }
}
#endif
