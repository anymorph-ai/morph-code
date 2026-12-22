#if os(macOS)
import AppKit
import MorphCore
import PDFKit
import WebKit

extension NSView {
    /// Returns the topmost hit-tested view in this view's window at `windowPoint` (in window base coordinates,
    /// such as `NSEvent.locationInWindow`).
    func morphTopmostHitView(atWindowPoint windowPoint: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor, let window else {
            return nil
        }
        return MorphMacCursorOcclusion.topmostHit(in: window, atWindowPoint: windowPoint).view
    }

    /// Returns the cached topmost hit-tested view and whether it owns a native cursor for `event`.
    /// Overlapping tracking areas sharing the same pointer event reuse a single `contentView.hitTest`.
    func morphTopmostHit(for event: NSEvent) -> MorphMacCursorOcclusion.TopmostHitResult {
        guard !isHiddenOrHasHiddenAncestor, let window else {
            return MorphMacCursorOcclusion.TopmostHitResult(view: nil, ownsNativeCursor: false)
        }
        return MorphMacCursorOcclusion.topmostHit(in: window, event: event)
    }

    /// Returns the topmost hit-tested view in this view's window for `event`, using the per-event hit-test cache.
    func morphTopmostHitView(for event: NSEvent) -> NSView? {
        morphTopmostHit(for: event).view
    }

    /// Returns `true` only when this view (or one of its descendants) is the topmost hit-tested view in its window
    /// at `windowPoint`.
    ///
    /// AppKit's `NSTrackingArea(.inVisibleRect)` and `addCursorRect(visibleRect, ...)` clip only against ancestor
    /// bounds and do not exclude sibling views or same-window SwiftUI `.overlay`s (Settings, dialogs, lightboxes,
    /// full-view inspector, find bar, composer dock).
    func morphIsTopmostHitTarget(atWindowPoint windowPoint: NSPoint) -> Bool {
        guard let hit = morphTopmostHitView(atWindowPoint: windowPoint) else {
            return false
        }
        return hit === self || hit.isDescendant(of: self)
    }

    /// Event-aware variant of `morphIsTopmostHitTarget(atWindowPoint:)` that reuses the per-event hit-test cache.
    func morphIsTopmostHitTarget(for event: NSEvent) -> Bool {
        guard let hit = morphTopmostHitView(for: event) else {
            return false
        }
        return hit === self || hit.isDescendant(of: self)
    }
}

@MainActor
enum MorphMacCursorOcclusion {
    struct TopmostHitResult {
        let view: NSView?
        let ownsNativeCursor: Bool
    }

    private struct HitTestCacheEntry {
        let windowNumber: Int
        let timestamp: TimeInterval
        let x: CGFloat
        let y: CGFloat
        weak var hitView: NSView?
        let hadHitView: Bool
        let ownsNativeCursor: Bool
    }

    private static var hitTestCache: HitTestCacheEntry?
    private static var activeOverlayCount: Int = 0

    /// Whether a same-window modal overlay (Settings, dialog, lightbox, full-view inspector) is currently tracked.
    static var hasActiveModalOverlay: Bool {
        activeOverlayCount > 0
    }

    /// Clears the 1-slot per-event hit-test cache (called automatically when overlays appear or disappear).
    static func invalidateHitTestCache() {
        hitTestCache = nil
    }

    private static func isCacheablePointerEventType(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .mouseMoved, .cursorUpdate, .mouseEntered, .mouseExited:
            return true
        default:
            return false
        }
    }

    static func topmostHit(in window: NSWindow, event: NSEvent) -> TopmostHitResult {
        let timestamp: TimeInterval? = (event.timestamp > 0 && isCacheablePointerEventType(event.type))
            ? event.timestamp
            : nil
        return topmostHit(in: window, atWindowPoint: event.locationInWindow, eventTimestamp: timestamp)
    }

    static func topmostHit(
        in window: NSWindow,
        atWindowPoint windowPoint: NSPoint,
        eventTimestamp: TimeInterval? = nil
    ) -> TopmostHitResult {
        guard !window.isMiniaturized, let contentView = window.contentView else {
            return TopmostHitResult(view: nil, ownsNativeCursor: false)
        }
        let contentLocalPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.bounds.contains(contentLocalPoint) else {
            return TopmostHitResult(view: nil, ownsNativeCursor: false)
        }

        let windowNumber = window.windowNumber
        let cacheTimestamp: TimeInterval?
        if let eventTimestamp, eventTimestamp > 0 {
            cacheTimestamp = eventTimestamp
        } else if let currentEvent = NSApp.currentEvent,
                  currentEvent.timestamp > 0,
                  currentEvent.windowNumber == windowNumber,
                  isCacheablePointerEventType(currentEvent.type),
                  currentEvent.locationInWindow == windowPoint {
            cacheTimestamp = currentEvent.timestamp
        } else {
            cacheTimestamp = nil
        }

        if let timestamp = cacheTimestamp,
           let cached = hitTestCache,
           cached.windowNumber == windowNumber,
           cached.timestamp == timestamp,
           cached.x == windowPoint.x,
           cached.y == windowPoint.y {
            if !cached.hadHitView {
                return TopmostHitResult(view: nil, ownsNativeCursor: false)
            }
            if let hitView = cached.hitView,
               hitView.window === window,
               !hitView.isHiddenOrHasHiddenAncestor {
                return TopmostHitResult(view: hitView, ownsNativeCursor: cached.ownsNativeCursor)
            }
        }

        let contentSuperviewPoint: NSPoint
        if let superview = contentView.superview {
            contentSuperviewPoint = superview.convert(windowPoint, from: nil)
        } else {
            contentSuperviewPoint = windowPoint
        }
        let hit = contentView.hitTest(contentSuperviewPoint)
        let ownsNative = computeViewOwnsNativeCursor(hit)
        if let timestamp = cacheTimestamp {
            hitTestCache = HitTestCacheEntry(
                windowNumber: windowNumber,
                timestamp: timestamp,
                x: windowPoint.x,
                y: windowPoint.y,
                hitView: hit,
                hadHitView: hit != nil,
                ownsNativeCursor: ownsNative
            )
        }
        return TopmostHitResult(view: hit, ownsNativeCursor: ownsNative)
    }

    static func cursorKind(for cursor: NSCursor) -> MacOverlayCursorPolicy.CursorKind {
        let iBeam = NSCursor.iBeam
        if cursor === iBeam {
            return .iBeam
        }
        let pointingHand = NSCursor.pointingHand
        if cursor === pointingHand {
            return .pointingHand
        }
        let arrow = NSCursor.arrow
        if cursor === arrow {
            return .arrow
        }
        if cursor.isEqual(iBeam) {
            return .iBeam
        }
        if cursor.isEqual(pointingHand) {
            return .pointingHand
        }
        if cursor.isEqual(arrow) {
            return .arrow
        }
        return .other
    }

    static func nsCursor(for kind: MacOverlayCursorPolicy.CursorKind) -> NSCursor {
        switch kind {
        case .arrow, .other:
            return .arrow
        case .iBeam:
            return .iBeam
        case .pointingHand:
            return .pointingHand
        }
    }

    static func setCursorIfNeeded(_ cursor: NSCursor) {
        let current = NSCursor.current
        if current === cursor || current.isEqual(cursor) {
            return
        }
        cursor.set()
    }

    static func setCursorIfNeeded(kind: MacOverlayCursorPolicy.CursorKind) {
        setCursorIfNeeded(nsCursor(for: kind))
    }

    static func currentCursorMatches(_ applied: MacOverlayCursorPolicy.CursorKind?) -> Bool {
        guard let applied else { return false }
        let current = NSCursor.current
        switch applied {
        case .arrow:
            let arrow = NSCursor.arrow
            return current === arrow || current.isEqual(arrow)
        case .iBeam:
            let iBeam = NSCursor.iBeam
            return current === iBeam || current.isEqual(iBeam)
        case .pointingHand:
            let pointingHand = NSCursor.pointingHand
            return current === pointingHand || current.isEqual(pointingHand)
        case .other:
            return cursorKind(for: current) == .other
        }
    }

    /// Returns `event` unchanged when it is already a `.cursorUpdate` event, or synthesizes a `.cursorUpdate`
    /// `NSEvent` with the same location, modifiers, timestamp, and window number when refreshing from `.mouseMoved`.
    ///
    /// AppKit's `-[NSTextView cursorUpdate:]` reads `event.trackingArea`, which throws
    /// `NSInternalInconsistencyException` if given a `.mouseMoved` event.
    static func cursorUpdateEvent(from event: NSEvent, fallbackWindowNumber: Int? = nil) -> NSEvent? {
        if event.type == .cursorUpdate {
            return event
        }
        let windowNumber = event.windowNumber != 0 ? event.windowNumber : (fallbackWindowNumber ?? 0)
        return NSEvent.enterExitEvent(
            with: .cursorUpdate,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil
        )
    }

    /// Memoizes `NSHostingView` subclass checks by metatype identity so 120Hz `mouseMoved` hit-testing avoids
    /// repeated `String(describing: type(of:))` Swift reflection allocations.
    private static var hostingViewTypes: [ObjectIdentifier: Bool] = [:]

    private static func isHostingView(_ view: NSView) -> Bool {
        let viewType = type(of: view)
        let key = ObjectIdentifier(viewType)
        if let cached = hostingViewTypes[key] {
            return cached
        }
        let result = String(describing: viewType).hasPrefix("NSHostingView")
        if hostingViewTypes.count >= 2048 {
            hostingViewTypes.removeAll(keepingCapacity: true)
        }
        hostingViewTypes[key] = result
        return result
    }

    /// Returns `true` when `view` (or an ancestor inside the same hosting layer) is an AppKit view that manages
    /// its own cursor (text inputs, selectable markdown hosts, web views, PDF views).
    static func viewOwnsNativeCursor(_ view: NSView?) -> Bool {
        guard let view else { return false }
        if let cached = hitTestCache,
           cached.hitView === view,
           view.window?.windowNumber == cached.windowNumber {
            return cached.ownsNativeCursor
        }
        return computeViewOwnsNativeCursor(view)
    }

    private static func computeViewOwnsNativeCursor(_ view: NSView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is NSTextView
                || candidate is NSTextField
                || candidate is MorphMarkdownHostView
                || candidate is WKWebView
                || candidate is PDFView {
                return true
            }
            if isHostingView(candidate) {
                return false
            }
            current = candidate.superview
        }
        return false
    }

    /// Reconciles the key window's cursor when a same-window SwiftUI overlay (Settings, dialog, lightbox,
    /// full-view inspector) appears or disappears, so a stale `iBeam` / `pointingHand` from behind the overlay
    /// clears immediately even before the user moves the pointer.
    static func reconcileKeyWindowCursor(overlayAppeared: Bool) {
        if overlayAppeared {
            activeOverlayCount += 1
        } else if activeOverlayCount > 0 {
            activeOverlayCount -= 1
        }
        hitTestCache = nil
        applyReconciliation(resetStaleToArrow: overlayAppeared)
        DispatchQueue.main.async {
            hitTestCache = nil
            applyReconciliation(resetStaleToArrow: false)
        }
    }

    private static func applyReconciliation(resetStaleToArrow: Bool) {
        guard let window = NSApp.keyWindow, let contentView = window.contentView else { return }
        if resetStaleToArrow {
            let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let localPoint = contentView.convert(windowPoint, from: nil)
            if contentView.bounds.contains(localPoint) {
                let superviewPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
                let hit = contentView.hitTest(superviewPoint)
                if !computeViewOwnsNativeCursor(hit) {
                    let current = cursorKind(for: .current)
                    if current == .iBeam || current == .pointingHand {
                        setCursorIfNeeded(.arrow)
                    }
                }
            }
        }
        window.invalidateCursorRects(for: contentView)
    }
}

/// Shared occlusion guard for AppKit `NSTextView` subclasses whose legacy `addCursorRect(_:cursor:)` is suppressed
/// so cursor updates flow strictly through hit-tested `cursorUpdate(with:)` and `mouseMoved(with:)`.
///
/// Reference type so AppKit `super` forwarding never runs inside a tracked `swift_beginAccess` mutation scope on
/// the owning `NSTextView` subclass.
@MainActor
final class MorphMacTextViewCursorGuard {
    private var policy = MacOverlayCursorPolicy()

    func reset() {
        policy.resetOwnership()
    }

    func handleCursorUpdate(
        in view: NSTextView,
        event: NSEvent,
        overrideCursor: MacOverlayCursorPolicy.CursorKind? = nil,
        callSuper: (NSEvent) -> Void
    ) {
        let hitResult = view.morphTopmostHit(for: event)
        let isTopmost = hitResult.view.map { $0 === view || $0.isDescendant(of: view) } ?? false
        let currentMatches = MorphMacCursorOcclusion.currentCursorMatches(policy.appliedCursor)
        let decision = policy.evaluateNativeTextView(
            event: .cursorUpdate,
            isTopmostHitTarget: isTopmost,
            hitTargetOwnsNativeCursor: hitResult.ownsNativeCursor,
            currentCursorMatchesApplied: currentMatches
        )
        switch decision {
        case .forwardToSuper, .refreshAndForwardToSuper:
            if let overrideCursor {
                MorphMacCursorOcclusion.setCursorIfNeeded(kind: overrideCursor)
                policy.recordAppliedCursor(overrideCursor)
            } else if let cursorEvent = MorphMacCursorOcclusion.cursorUpdateEvent(
                from: event,
                fallbackWindowNumber: view.window?.windowNumber
            ) {
                callSuper(cursorEvent)
                policy.recordAppliedCursor(MorphMacCursorOcclusion.cursorKind(for: .current))
            }
        case .resetToArrow:
            MorphMacCursorOcclusion.setCursorIfNeeded(.arrow)
        case .ignore:
            break
        }
    }

    func handleMouseMoved(
        in view: NSTextView,
        event: NSEvent,
        overrideCursor: MacOverlayCursorPolicy.CursorKind? = nil,
        callSuperCursorUpdate: (NSEvent) -> Void,
        callSuperMouseMoved: (NSEvent) -> Void
    ) {
        let hitResult = view.morphTopmostHit(for: event)
        let isTopmost = hitResult.view.map { $0 === view || $0.isDescendant(of: view) } ?? false
        let currentMatches = MorphMacCursorOcclusion.currentCursorMatches(policy.appliedCursor)
        let decision = policy.evaluateNativeTextView(
            event: .mouseMoved,
            isTopmostHitTarget: isTopmost,
            hitTargetOwnsNativeCursor: hitResult.ownsNativeCursor,
            currentCursorMatchesApplied: currentMatches
        )
        switch decision {
        case .refreshAndForwardToSuper:
            if let overrideCursor {
                MorphMacCursorOcclusion.setCursorIfNeeded(kind: overrideCursor)
                policy.recordAppliedCursor(overrideCursor)
            } else {
                if let cursorEvent = MorphMacCursorOcclusion.cursorUpdateEvent(
                    from: event,
                    fallbackWindowNumber: view.window?.windowNumber
                ) {
                    callSuperCursorUpdate(cursorEvent)
                }
                callSuperMouseMoved(event)
                policy.recordAppliedCursor(MorphMacCursorOcclusion.cursorKind(for: .current))
            }
        case .forwardToSuper:
            if let overrideCursor {
                MorphMacCursorOcclusion.setCursorIfNeeded(kind: overrideCursor)
                policy.recordAppliedCursor(overrideCursor)
            } else {
                callSuperMouseMoved(event)
                policy.recordAppliedCursor(MorphMacCursorOcclusion.cursorKind(for: .current))
            }
        case .resetToArrow:
            MorphMacCursorOcclusion.setCursorIfNeeded(.arrow)
        case .ignore:
            break
        }
    }

    func handleMouseExited(
        in view: NSView,
        event: NSEvent,
        callSuper: (NSEvent) -> Void
    ) {
        guard policy.appliedCursor != nil else {
            callSuper(event)
            return
        }
        let currentMatches = MorphMacCursorOcclusion.currentCursorMatches(policy.appliedCursor)
        guard currentMatches else {
            policy.resetOwnership()
            callSuper(event)
            return
        }
        let hitResult = view.morphTopmostHit(for: event)
        let isTopmost = hitResult.view.map { $0 === view || $0.isDescendant(of: view) } ?? false
        let decision = policy.evaluateNativeTextView(
            event: .mouseExited,
            isTopmostHitTarget: isTopmost,
            hitTargetOwnsNativeCursor: hitResult.ownsNativeCursor,
            currentCursorMatchesApplied: true
        )
        switch decision {
        case .resetToArrow:
            MorphMacCursorOcclusion.setCursorIfNeeded(.arrow)
        case .forwardToSuper, .refreshAndForwardToSuper, .ignore:
            break
        }
        callSuper(event)
    }
}
#endif
