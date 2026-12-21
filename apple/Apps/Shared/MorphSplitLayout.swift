import SwiftUI
import MorphCore

/// Where a sidebar list is shown: as the column beside the main area (the Mac, iPad and an unfolded iPhone Duo) or
/// as the phone's full-screen home list. A column sits on the sidebar gray and marks what is open in the main area;
/// the home list is a plain screen on the base canvas.
enum MorphSidebarPlacement {
    case column
    case home

    /// The Mac always shows a column; iOS starts from the phone's home list until a wide layout asks for a column.
    static var platformDefault: MorphSidebarPlacement {
        #if os(macOS)
        return .column
        #else
        return .home
        #endif
    }

    var background: Color {
        #if os(macOS)
        return .clear
        #else
        return self == .column ? AnymorphColor.bgSidebar : AnymorphColor.bgBase
        #endif
    }
}

extension EnvironmentValues {
    @Entry var morphSidebarPlacement: MorphSidebarPlacement = .platformDefault
}

/// Compact subtitle under a Code thread title: places the small local/cloud icon inline after the project name and
/// directly before `Local Mac` / `Cloud` instead of beside the title.
struct MorphCodeHeaderSubtitle: View {
    let header: MorphAppState.CodeHeaderInfo

    var body: some View {
        HStack(spacing: 4) {
            if !header.contextPrefix.isEmpty {
                Text(header.contextPrefix)
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !header.contextPrefix.isEmpty && !header.targetLabel.isEmpty {
                Text("·")
                    .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
            }
            if !header.targetLabel.isEmpty {
                HStack(spacing: 3) {
                    if header.isTargetIcon {
                        Image(systemName: header.systemImage)
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AnymorphColor.fgTertiary)
                    }
                    Text(header.targetLabel)
                        .anymorphText(.caption, weight: .base, color: AnymorphColor.fgTertiary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
            }
        }
        .lineLimit(1)
    }
}

