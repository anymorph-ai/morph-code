import Foundation

/// How a regular-width window places Morph's columns beside the main area: the sidebar on the leading edge and the
/// details pane on the trailing edge. The window's width decides, never the device, so iPad, an unfolded iPhone Duo
/// and a resized window follow the same rules. A column that fits sits beside the main area; a column that does not
/// slides in over it when asked for.
public struct MorphColumnLayout: Equatable, Sendable {
    public enum Placement: Equatable, Sendable {
        case hidden
        case inline
        case overlay
    }

    public static let sidebarWidth: Double = 272
    public static let chatListWidth: Double = 296
    public static let mainMinWidth: Double = 420
    public static let paneWidth: Double = 340

    public let sidebar: Placement
    public let pane: Placement
    /// Whether the sidebar has room beside the main area, next to the pane when the pane sits inline too.
    public let sidebarFits: Bool
    /// Whether the details pane has room beside the main area.
    public let paneFits: Bool
    private let paneLimit: Double

    /// Placement is independent of drag progress so resizing never moves the live tab
    /// between the inline and overlay hosts. Keep a tappable scrim for overlay dismissal.
    public func resizedPaneWidth(_ preferred: Double) -> Double {
        min(paneLimit, max(300, preferred))
    }

    /// - Parameters:
    ///   - width: The window's width in points.
    ///   - isSidebarPinned: The member keeps the sidebar open wherever it fits.
    ///   - isSidebarCalledUp: The member asked for the sidebar where it did not fit.
    ///   - isPaneOpen: The details pane is open.
    ///   - extraColumnWidth: Additional column width hosted inside the main area (e.g., Morph Chat's room list).
    public init(
        width: Double,
        isSidebarPinned: Bool,
        isSidebarCalledUp: Bool,
        isPaneOpen: Bool,
        extraColumnWidth: Double = 0
    ) {
        let effectiveMainMinWidth = Self.mainMinWidth + max(0, extraColumnWidth)
        paneFits = width >= effectiveMainMinWidth + Self.paneWidth
        if isPaneOpen {
            pane = paneFits ? .inline : .overlay
        } else {
            pane = .hidden
        }
        let inlinePaneWidth = pane == .inline ? Self.paneWidth : 0
        sidebarFits = width >= Self.sidebarWidth + effectiveMainMinWidth + inlinePaneWidth
        if sidebarFits {
            sidebar = isSidebarPinned || isSidebarCalledUp ? .inline : .hidden
        } else {
            sidebar = isSidebarCalledUp ? .overlay : .hidden
        }
        let inlineSidebarWidth = sidebar == .inline ? Self.sidebarWidth : 0
        paneLimit = max(0, paneFits ? width - effectiveMainMinWidth - inlineSidebarWidth : width - 44)
    }
}

/// How a column that slides in over the main area follows a finger: pulled in from the window's edge, or pushed back
/// toward it. Distances and speeds count toward the main area, the way the column opens, so the sidebar and the
/// details pane share the rules.
public enum MorphColumnDrag {
    /// The strip along the window's edge where a drag pulls a column in.
    public static let edgeBand: Double = 24
    /// How far a finger moves before the drag picks its direction.
    public static let directionTravel: Double = 10
    /// A release faster than this, in points per second, goes where the flick points, however far the column got.
    public static let flickSpeed: Double = 300

    /// Whether a finger that came down `edgeDistance` points inside the edge can pull a column in.
    public static func startsPull(edgeDistance: Double) -> Bool {
        edgeDistance >= 0 && edgeDistance <= edgeBand
    }

    /// Whether a finger that has moved `toward` the main area and `across` it pulls the column in. A scroll that
    /// starts at the edge moves across and stays a scroll.
    public static func pullsColumnIn(toward: Double, across: Double) -> Bool {
        toward > 0 && toward > abs(across)
    }

    /// The share of the column in sight, from 0 to 1, once the finger has moved `travel` points.
    public static func reveal(startsOpen: Bool, travel: Double, columnWidth: Double) -> Double {
        let start: Double = startsOpen ? 1 : 0
        return min(1, max(0, start + travel / columnWidth))
    }

    /// Whether the column stays open once the finger lifts.
    public static func settlesOpen(reveal: Double, speed: Double) -> Bool {
        if abs(speed) >= flickSpeed {
            return speed > 0
        }
        return reveal >= 0.5
    }
}
