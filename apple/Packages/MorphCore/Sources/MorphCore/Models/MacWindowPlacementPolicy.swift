import Foundation

/// Pure coordinate rectangle used for macOS window/screen placement policies without depending on AppKit.
public struct MacWindowRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }

    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }

    public func intersection(with other: MacWindowRect) -> MacWindowRect? {
        let left = max(minX, other.minX)
        let right = min(maxX, other.maxX)
        let bottom = max(minY, other.minY)
        let top = min(maxY, other.maxY)
        let w = right - left
        let h = top - bottom
        guard w > 0, h > 0 else { return nil }
        return MacWindowRect(x: left, y: bottom, width: w, height: h)
    }

    public func approximatelyEquals(_ other: MacWindowRect, tolerance: Double = 2.0) -> Bool {
        abs(x - other.x) <= tolerance
            && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }
}

/// Snapshot of a connected macOS display's identity and bounds.
public struct MacDisplayDescriptor: Codable, Equatable, Sendable {
    public var uuid: String?
    public var displayID: UInt32?
    public var frame: MacWindowRect
    public var visibleFrame: MacWindowRect

    public init(
        uuid: String?,
        displayID: UInt32?,
        frame: MacWindowRect,
        visibleFrame: MacWindowRect
    ) {
        self.uuid = uuid
        self.displayID = displayID
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Persisted main window frame and display identity so update restarts and relaunches return to the
/// original monitor instead of being re-projected onto whichever screen is `NSScreen.main`.
public struct MacWindowPlacementSnapshot: Codable, Equatable, Sendable {
    public var frame: MacWindowRect
    public var screenUUID: String?
    public var screenDisplayID: UInt32?
    public var screenFrame: MacWindowRect
    public var screenVisibleFrame: MacWindowRect
    public var isFullScreen: Bool
    public var savedAt: Date

    public init(
        frame: MacWindowRect,
        screenUUID: String?,
        screenDisplayID: UInt32?,
        screenFrame: MacWindowRect,
        screenVisibleFrame: MacWindowRect,
        isFullScreen: Bool,
        savedAt: Date
    ) {
        self.frame = frame
        self.screenUUID = screenUUID
        self.screenDisplayID = screenDisplayID
        self.screenFrame = screenFrame
        self.screenVisibleFrame = screenVisibleFrame
        self.isFullScreen = isFullScreen
        self.savedAt = savedAt
    }
}

/// Pure multi-display placement, restoration, and screen-clamping rules for MorphMac's main window.
///
/// AppKit's `NSWindow.setFrameUsingName` / `NSWindow Frame <name>` restores a saved window relative to
/// `NSScreen.main` rather than pinning it back to the saved display. Under "Displays have separate Spaces",
/// switching focus to another display during an update restart (or macOS activating a prior app on Display 2
/// when Morph quits) causes AppKit to re-project Display 1's coordinates onto Display 2.
public enum MacWindowPlacementPolicy: Sendable {
    public static let defaultsKey = "ai.anymorph.morph.mac.mainWindowPlacement"
    public static let minimumCapturableDimension: Double = 200

    private static func normalizedUUID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns the display whose bounds overlap `frame` by the largest area.
    public static func bestScreen(
        for frame: MacWindowRect,
        in screens: [MacDisplayDescriptor]
    ) -> MacDisplayDescriptor? {
        guard frame.isValid else { return nil }
        var winner: MacDisplayDescriptor?
        var bestArea: Double = 0
        for screen in screens {
            guard let overlap = frame.intersection(with: screen.frame) else { continue }
            if overlap.area > bestArea {
                bestArea = overlap.area
                winner = screen
            }
        }
        return winner
    }

    /// Captures a persistable window placement snapshot, ignoring miniaturized/tiny transient frames
    /// and preserving the last non-fullscreen size when updating from native full-screen mode.
    public static func captureSnapshot(
        frame: MacWindowRect,
        screen: MacDisplayDescriptor?,
        screens: [MacDisplayDescriptor],
        isFullScreen: Bool,
        isMiniaturized: Bool,
        previousSnapshot: MacWindowPlacementSnapshot?,
        now: Date = Date()
    ) -> MacWindowPlacementSnapshot? {
        if isMiniaturized {
            return previousSnapshot
        }
        guard frame.isValid,
              frame.width >= minimumCapturableDimension,
              frame.height >= minimumCapturableDimension else {
            return previousSnapshot
        }
        guard let resolvedScreen = screen ?? bestScreen(for: frame, in: screens),
              resolvedScreen.frame.isValid,
              resolvedScreen.visibleFrame.isValid else {
            return previousSnapshot
        }

        let capturedFrame: MacWindowRect
        if isFullScreen {
            capturedFrame = fullScreenFallbackFrame(
                on: resolvedScreen,
                previousSnapshot: previousSnapshot
            )
        } else {
            capturedFrame = frame
        }

        return MacWindowPlacementSnapshot(
            frame: capturedFrame,
            screenUUID: normalizedUUID(resolvedScreen.uuid),
            screenDisplayID: resolvedScreen.displayID,
            screenFrame: resolvedScreen.frame,
            screenVisibleFrame: resolvedScreen.visibleFrame,
            isFullScreen: isFullScreen,
            savedAt: now
        )
    }

    /// Resolves the target frame on the matching connected display, or `nil` when that display is disconnected.
    public static func resolveRestoredFrame(
        from snapshot: MacWindowPlacementSnapshot,
        screens: [MacDisplayDescriptor],
        minWidth: Double = 300,
        minHeight: Double = 300
    ) -> MacWindowRect? {
        guard snapshot.frame.isValid, !screens.isEmpty else { return nil }
        guard let targetScreen = matchTargetScreen(for: snapshot, in: screens),
              targetScreen.visibleFrame.isValid else {
            return nil
        }

        let visible = targetScreen.visibleFrame
        let rawOriginX: Double
        let rawOriginY: Double
        if snapshot.screenVisibleFrame.isValid {
            rawOriginX = visible.x + (snapshot.frame.x - snapshot.screenVisibleFrame.x)
            rawOriginY = visible.y + (snapshot.frame.y - snapshot.screenVisibleFrame.y)
        } else {
            rawOriginX = snapshot.frame.x
            rawOriginY = snapshot.frame.y
        }

        let effectiveMinWidth = min(minWidth, visible.width)
        let effectiveMinHeight = min(minHeight, visible.height)
        let width = min(visible.width, max(effectiveMinWidth, snapshot.frame.width))
        let height = min(visible.height, max(effectiveMinHeight, snapshot.frame.height))

        let clampedX = min(max(rawOriginX, visible.minX), max(visible.minX, visible.maxX - width))
        let clampedY = min(max(rawOriginY, visible.minY), max(visible.minY, visible.maxY - height))

        return MacWindowRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    /// Returns `true` when the window's current frame differs meaningfully from the restored target frame.
    public static func needsFrameAdjustment(
        current: MacWindowRect,
        target: MacWindowRect,
        tolerance: Double = 2.0
    ) -> Bool {
        !current.approximatelyEquals(target, tolerance: tolerance)
    }

    /// Clamps an oversized initial window frame to its target screen's visible bounds without moving it
    /// to another display. Returns `nil` when the frame already fits.
    public static func clampedFrameIfNeeded(
        frame: MacWindowRect,
        minWidth: Double,
        minHeight: Double,
        visibleFrame: MacWindowRect
    ) -> MacWindowRect? {
        guard frame.isValid, visibleFrame.isValid else { return nil }
        let needsWidthClamp = frame.width > visibleFrame.width
        let needsHeightClamp = frame.height > visibleFrame.height
        let needsRightClamp = frame.maxX > visibleFrame.maxX
        guard needsWidthClamp || needsHeightClamp || needsRightClamp else { return nil }

        var next = frame
        if needsWidthClamp {
            next.width = max(minWidth, visibleFrame.width)
        }
        if needsHeightClamp {
            next.height = max(minHeight, visibleFrame.height)
        }
        if next.maxX > visibleFrame.maxX {
            next.x = max(visibleFrame.minX, visibleFrame.maxX - next.width)
        }
        if next.maxY > visibleFrame.maxY {
            next.y = max(visibleFrame.minY, visibleFrame.maxY - next.height)
        }
        if next.minY < visibleFrame.minY {
            next.y = visibleFrame.minY
        }
        return next
    }

    public static func loadSnapshot(from defaults: UserDefaults = .standard) -> MacWindowPlacementSnapshot? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(MacWindowPlacementSnapshot.self, from: data)
    }

    public static func saveSnapshot(
        _ snapshot: MacWindowPlacementSnapshot,
        to defaults: UserDefaults = .standard
    ) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    private static func matchTargetScreen(
        for snapshot: MacWindowPlacementSnapshot,
        in screens: [MacDisplayDescriptor]
    ) -> MacDisplayDescriptor? {
        // 1. Display UUID uniquely distinguishes identical dual monitors across restarts and layout shifts.
        if let savedUUID = normalizedUUID(snapshot.screenUUID) {
            if let match = screens.first(where: { normalizedUUID($0.uuid) == savedUUID }) {
                return match
            }
        }

        // 2. Fallback to displayID only when UUIDs cannot disambiguate (never hijack a different UUID).
        if let savedID = snapshot.screenDisplayID, savedID != 0 {
            let savedUUID = normalizedUUID(snapshot.screenUUID)
            if let match = screens.first(where: { screen in
                guard screen.displayID == savedID else { return false }
                let candidateUUID = normalizedUUID(screen.uuid)
                return savedUUID == nil || candidateUUID == nil || candidateUUID == savedUUID
            }) {
                return match
            }
        }

        // 3. Fallback to identical screen bounds when a dock/cable reconnect assigns a new UUID.
        if snapshot.screenFrame.isValid {
            if let match = screens.first(where: { $0.frame.approximatelyEquals(snapshot.screenFrame) }) {
                return match
            }
        }

        return nil
    }

    private static func fullScreenFallbackFrame(
        on screen: MacDisplayDescriptor,
        previousSnapshot: MacWindowPlacementSnapshot?
    ) -> MacWindowRect {
        let visible = screen.visibleFrame
        guard let previous = previousSnapshot, previous.frame.isValid else {
            return visible
        }

        let sameScreenByUUID = normalizedUUID(previous.screenUUID) != nil
            && normalizedUUID(previous.screenUUID) == normalizedUUID(screen.uuid)
        let sameScreenByFrame = previous.screenFrame.approximatelyEquals(screen.frame)
        if sameScreenByUUID || sameScreenByFrame {
            return previous.frame
        }

        let width = min(visible.width, previous.frame.width)
        let height = min(visible.height, previous.frame.height)
        let x = visible.minX + max(0, (visible.width - width) / 2).rounded()
        let y = visible.minY + max(0, (visible.height - height) / 2).rounded()
        return MacWindowRect(x: x, y: y, width: width, height: height)
    }
}
