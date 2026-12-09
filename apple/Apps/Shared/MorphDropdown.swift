import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#endif

// MARK: - Dropdown menus
//
// Morph's click menus, drawn the way Claude's model menu is instead of as the system's plain list: a card over or
// under its button whose rows carry an icon or logo, a title, an optional quieter second line and a check on the
// current choice. A row can open a submenu beside it, as Effort does in the composer.
//
// On a Mac the card floats in a borderless panel above the window, so it can reach past the window's edge like a
// menu. ↑ and ↓ move between rows, Return picks, → opens a submenu and ← closes it, Esc or a click outside closes
// the menu, and typing closes it and lets the keys go on to the composer. iPhone and iPad show the same rows in a
// popover, where a submenu opens in place with a back row.

/// Where a dropdown opens from its button.
public struct MorphDropdownPlacement: Equatable, Sendable {
    enum Edge: Equatable, Sendable {
        case above, below, beside
    }

    enum Side: Equatable, Sendable {
        case leading, trailing
    }

    let edge: Edge
    let side: Side

    /// Over the button, lined up with its leading edge: the composer's controls at the foot of the window.
    public static let aboveLeading = MorphDropdownPlacement(edge: .above, side: .leading)
    /// Over the button, lined up with its trailing edge.
    public static let aboveTrailing = MorphDropdownPlacement(edge: .above, side: .trailing)
    /// Under the button, lined up with its leading edge.
    public static let belowLeading = MorphDropdownPlacement(edge: .below, side: .leading)
    /// Under the button, lined up with its trailing edge: settings rows and card menus.
    public static let belowTrailing = MorphDropdownPlacement(edge: .below, side: .trailing)
    /// Beside a row of an open menu: a submenu.
    static let beside = MorphDropdownPlacement(edge: .beside, side: .trailing)
}

extension EnvironmentValues {
    /// Whether the dropdown this label opens is showing, so the label keeps its hover plate while it is.
    @Entry var morphDropdownIsOpen = false
    /// What a row asks of the menu it sits in.
    @Entry var morphMenuActions = MorphMenuActions()
}

/// What a row asks of the menu it sits in.
struct MorphMenuActions {
    /// Closes the menu and any submenu.
    var dismiss: @MainActor () -> Void = {}
    /// Shows a submenu in place of the rows, on iPhone and iPad. A Mac opens submenus beside their row instead.
    var push: (@MainActor (MorphMenuPage) -> Void)?
}

/// A submenu shown in place of its menu's rows.
struct MorphMenuPage {
    let title: String
    let content: AnyView
}

// MARK: - Dropdown button

/// A button that opens a dropdown card of MorphMenuItem rows.
public struct MorphDropdown<Label: View, Content: View>: View {
    private let placement: MorphDropdownPlacement
    private let width: CGFloat
    private let name: String?
    private let content: () -> Content
    private let label: Label
    @State private var isPresented = false

    /// - Parameter name: The menu's accessibility identifier, which the DEBUG screenshot harness also opens it by.
    public init(
        placement: MorphDropdownPlacement = .belowLeading,
        width: CGFloat = 248,
        name: String? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: () -> Label
    ) {
        self.placement = placement
        self.width = width
        self.name = name
        self.content = content
        self.label = label()
    }

    public var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            label.environment(\.morphDropdownIsOpen, isPresented)
        }
        .buttonStyle(.morphPlain)
        .accessibilityIdentifier(name ?? "")
        .morphDropdown(isPresented: $isPresented, placement: placement, width: width, content: content)
        #if DEBUG
        .onChange(of: MorphDropdownQA.shared.request) { _, request in
            guard let request, let name else { return }
            if request.name == name {
                isPresented = true
            }
        }
        .onChange(of: MorphDropdownQA.shared.closeSerial) { _, _ in
            isPresented = false
        }
        #endif
    }
}

extension View {
    /// Shows a dropdown card from this view while isPresented is true.
    func morphDropdown<Content: View>(
        isPresented: Binding<Bool>,
        placement: MorphDropdownPlacement,
        width: CGFloat,
        highlightsFirstRow: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(macOS)
        background(
            MorphDropdownAnchor(
                isPresented: isPresented,
                placement: placement,
                width: width,
                highlightsFirstRow: highlightsFirstRow,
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

#if DEBUG
/// QA screenshots only: opens the dropdown with a given name.
@MainActor
@Observable
final class MorphDropdownQA {
    struct Request: Equatable {
        let name: String
        let serial: Int
    }

    static let shared = MorphDropdownQA()
    private(set) var request: Request?
    private(set) var submenu: Request?
    private(set) var closeSerial: Int = 0

    func open(_ name: String) {
        request = Request(name: name, serial: (request?.serial ?? 0) + 1)
    }

    /// Opens the submenu row with this id in the open menu, as → does.
    func openSubmenu(_ id: String) {
        submenu = Request(name: id, serial: (submenu?.serial ?? 0) + 1)
    }

    func closeAll() {
        closeSerial += 1
        #if os(macOS)
        MorphDropdownStack.shared.closeAll()
        #endif
    }
}
#endif

// MARK: - Rows

/// The mark in front of a menu row.
public enum MorphMenuIcon {
    case none
    case symbol(String)
    case brand(MorphBrand)
}

/// A small tag after a row's title, such as Medium's 추천.
public struct MorphMenuTag {
    let text: String

    public init(_ text: String) {
        self.text = text
    }
}

/// One choice or action in a dropdown: an icon or logo, a title with an optional tag, an optional second line, and
/// on the trailing edge a value or shortcut and the check of the current choice. Picking it closes the menu.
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

    @Environment(MorphMenuNavigator.self) private var navigator: MorphMenuNavigator?
    @Environment(\.morphMenuActions) private var actions

    /// - Parameters:
    ///   - isMuted: Draws the title quieter while the row can still be picked, as an engine out of quota is.
    ///   - id: Tells rows apart for the arrow keys; the title by default.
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
        Button(action: perform) {
            MorphMenuRowLabel(
                title: title,
                subtitle: subtitle,
                icon: icon,
                tag: tag,
                titleColor: !isEnabled ? AnymorphColor.fgDisabled : (isMuted ? AnymorphColor.fgTertiary : AnymorphColor.fgPrimary)
            ) {
                if let trailing {
                    Text(trailing)
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                        .lineLimit(1)
                }
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AnymorphColor.fgPrimary)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(MorphMenuRowStyle(isHighlighted: isEnabled && navigator?.highlightedID == id))
        .disabled(!isEnabled)
        .morphMenuRow(id: id, isEnabled: isEnabled, navigator: navigator)
        .onChange(of: navigator?.activation) { _, request in
            if request?.id == id {
                perform()
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func perform() {
        actions.dismiss()
        action()
    }
}

/// A row that opens a submenu: beside it on a Mac, when the pointer rests on it or on → and Return; in place on
/// iPhone and iPad. The trailing value says what the submenu has chosen, as Claude's Effort row shows Medium.
public struct MorphMenuSubmenu<Content: View>: View {
    private let id: String
    private let title: String
    private let value: String?
    private let icon: MorphMenuIcon
    private let width: CGFloat
    private let content: () -> Content

    @State private var isOpen = false
    @State private var opensWithHighlight = false
    @State private var hoverOpen: Task<Void, Never>?
    @Environment(MorphMenuNavigator.self) private var navigator: MorphMenuNavigator?
    @Environment(\.morphMenuActions) private var actions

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
        self.width = width
        self.content = content
    }

    public var body: some View {
        Button {
            open(withHighlight: false)
        } label: {
            MorphMenuRowLabel(title: title, subtitle: nil, icon: icon, tag: nil, titleColor: AnymorphColor.fgPrimary) {
                if let value {
                    Text(value)
                        .anymorphText(.callout, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AnymorphColor.fgTertiary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(MorphMenuRowStyle(isHighlighted: isOpen || navigator?.highlightedID == id))
        .morphMenuRow(id: id, isEnabled: true, navigator: navigator)
        .onHover { inside in
            hoverOpen?.cancel()
            guard inside, navigator?.pointerMoved() ?? true else { return }
            #if os(macOS)
            // Opens once the pointer rests, so passing over the row on the way down does not flash the submenu.
            hoverOpen = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled, navigator?.highlightedID == id else { return }
                opensWithHighlight = false
                isOpen = true
            }
            #endif
        }
        .onChange(of: isOpen) { _, open in
            if open {
                navigator?.openSubmenuID = id
            } else if navigator?.openSubmenuID == id {
                navigator?.openSubmenuID = nil
            }
        }
        .onChange(of: navigator?.highlightedID) { _, highlighted in
            // Another row closes the submenu. The pointer leaving for the submenu itself does not.
            if let highlighted, highlighted != id {
                isOpen = false
            }
        }
        .onChange(of: navigator?.submenuRequest) { _, request in
            if request?.id == id {
                open(withHighlight: true)
            }
        }
        .onChange(of: navigator?.activation) { _, request in
            if request?.id == id {
                open(withHighlight: true)
            }
        }
        #if os(macOS)
        .morphDropdown(isPresented: $isOpen, placement: .beside, width: width, highlightsFirstRow: opensWithHighlight, content: content)
        #endif
        #if DEBUG
        .onChange(of: MorphDropdownQA.shared.submenu) { _, request in
            if request?.name == id {
                open(withHighlight: true)
            }
        }
        #endif
        .accessibilityHint(L("Opens submenu"))
    }

    private func open(withHighlight: Bool) {
        #if os(macOS)
        navigator?.highlightedID = id
        opensWithHighlight = withHighlight
        isOpen = withHighlight ? true : !isOpen
        #else
        actions.push?(MorphMenuPage(title: title, content: AnyView(content())))
        #endif
    }
}

/// A thin line between groups of rows.
public struct MorphMenuDivider: View {
    public init() {}

    public var body: some View {
        Rectangle()
            .fill(AnymorphColor.strokeLight)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .accessibilityHidden(true)
    }
}

/// A group's name over its rows, with an optional status on the trailing edge, such as an engine's 주간 한도 소진.
public struct MorphMenuSectionHeader: View {
    private let title: String
    private let status: String?

    public init(_ title: String, status: String? = nil) {
        self.title = title
        self.status = status
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let status, !status.isEmpty {
                Text(status)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary, tabular: true)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 3)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A short explanation at the top of a menu, as Claude's Effort submenu opens with one.
public struct MorphMenuNote: View {
    private let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.top, 7)
            .padding(.bottom, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The row content every menu row shares.
struct MorphMenuRowLabel<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let icon: MorphMenuIcon
    let tag: MorphMenuTag?
    let titleColor: Color
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 9) {
            if hasIcon {
                iconView
                    .frame(width: 16, height: subtitle == nil ? 16 : 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title)
                        .anymorphText(.callout, weight: .base, color: titleColor)
                        .lineLimit(1)
                    if let tag {
                        MorphMenuTagView(tag: tag)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .anymorphText(.footnote, weight: .base, color: isQuiet ? AnymorphColor.fgQuaternary : AnymorphColor.fgTertiary, tabular: true)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                trailing
            }
            .frame(minHeight: subtitle == nil ? 16 : 18)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, subtitle == nil ? 6 : 5)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
    }

    /// A row without an icon starts its title at the menu's edge, as Claude's model rows do.
    private var hasIcon: Bool {
        if case .none = icon {
            return false
        }
        return true
    }

    /// A muted or disabled row: its second line and logo step back with its title.
    private var isQuiet: Bool {
        titleColor != AnymorphColor.fgPrimary
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .none:
            EmptyView()
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(AnymorphColor.fgSecondary)
                .symbolRenderingMode(.monochrome)
        case .brand(let brand):
            MorphBrandMark(brand, size: 13, color: isQuiet ? AnymorphColor.fgTertiary : AnymorphColor.fgPrimary)
        }
    }
}

private struct MorphMenuTagView: View {
    let tag: MorphMenuTag

    var body: some View {
        Text(tag.text)
            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgSecondary)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(height: 17)
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.xs, style: .continuous)
                    .fill(AnymorphColor.bgSurface)
            )
    }
}

/// A row's plate: the highlight under the pointer or the arrow keys, and while pressed.
private struct MorphMenuRowStyle: ButtonStyle {
    let isHighlighted: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                    .fill(isHighlighted || configuration.isPressed ? AnymorphColor.menuHighlight : Color.clear)
            )
            .morphPointerCursor()
    }
}

extension View {
    /// Puts a row in its menu's arrow-key order, by where it sits, and moves the highlight with the pointer.
    fileprivate func morphMenuRow(id: String, isEnabled: Bool, navigator: MorphMenuNavigator?) -> some View {
        self
            .id(id)
            .onHover { inside in
                guard isEnabled else { return }
                navigator?.hover(id, inside: inside)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(MorphMenuNavigator.space)).minY
            } action: { minY in
                if isEnabled {
                    navigator?.place(id, at: minY)
                } else {
                    navigator?.remove(id)
                }
            }
            .onDisappear {
                navigator?.remove(id)
            }
    }
}

// MARK: - Keyboard and pointer state

/// The highlighted row of one open menu, and the requests the arrow keys and Return make of its rows.
@MainActor
@Observable
final class MorphMenuNavigator {
    nonisolated static let space = "morph-menu"

    struct Request: Equatable {
        let id: String
        let serial: Int
    }

    var highlightedID: String?
    /// The submenu row whose submenu is open. Its highlight stays while the pointer crosses into the submenu.
    var openSubmenuID: String?
    /// Return on the highlighted row: the row acts, or opens its submenu.
    private(set) var activation: Request?
    /// → on the highlighted row: a submenu row opens.
    private(set) var submenuRequest: Request?
    /// The row the arrow keys moved to, which a scrolling menu brings into view.
    private(set) var keyboardTarget: Request?

    @ObservationIgnored private var rowTops: [String: CGFloat] = [:]
    @ObservationIgnored private var serial = 0
    /// Set when the menu opened from the keyboard: the top row takes the highlight as rows report in.
    @ObservationIgnored var highlightsTopRow = false
    #if os(macOS)
    /// Where the pointer rested when the menu opened or a key was last pressed. The pointer moves the highlight only
    /// once it leaves that spot, as in a system menu, so a menu opening or closing under a resting pointer neither
    /// takes the highlight from the keys nor opens a submenu.
    @ObservationIgnored private var restingPointer: NSPoint?
    #endif

    private var orderedIDs: [String] {
        rowTops.sorted { $0.value < $1.value }.map(\.key)
    }

    func place(_ id: String, at top: CGFloat) {
        rowTops[id] = top
        if highlightsTopRow {
            highlightedID = orderedIDs.first
        }
    }

    func remove(_ id: String) {
        rowTops[id] = nil
        if highlightedID == id {
            highlightedID = nil
        }
    }

    /// Keeps the pointer from moving the highlight until it moves: the menu opened or a key was pressed.
    func pointerRests() {
        #if os(macOS)
        restingPointer = NSEvent.mouseLocation
        #endif
    }

    /// Whether the pointer has left the spot where it last rested.
    func pointerMoved() -> Bool {
        #if os(macOS)
        if let restingPointer {
            guard NSEvent.mouseLocation != restingPointer else { return false }
            self.restingPointer = nil
        }
        #endif
        return true
    }

    func hover(_ id: String, inside: Bool) {
        guard pointerMoved() else { return }
        highlightsTopRow = false
        if inside {
            highlightedID = id
        } else if highlightedID == id, openSubmenuID != id {
            highlightedID = nil
        }
    }

    func move(_ step: Int) {
        highlightsTopRow = false
        let ids = orderedIDs
        guard !ids.isEmpty else { return }
        if let current = highlightedID, let index = ids.firstIndex(of: current) {
            highlightedID = ids[(index + step + ids.count) % ids.count]
        } else {
            highlightedID = step > 0 ? ids.first : ids.last
        }
        if let highlightedID {
            serial += 1
            keyboardTarget = Request(id: highlightedID, serial: serial)
        }
    }

    /// Asks the highlighted row to act. False when no row is highlighted.
    func activateHighlighted() -> Bool {
        guard let id = highlightedID else { return false }
        serial += 1
        activation = Request(id: id, serial: serial)
        return true
    }

    func openSubmenu(_ id: String) {
        highlightedID = id
        serial += 1
        submenuRequest = Request(id: id, serial: serial)
    }

    func openHighlightedSubmenu() {
        guard let id = highlightedID else { return }
        openSubmenu(id)
    }

    func reset() {
        highlightedID = nil
        openSubmenuID = nil
        activation = nil
        submenuRequest = nil
        keyboardTarget = nil
        highlightsTopRow = false
        rowTops = [:]
        pointerRests()
    }
}

// MARK: - Card

/// The card a dropdown's rows sit on. A Mac sizes its panel from the rows' height and scrolls them when the screen
/// is shorter than the menu.
struct MorphDropdownCard<Content: View>: View {
    let width: CGFloat
    let layout: MorphDropdownLayout?
    @ViewBuilder let content: Content
    @Environment(MorphMenuNavigator.self) private var navigator: MorphMenuNavigator?

    static var radius: CGFloat { 12 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        rows
            .frame(width: width)
            .background(shape.fill(AnymorphColor.menuSurface))
            .clipShape(shape)
            .overlay(shape.strokeBorder(AnymorphColor.menuStroke, lineWidth: 1))
            .coordinateSpace(.named(MorphMenuNavigator.space))
    }

    @ViewBuilder
    private var rows: some View {
        let stack = VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(5)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            layout?.contentHeightChanged(height)
        }
        if let maxHeight = layout?.maxContentHeight {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    stack
                }
                .frame(height: maxHeight)
                .onChange(of: navigator?.keyboardTarget) { _, target in
                    if let target {
                        proxy.scrollTo(target.id)
                    }
                }
            }
        } else {
            stack
        }
    }
}

/// The height a Mac dropdown's rows want, and the height it scrolls them in when the screen has less room.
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

// MARK: - iPhone and iPad

#if os(iOS)
/// The dropdown in a popover. A submenu replaces the rows, under a back row with its name.
private struct MorphDropdownPopover<Content: View>: View {
    @Binding var isPresented: Bool
    let width: CGFloat
    let content: () -> Content
    @State private var page: MorphMenuPage?
    @State private var navigator = MorphMenuNavigator()

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView(.vertical) {
                rows
            }
        }
        .frame(width: width)
        .environment(navigator)
        .environment(\.morphMenuActions, MorphMenuActions(dismiss: { isPresented = false }, push: { page = $0 }))
        .presentationCompactAdaptation(.popover)
        .presentationBackground(AnymorphColor.menuSurface)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let page {
                Button {
                    withAnimation(AnymorphMotion.fast) { self.page = nil }
                } label: {
                    MorphMenuRowLabel(title: page.title, subtitle: nil, icon: .symbol("chevron.left"), tag: nil, titleColor: AnymorphColor.fgPrimary) {
                        EmptyView()
                    }
                }
                .buttonStyle(MorphMenuRowStyle(isHighlighted: false))
                .accessibilityLabel(L("Back"))
                MorphMenuDivider()
                page.content
            } else {
                content()
            }
        }
        .padding(6)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif

// MARK: - Mac panel

#if os(macOS)
/// Sits behind the button and shows the card in a panel while the binding is true.
private struct MorphDropdownAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let placement: MorphDropdownPlacement
    let width: CGFloat
    let highlightsFirstRow: Bool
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
            highlightsFirstRow: highlightsFirstRow,
            content: isPresented ? AnyView(content()) : nil
        )
    }

    static func dismantleNSView(_ view: NSView, coordinator: MorphDropdownController) {
        coordinator.close(notify: false)
    }
}

/// A borderless panel that never takes the keyboard from the window, so the composer keeps its text and focus while
/// a menu is open.
private final class MorphDropdownPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on a row act, as a menu's does, though the panel is not the key window.
private final class MorphDropdownHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Opens, sizes, places and closes one dropdown's panel.
@MainActor
final class MorphDropdownController {
    var onClose: (() -> Void)?
    let navigator = MorphMenuNavigator()
    let layout = MorphDropdownLayout()
    fileprivate private(set) var panel: NSPanel?
    private var hosting: MorphDropdownHostingView?
    private weak var anchor: NSView?
    private var placement = MorphDropdownPlacement.belowLeading
    private var width: CGFloat = 248
    private var wantsOpen = false
    private var highlightsFirstRow = false
    private var pendingContent: AnyView?
    private var isApplyScheduled = false
    private var isLayoutScheduled = false

    var isActive: Bool {
        wantsOpen || panel != nil || isApplyScheduled
    }

    init() {
        layout.onContentHeightChange = { [weak self] in
            self?.scheduleLayout()
        }
    }

    /// Called from SwiftUI's update. The panel changes after the update, since moving windows during one can
    /// update SwiftUI again.
    func request(
        isPresented: Bool,
        anchor: NSView,
        placement: MorphDropdownPlacement,
        width: CGFloat,
        highlightsFirstRow: Bool,
        content: AnyView?
    ) {
        if !isPresented && !wantsOpen && panel == nil && !isApplyScheduled {
            return
        }
        self.anchor = anchor
        self.placement = placement
        self.width = width
        self.highlightsFirstRow = highlightsFirstRow
        wantsOpen = isPresented
        pendingContent = content
        guard !isApplyScheduled else { return }
        isApplyScheduled = true
        Task { @MainActor [weak self] in
            self?.apply()
        }
    }

    private func apply() {
        isApplyScheduled = false
        guard wantsOpen, let content = pendingContent, let anchor, let window = anchor.window, window.isVisible else {
            close(notify: wantsOpen)
            return
        }
        let root = AnyView(
            MorphDropdownCard(width: width, layout: layout) {
                content
            }
            .environment(navigator)
            .environment(\.morphMenuActions, MorphMenuActions(dismiss: { MorphDropdownStack.shared.closeAll() }))
        )
        if let hosting {
            hosting.rootView = root
            return
        }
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
        panel.hasShadow = true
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
        panel.contentView = hosting
        self.hosting = hosting
        self.panel = panel

        navigator.reset()
        navigator.highlightsTopRow = highlightsFirstRow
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
        // The shadow follows the card's rounded shape once it has drawn.
        Task { @MainActor [weak panel] in
            try? await Task.sleep(for: .milliseconds(60))
            panel?.invalidateShadow()
        }
    }

    func close(notify: Bool) {
        guard let panel else { return }
        self.panel = nil
        hosting = nil
        MorphDropdownStack.shared.remove(self)
        panel.orderOut(nil)
        panel.contentView = nil
        navigator.reset()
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

    /// Places the panel over or under its button, or beside its row for a submenu, keeping it on screen and
    /// letting the rows scroll when the screen is shorter than the menu.
    private func layoutPanel() {
        guard let panel, let anchor, let window = anchor.window else { return }
        let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        let natural = max(layout.contentHeight, 1)
        var size = CGSize(width: width, height: natural)
        var origin = CGPoint.zero

        switch placement.edge {
        case .above, .below:
            let roomAbove = screen.maxY - button.maxY - gap - margin
            let roomBelow = button.minY - screen.minY - gap - margin
            let goesAbove = placement.edge == .above
                ? natural <= roomAbove || roomAbove >= roomBelow
                : natural > roomBelow && roomAbove > roomBelow
            size.height = min(natural, goesAbove ? roomAbove : roomBelow)
            origin.y = goesAbove ? button.maxY + gap : button.minY - gap - size.height
            origin.x = placement.side == .leading ? button.minX : button.maxX - size.width
        case .beside:
            // The submenu's first row lines up with the row that opened it, just past the menu's edge. A row that
            // has scrolled part way out of its menu counts from the menu's edge.
            let menu = window.frame
            let rowTop = min(max(button.maxY, menu.minY + 30), menu.maxY - 5)
            let fitsRight = menu.maxX - 4 + size.width <= screen.maxX - margin
            origin.x = fitsRight ? menu.maxX - 4 : menu.minX + 4 - size.width
            size.height = min(natural, screen.height - margin * 2)
            origin.y = rowTop + 5 - size.height
        }
        origin.x = min(max(origin.x, screen.minX + margin), screen.maxX - margin - size.width)
        origin.y = min(max(origin.y, screen.minY + margin), screen.maxY - margin - size.height)

        layout.setMaxContentHeight(size.height < natural - 0.5 ? size.height : nil)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()
    }
}

/// The open dropdowns, a menu and its submenus, and the event handling they share: the arrow keys, Return, Esc,
/// a click outside, and leaving the app or the window.
@MainActor
final class MorphDropdownStack {
    static let shared = MorphDropdownStack()

    private var levels: [MorphDropdownController] = []
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    private enum Key {
        static let returnKey: UInt16 = 36
        static let tab: UInt16 = 48
        static let escape: UInt16 = 53
        static let enter: UInt16 = 76
        static let left: UInt16 = 123
        static let right: UInt16 = 124
        static let down: UInt16 = 125
        static let up: UInt16 = 126
    }

    /// Adds a menu on top. A submenu replaces any other submenu open from the same menu, and a menu opened from
    /// outside the open ones replaces them all.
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

    /// Takes a menu off, with any submenu it opened.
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

    private func isMenuWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return levels.contains { $0.panel === window }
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
            if !self.isMenuWindow(event.window) {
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

    /// A click in a menu goes to its row. A click anywhere else only closes the menus, as it does for a menu.
    private func handleMouseDown(_ event: NSEvent) -> NSEvent? {
        if isMenuWindow(event.window) {
            return event
        }
        closeAll()
        return nil
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let top = levels.last else { return event }
        // The keys take over from the pointer until it moves again.
        for level in levels {
            level.navigator.pointerRests()
        }
        let navigator = top.navigator
        switch event.keyCode {
        case Key.escape:
            top.close(notify: true)
        case Key.down:
            navigator.move(1)
        case Key.up:
            navigator.move(-1)
        case Key.tab:
            navigator.move(event.modifierFlags.contains(.shift) ? -1 : 1)
        case Key.returnKey, Key.enter:
            if !navigator.activateHighlighted() {
                closeAll()
            }
        case Key.right:
            navigator.openHighlightedSubmenu()
        case Key.left:
            if levels.count > 1 {
                top.close(notify: true)
            }
        default:
            // Typing or a shortcut closes the menus and goes on, so the composer gets the keys.
            closeAll()
            return event
        }
        return nil
    }
}
#endif
