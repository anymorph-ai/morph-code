import Foundation

/// Action macOS performs when the user double-clicks a window's title bar,
/// matching System Settings > Desktop & Dock > "Double-click a window's title bar to".
public enum WindowTitlebarDoubleClickAction: String, Equatable, Sendable {
    case zoom
    case minimize
    case none

    public static let actionDefaultsKey = "AppleActionOnDoubleClick"
    public static let legacyMiniaturizeDefaultsKey = "AppleMiniaturizeOnDoubleClick"

    /// Resolves the current macOS system preference from `UserDefaults`.
    public static func current(defaults: UserDefaults = .standard) -> Self {
        let actionValue = defaults.string(forKey: actionDefaultsKey)
        let legacyMiniaturize = defaults.object(forKey: legacyMiniaturizeDefaultsKey) as? Bool
        return resolve(actionValue: actionValue, miniaturizeOnDoubleClick: legacyMiniaturize)
    }

    /// Pure preference resolution:
    /// - `"Minimize"` -> `.minimize`
    /// - `"None"` -> `.none`
    /// - `"Maximize"`, `"Fill"`, `"Zoom"` -> `.zoom`
    /// - Unset/empty falls back to legacy `AppleMiniaturizeOnDoubleClick`, then `.zoom`.
    public static func resolve(actionValue: String?, miniaturizeOnDoubleClick: Bool?) -> Self {
        if let raw = actionValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            switch raw.lowercased() {
            case "minimize":
                return .minimize
            case "none":
                return .none
            case "maximize", "fill", "zoom":
                return .zoom
            default:
                return .zoom
            }
        }
        if miniaturizeOnDoubleClick == true {
            return .minimize
        }
        return .zoom
    }
}
