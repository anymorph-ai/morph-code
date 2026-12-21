import SwiftUI
import MorphCore

/// Renders a Morph Code project folder's resolved icon (default Lucide folder, team brand mark, or SF Symbol)
/// with its Light/Dark adaptive tint color.
struct CodeProjectIconView: View, Equatable {
    let appearance: CodeProjectAppearance
    var folderState: CodeProjectFolderIconState = .closedWithThreads
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.appearance == rhs.appearance
            && lhs.folderState == rhs.folderState
            && lhs.size == rhs.size
    }

    private var tint: Color {
        if let custom = AnymorphColor.codeProjectColor(appearance.color) {
            return custom
        }
        if appearance.icon == .folder && folderState == .closedEmpty {
            return AnymorphColor.fgQuaternary
        }
        return AnymorphColor.fgSecondary
    }

    var body: some View {
        Group {
            switch appearance.icon {
            case .folder:
                let fillOpacity = MorphChromeStyle.resolved(isDark: colorScheme == .dark).lucideIcon.closedFolderFillOpacity
                switch folderState {
                case .open:
                    MorphLucideIcon(.folderOpen, size: size)
                        .foregroundStyle(tint)
                case .closedWithThreads:
                    MorphLucideIcon(.folder, size: size, fillOpacity: fillOpacity)
                        .foregroundStyle(tint)
                case .closedEmpty:
                    MorphLucideIcon(.folder, size: size)
                        .foregroundStyle(tint)
                }
            case .brand(let brand):
                let markSize = size * CGFloat(brand.opticalScale)
                switch brand {
                case .anymorph:
                    AnymorphLogoMark(width: markSize, color: tint)
                        .frame(width: size, height: size)
                case .morph:
                    MorphAssistantMark(width: markSize, color: tint)
                        .frame(width: size, height: size)
                }
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: max(10, (size * 0.84).rounded()), weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Compact popover for customizing a project folder's icon and tint color, with instant live preview and reset.
struct CodeProjectIconPickerPopover: View {
    @Bindable var state: MorphAppState
    let project: CodeProject
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let iconColumns = Array(repeating: GridItem(.fixed(35), spacing: 7), count: 6)

    private var current: CodeProjectAppearance {
        state.codeProjectAppearance(for: project)
    }

    private var isCustomized: Bool {
        state.isCodeProjectAppearanceCustomized(for: project)
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                CodeProjectIconView(appearance: current, folderState: .open, size: 16)
                    .frame(width: 20, height: 20)
                Text(project.name)
                    .anymorphText(.footnote, weight: .strong, color: AnymorphColor.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if isCustomized {
                    Button {
                        state.resetCodeProjectAppearance(for: project)
                    } label: {
                        Text(L("Reset to Default"))
                            .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                            .fixedSize()
                    }
                    .buttonStyle(.morphPlain)
                }
            }

            AnymorphDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text(L("Color"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                HStack(spacing: 4.5) {
                    ForEach(CodeProjectColor.allCases) { color in
                        ColorSwatchButton(
                            color: color,
                            isSelected: current.color == color
                        ) {
                            state.setCodeProjectAppearance(
                                CodeProjectAppearance(icon: current.icon, color: color),
                                for: project
                            )
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L("Icon"))
                    .anymorphText(.caption, weight: .emphasis, color: AnymorphColor.fgTertiary)
                LazyVGrid(columns: Self.iconColumns, spacing: 5) {
                    ForEach(CodeProjectIcon.pickerChoices) { choice in
                        IconChoiceButton(
                            appearance: CodeProjectAppearance(icon: choice, color: current.color),
                            label: choice.accessibilityName,
                            isSelected: current.icon == choice
                        ) {
                            state.setCodeProjectAppearance(
                                CodeProjectAppearance(icon: choice, color: current.color),
                                for: project
                            )
                        }
                    }
                }
            }
        }
        .padding(14)
        #if os(macOS)
        .frame(width: 274)
        #else
        .frame(minWidth: 274)
        #endif

        #if compiler(>=6.2)
        if #available(macOS 26.0, iOS 26.0, *), !reduceTransparency {
            content
                .presentationCompactAdaptation(.popover)
        } else {
            content
                .background(AnymorphColor.menuSurface)
                .presentationCompactAdaptation(.popover)
        }
        #else
        content
            .background(AnymorphColor.menuSurface)
            .presentationCompactAdaptation(.popover)
        #endif
    }

    private struct ColorSwatchButton: View {
        let color: CodeProjectColor
        let isSelected: Bool
        let action: () -> Void
        @State private var hovered = false

        var body: some View {
            Button(action: action) {
                ZStack {
                    if let swatch = AnymorphColor.codeProjectColor(color) {
                        Circle()
                            .fill(swatch)
                            .frame(width: 13, height: 13)
                    } else {
                        Circle()
                            .fill(AnymorphColor.fgSecondary)
                            .frame(width: 13, height: 13)
                    }
                    if isSelected {
                        Circle()
                            .strokeBorder(AnymorphColor.fgPrimary, lineWidth: 1.5)
                            .frame(width: 18, height: 18)
                    } else if hovered {
                        Circle()
                            .strokeBorder(AnymorphColor.strokeStrong, lineWidth: 1)
                            .frame(width: 18, height: 18)
                    }
                }
                .frame(width: 18, height: 18)
                .contentShape(Circle())
            }
            .buttonStyle(.morphPlain)
            .onHover { hovered = $0 }
            .help(color.displayName)
            .accessibilityLabel(color.displayName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private struct IconChoiceButton: View {
        let appearance: CodeProjectAppearance
        let label: String
        let isSelected: Bool
        let action: () -> Void
        @State private var hovered = false

        var body: some View {
            Button(action: action) {
                CodeProjectIconView(
                    appearance: appearance,
                    folderState: .closedWithThreads,
                    size: 16
                )
                .frame(width: 35, height: 35)
                .background(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .fill(isSelected ? AnymorphColor.sidebarSelected : (hovered ? AnymorphColor.sidebarHover : Color.clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous)
                        .strokeBorder(isSelected ? AnymorphColor.strokeStrong : Color.clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: AnymorphRadius.md, style: .continuous))
            }
            .buttonStyle(.morphPlain)
            .onHover { hovered = $0 }
            .help(label)
            .accessibilityLabel(label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }
}
