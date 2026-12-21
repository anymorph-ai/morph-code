import Foundation

/// Animation state of the Morph AI mascot (10 morphing poses with spring transitions).
public enum MorphMascotState: String, CaseIterable, Identifiable, Hashable, Sendable {
    case idle
    case working
    case writing
    case searching
    case thinking
    case social
    case coding
    case waiting
    case success
    case error

    public var id: String { rawValue }

    /// Short English state title matching the Design Library & prototype labels.
    public var displayName: String {
        switch self {
        case .idle: return "Default"
        case .working: return "Working"
        case .writing: return "Writing"
        case .searching: return "Searching"
        case .thinking: return "Thinking"
        case .social: return "Social"
        case .coding: return "Coding"
        case .waiting: return "Waiting"
        case .success: return "Done"
        case .error: return "Error"
        }
    }

    /// Short localized subtitle explaining the motion motif.
    public var subtitle: String {
        switch self {
        case .idle: return L("Idle")
        case .working: return L("Inchworm")
        case .writing: return L("Writing")
        case .searching: return L("Searching")
        case .thinking: return L("Thinking")
        case .social: return L("Social")
        case .coding: return L("Coding")
        case .waiting: return L("Awaiting")
        case .success: return L("Done")
        case .error: return L("Error")
        }
    }

    /// Maps a live tool execution step category to the corresponding mascot pose.
    public init(stepKind: CodeStepKind) {
        switch stepKind {
        case .execute, .edit:
            self = .coding
        case .other:
            self = .working
        case .read, .search, .web, .browser:
            self = .searching
        case .agent:
            self = .social
        }
    }

    /// Resolves the live mascot state for a running Morph Code turn.
    public static func forCodeLiveTurn(
        entries: [CodeTurnBlock],
        approval: CodeApproval?,
        question: CodeUserQuestion?,
        isCancelling: Bool,
        hasPendingSecret: Bool = false,
        hasBrowserHandoff: Bool = false,
        isStreamingText: Bool = false
    ) -> MorphMascotState {
        if isCancelling {
            return .error
        }
        if approval != nil || question != nil || hasPendingSecret || hasBrowserHandoff {
            return .waiting
        }
        if let activeStep = entries.last(where: { $0.isStep && ($0.isRunning || $0.subagentStatus == "running") }) {
            return MorphMascotState(stepKind: CodeStepKind(block: activeStep))
        }
        if entries.contains(where: { $0.isHTMLPreview && $0.isRunning }) {
            return .writing
        }
        if isStreamingText {
            return .writing
        }
        return .thinking
    }

    /// Representative static timestamp used when Reduce Motion is enabled.
    public var reduceMotionSampleTime: Double {
        switch self {
        case .idle: return 0.0
        case .working: return 0.36
        case .writing: return 0.22
        case .searching: return 0.42
        case .thinking: return 0.38
        case .social: return 0.40
        case .coding: return 0.0
        case .waiting: return 0.28
        case .success: return 0.38
        case .error: return 0.24
        }
    }

    /// Whether this pose represents live background work.
    public var isActivelyRunning: Bool {
        switch self {
        case .working, .writing, .searching, .thinking, .social, .coding:
            return true
        case .idle, .waiting, .success, .error:
            return false
        }
    }
}

/// Deterministic snapshot of the macOS menu-bar mascot pose and compact numeric badge for Morph Code.
public struct MorphMenuBarSummary: Equatable, Sendable {
    public let mascotState: MorphMascotState
    public let runningCount: Int
    public let pendingApprovalCount: Int
    public let badgeCount: Int

    public var isActive: Bool {
        mascotState.isActivelyRunning
    }

    public init(
        mascotState: MorphMascotState,
        runningCount: Int,
        pendingApprovalCount: Int
    ) {
        self.mascotState = mascotState
        self.runningCount = max(0, runningCount)
        self.pendingApprovalCount = max(0, pendingApprovalCount)
        self.badgeCount = self.pendingApprovalCount > 0 ? self.pendingApprovalCount : self.runningCount
    }

    private static let activePriority: [MorphMascotState] = [
        .coding, .working, .writing, .searching, .social, .thinking,
    ]

    public static func resolve(
        isOffline: Bool,
        codePendingApprovalCount: Int,
        codeLiveStates: [MorphMascotState],
        hasUnreadFailedCode: Bool,
        hasUnreadCompletedCode: Bool
    ) -> MorphMenuBarSummary {
        let pending = max(0, codePendingApprovalCount)
        let running = codeLiveStates.count

        if isOffline {
            return MorphMenuBarSummary(mascotState: .error, runningCount: running, pendingApprovalCount: pending)
        }

        let activeStates = codeLiveStates

        if pending > 0 || activeStates.contains(.waiting) {
            return MorphMenuBarSummary(mascotState: .waiting, runningCount: running, pendingApprovalCount: pending)
        }

        if !activeStates.isEmpty {
            if activeStates.contains(.error) {
                return MorphMenuBarSummary(mascotState: .error, runningCount: running, pendingApprovalCount: pending)
            }
            for candidate in activePriority where activeStates.contains(candidate) {
                return MorphMenuBarSummary(mascotState: candidate, runningCount: running, pendingApprovalCount: pending)
            }
            return MorphMenuBarSummary(mascotState: .working, runningCount: running, pendingApprovalCount: pending)
        }

        if hasUnreadFailedCode {
            return MorphMenuBarSummary(mascotState: .error, runningCount: running, pendingApprovalCount: pending)
        }

        if hasUnreadCompletedCode {
            return MorphMenuBarSummary(mascotState: .success, runningCount: running, pendingApprovalCount: pending)
        }

        return MorphMenuBarSummary(mascotState: .idle, runningCount: running, pendingApprovalCount: pending)
    }
}

/// Unified visibility and motion gate shared by all continuous SwiftUI and Core Animation indicators
/// (`MorphMascotView`, `MorphShimmerText`, `MorphAntigravityDots`, `MorphSyncIcon`, `MorphThinkingMark`,
/// `DraftPolishSweep`, and `MorphDictationLiveDot`).
public enum MorphAnimationRenderPolicy {
    /// Returns `true` only when the app, window, tab/keep-alive pane, and warm media container are all visible
    /// and motion is enabled.
    public static func shouldAnimate(
        reduceMotion: Bool,
        isAppBackground: Bool,
        isWindowVisible: Bool,
        isPaneVisible: Bool,
        isMediaVisible: Bool = true,
        isPaused: Bool = false
    ) -> Bool {
        !reduceMotion
            && !isPaused
            && !isAppBackground
            && isWindowVisible
            && isPaneVisible
            && isMediaVisible
    }

    /// Suppresses sub-pixel mouse jitter so continuous hover handlers do not trigger 120Hz SwiftUI `body` churn.
    public static func shouldUpdateHoverCoordinate(
        previous: Double?,
        next: Double,
        threshold: Double = 0.75
    ) -> Bool {
        guard let previous else { return true }
        return abs(next - previous) >= threshold
    }
}

/// Pure render-scheduling policy keeping mascot CPU and memory footprint negligible when idle, offscreen, or parked.
public enum MorphMascotRenderPolicy {
    /// Determines whether `MorphMascotView` needs a running animation timeline on this frame.
    /// Resting `.idle` instances stay paused (zero per-frame CPU/GPU work) unless interacted with, settling,
    /// or explicitly opted in (e.g. Design Library showcase).
    public static func shouldRunTimeline(
        state: MorphMascotState,
        reduceMotion: Bool,
        isPaused: Bool,
        isAppBackground: Bool,
        isWindowVisible: Bool = true,
        isPaneVisible: Bool,
        isMediaVisible: Bool,
        animateWhenIdle: Bool,
        pointerActive: Bool,
        isWakingIdle: Bool
    ) -> Bool {
        guard MorphAnimationRenderPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            isAppBackground: isAppBackground,
            isWindowVisible: isWindowVisible,
            isPaneVisible: isPaneVisible,
            isMediaVisible: isMediaVisible,
            isPaused: isPaused
        ) else {
            return false
        }
        if state != .idle {
            return true
        }
        return animateWhenIdle || pointerActive || isWakingIdle
    }

    /// Caps SwiftUI `TimelineView(.animation)` cadence so ProMotion (120Hz) displays never over-render small mascots.
    public static func preferredFrameInterval(displaySize: Double) -> TimeInterval {
        displaySize <= 28 ? (1.0 / 24.0) : (1.0 / 30.0)
    }

    /// Uses fewer squircle polygon vertices on compact inline mascots (`<= 28pt`) where 24 vertices are sub-pixel identical.
    public static func blobVertexSteps(displaySize: Double) -> Int {
        displaySize <= 28 ? 24 : 64
    }
}

/// Optional writing implement shown behind the right hand in `.writing`.
public enum MorphMascotPenStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    case quill
    case pencil
    case none

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .quill: return L("Quill")
        case .pencil: return L("Pencil")
        case .none: return L("Blobs Only")
        }
    }
}

/// Thinking motion variant compared in the Design Library (`.orbit` is the default).
public enum MorphMascotThinkingStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    case orbit
    case wave
    case tilt
    case bubble

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .orbit: return L("Orbit")
        case .wave: return L("Wave")
        case .tilt: return L("Tilt")
        case .bubble: return L("Bubble")
        }
    }
}

/// Continuous curvature profile for the three rounded-diamond mascot blobs.
public enum MorphMascotCurveStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    case soft
    case rounder
    case original

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .soft: return "Squircle 2.30"
        case .rounder: return "Squircle 2.16"
        case .original: return "Original rx 42%"
        }
    }
}

/// Spring responsiveness preset for state-to-state morphing.
public enum MorphMascotSpringPreset: String, CaseIterable, Identifiable, Hashable, Sendable {
    case snappy
    case calm

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .snappy: return L("Snappy")
        case .calm: return L("Calm")
        }
    }

    public var bodyStiffness: Double {
        switch self {
        case .snappy: return 220
        case .calm: return 125
        }
    }

    public var bodyDamping: Double {
        switch self {
        case .snappy: return 17
        case .calm: return 18
        }
    }
}

/// Monochrome usage-load mood modulating animation pace, eye openness, and posture sag.
public enum MorphMascotUsageLevel: String, CaseIterable, Identifiable, Hashable, Sendable {
    case low
    case medium
    case high

    public var id: String { rawValue }

    public var samplePercent: Int {
        switch self {
        case .low: return 28
        case .medium: return 76
        case .high: return 96
        }
    }

    public var speedMultiplier: Double {
        switch self {
        case .low: return 1.0
        case .medium: return 1.20
        case .high: return 0.64
        }
    }

    public var eyeOpenness: Double {
        switch self {
        case .low: return 1.0
        case .medium: return 0.86
        case .high: return 0.48
        }
    }

    public var postureSag: Double {
        switch self {
        case .low: return 0.0
        case .medium: return 0.5
        case .high: return 3.0
        }
    }

    public var label: String {
        switch self {
        case .low: return L("Relaxed")
        case .medium: return L("Focused")
        case .high: return L("Near Limit")
        }
    }

    public static func from(ratio: Double) -> MorphMascotUsageLevel {
        if ratio < 0.65 { return .low }
        if ratio < 0.90 { return .medium }
        return .high
    }
}

/// Lightweight 2D point in the mascot's canonical `200×200` coordinate space.
public struct MorphMascotPoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Target pose for a single blob + its independent eye rig.
public struct MorphMascotBlobTarget: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var scaleX: Double
    public var scaleY: Double
    public var tiltDegrees: Double
    public var eyeScale: Double
    public var eyeOffsetX: Double
    public var eyeOffsetY: Double
    public var eyeHeightScale: Double
    public var eyeOpacity: Double
    /// Eye expression blend: `-1.0` = error/squint, `0.0` = neutral pill, `+1.0` = happy smile arch.
    public var eyeMood: Double

    public init(
        x: Double,
        y: Double,
        scaleX: Double = 1,
        scaleY: Double = 1,
        tiltDegrees: Double = 0,
        eyeScale: Double = 1,
        eyeOffsetX: Double = 0,
        eyeOffsetY: Double = 0,
        eyeHeightScale: Double = 1,
        eyeOpacity: Double = 0,
        eyeMood: Double = 0
    ) {
        self.x = x
        self.y = y
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.tiltDegrees = tiltDegrees
        self.eyeScale = eyeScale
        self.eyeOffsetX = eyeOffsetX
        self.eyeOffsetY = eyeOffsetY
        self.eyeHeightScale = eyeHeightScale
        self.eyeOpacity = eyeOpacity
        self.eyeMood = eyeMood
    }
}

/// Target pose for the translucent writing implement held behind the right hand.
public struct MorphMascotPenTarget: Equatable, Sendable {
    public var opacity: Double
    public var x: Double
    public var y: Double
    public var rotationDegrees: Double

    public init(opacity: Double = 0, x: Double = 136, y: Double = 115, rotationDegrees: Double = 28) {
        self.opacity = opacity
        self.x = x
        self.y = y
        self.rotationDegrees = rotationDegrees
    }
}

/// Target poses for the bottom-cropped gradient sheet and shoulder-tossed blank sheet in `.searching`.
public struct MorphMascotPaperTarget: Equatable, Sendable {
    public var heldOpacity: Double
    public var heldX: Double
    public var heldY: Double
    public var heldRotationDegrees: Double
    public var heldScale: Double

    public var tossOpacity: Double
    public var tossX: Double
    public var tossY: Double
    public var tossRotationDegrees: Double
    public var tossScale: Double

    public init(
        heldOpacity: Double = 0,
        heldX: Double = 100,
        heldY: Double = 146,
        heldRotationDegrees: Double = 0,
        heldScale: Double = 0.9,
        tossOpacity: Double = 0,
        tossX: Double = 100,
        tossY: Double = 120,
        tossRotationDegrees: Double = 0,
        tossScale: Double = 0.9
    ) {
        self.heldOpacity = heldOpacity
        self.heldX = heldX
        self.heldY = heldY
        self.heldRotationDegrees = heldRotationDegrees
        self.heldScale = heldScale
        self.tossOpacity = tossOpacity
        self.tossX = tossX
        self.tossY = tossY
        self.tossRotationDegrees = tossRotationDegrees
        self.tossScale = tossScale
    }
}

/// Rotating 10-dot autonomous ring parameters used by `.coding` (matching Anymorph Dashboard's `DottedCircle` mark + center Morph eyes).
public struct MorphMascotRingTarget: Equatable, Sendable {
    /// `0.0` = 3-blob vector mascot, `1.0` = 10-dot rotating ring with centered Morph eyes.
    public var blend: Double
    /// Clockwise ring rotation angle in degrees.
    public var rotationDegrees: Double
    /// Number of evenly spaced dots around the ring (10 matches `DOTTED_CIRCLE_DOTS`).
    public var dotCount: Int
    /// Ring center radius in canonical `200×200` canvas coordinates.
    public var ringRadius: Double
    /// Individual dot radius in canonical `200×200` canvas coordinates.
    public var dotRadius: Double

    public init(
        blend: Double = 0,
        rotationDegrees: Double = 0,
        dotCount: Int = 10,
        ringRadius: Double = 51.0,
        dotRadius: Double = 8.4
    ) {
        self.blend = blend
        self.rotationDegrees = rotationDegrees
        self.dotCount = dotCount
        self.ringRadius = ringRadius
        self.dotRadius = dotRadius
    }
}

/// Stack-allocated 3-blob target snapshot for zero-allocation per-frame simulation.
public struct MorphMascotInlineTargets: Equatable, Sendable {
    public var blob0: MorphMascotBlobTarget
    public var blob1: MorphMascotBlobTarget
    public var blob2: MorphMascotBlobTarget
    public var pen: MorphMascotPenTarget
    public var paper: MorphMascotPaperTarget
    public var ring: MorphMascotRingTarget

    public init(
        blob0: MorphMascotBlobTarget,
        blob1: MorphMascotBlobTarget,
        blob2: MorphMascotBlobTarget,
        pen: MorphMascotPenTarget = MorphMascotPenTarget(),
        paper: MorphMascotPaperTarget = MorphMascotPaperTarget(),
        ring: MorphMascotRingTarget = MorphMascotRingTarget()
    ) {
        self.blob0 = blob0
        self.blob1 = blob1
        self.blob2 = blob2
        self.pen = pen
        self.paper = paper
        self.ring = ring
    }

    public subscript(index: Int) -> MorphMascotBlobTarget {
        get {
            switch index {
            case 0: return blob0
            case 1: return blob1
            default: return blob2
            }
        }
        set {
            switch index {
            case 0: blob0 = newValue
            case 1: blob1 = newValue
            default: blob2 = newValue
            }
        }
    }
}

/// Complete target snapshot for one simulation tick.
public struct MorphMascotTargetFrame: Equatable, Sendable {
    /// Always 3 elements: `[0] = head`, `[1] = left/tail`, `[2] = right/middle`.
    public var blobs: [MorphMascotBlobTarget]
    public var pen: MorphMascotPenTarget
    public var paper: MorphMascotPaperTarget
    public var ring: MorphMascotRingTarget

    public init(
        blobs: [MorphMascotBlobTarget],
        pen: MorphMascotPenTarget,
        paper: MorphMascotPaperTarget,
        ring: MorphMascotRingTarget = MorphMascotRingTarget()
    ) {
        self.blobs = blobs
        self.pen = pen
        self.paper = paper
        self.ring = ring
    }
}

/// Deterministic geometry, spring integrator, and 10-state procedural pose generator for the Morph AI mascot.
public enum MorphMascotKinematics {
    public static let canvasSize: Double = 200.0
    public static let tightCropOrigin: Double = 24.0
    public static let tightCropSize: Double = 152.0

    public static let eyeWidth: Double = 8.1
    public static let eyeHeight: Double = 15.0
    public static let eyeHalfSpacing: Double = 9.0
    public static let eyeBaseOffsetY: Double = -3.6

    public static let penMaxOpacity: Double = 0.62
    public static let tossPaperMaxOpacity: Double = 0.68

    public static let defaultHead = MorphMascotPoint(x: 100.0, y: 79.0)
    public static let defaultLeft = MorphMascotPoint(x: 58.2, y: 120.8)
    public static let defaultRight = MorphMascotPoint(x: 141.8, y: 120.8)

    /// 7-stop scrim gradient stops (`offset`, `opacity`) for the bottom-cropped paper in `.searching`.
    public static let heldPaperGradientStops: [(location: Double, opacity: Double)] = [
        (0.00, 0.56),
        (0.18, 0.48),
        (0.36, 0.36),
        (0.54, 0.24),
        (0.72, 0.12),
        (0.88, 0.04),
        (1.00, 0.00),
    ]

    /// Draw order of the 3 blob indices (`0` = head, `1` = left, `2` = right) so hands layer in front during writing/searching/waiting.
    public static func renderOrder(for state: MorphMascotState) -> [Int] {
        let t = renderOrderTuple(for: state)
        return [t.0, t.1, t.2]
    }

    /// Allocation-free draw order tuple for hot Canvas render loops.
    public static func renderOrderTuple(for state: MorphMascotState) -> (Int, Int, Int) {
        switch state {
        case .writing, .searching, .waiting:
            return (0, 1, 2)
        case .idle, .working, .thinking, .social, .coding, .success, .error:
            return (1, 2, 0)
        }
    }

    /// Generates 45-degree rotated G2 Superellipse (Squircle) vertices centered at `(0, 0)`.
    public static func squircleDiamondPoints(halfSize: Double, exponent: Double, steps: Int = 120) -> [MorphMascotPoint] {
        let count = max(12, steps)
        let invSqrt2 = 1.0 / sqrt(2.0)
        let power = 2.0 / exponent
        var points: [MorphMascotPoint] = []
        points.reserveCapacity(count)

        for i in 0..<count {
            let theta = (Double(i) / Double(count)) * Double.pi * 2.0
            let c = cos(theta)
            let s = sin(theta)
            let x0 = (c >= 0 ? 1.0 : -1.0) * pow(abs(c), power) * halfSize
            let y0 = (s >= 0 ? 1.0 : -1.0) * pow(abs(s), power) * halfSize
            let x = (x0 - y0) * invSqrt2
            let y = (x0 + y0) * invSqrt2
            points.append(MorphMascotPoint(x: x, y: y))
        }
        return points
    }

    /// Exponentially-damped spring step matching the prototype's `stepSpring`.
    public static func stepSpring(
        value: Double,
        velocity: Double,
        target: Double,
        stiffness: Double,
        damping: Double,
        dt: Double
    ) -> (value: Double, velocity: Double) {
        let force = (target - value) * stiffness
        var nextVelocity = velocity + force * dt
        nextVelocity *= exp(-damping * dt)
        let nextValue = value + nextVelocity * dt
        return (nextValue, nextVelocity)
    }

    public static func easeOutCubic(_ x: Double) -> Double {
        let clamped = max(0.0, min(1.0, x))
        return 1.0 - pow(1.0 - clamped, 3.0)
    }

    /// Computes the procedural target pose for all 3 blobs, pen, and searching papers at simulation time `time`.
    public static func targets(
        state: MorphMascotState,
        time t: Double,
        thinkingStyle: MorphMascotThinkingStyle = .orbit,
        penStyle: MorphMascotPenStyle = .quill,
        showPaper: Bool = true,
        usage: MorphMascotUsageLevel = .low,
        gazeX: Double = 0,
        gazeY: Double = 0,
        pointerActive: Bool = false
    ) -> MorphMascotTargetFrame {
        let inline = inlineTargets(
            state: state,
            time: t,
            thinkingStyle: thinkingStyle,
            penStyle: penStyle,
            showPaper: showPaper,
            usage: usage,
            gazeX: gazeX,
            gazeY: gazeY,
            pointerActive: pointerActive
        )
        return MorphMascotTargetFrame(
            blobs: [inline.blob0, inline.blob1, inline.blob2],
            pen: inline.pen,
            paper: inline.paper,
            ring: inline.ring
        )
    }

    /// Zero-allocation procedural target pose generator used by the hot per-frame renderer.
    public static func inlineTargets(
        state: MorphMascotState,
        time t: Double,
        thinkingStyle: MorphMascotThinkingStyle = .orbit,
        penStyle: MorphMascotPenStyle = .quill,
        showPaper: Bool = true,
        usage: MorphMascotUsageLevel = .low,
        gazeX: Double = 0,
        gazeY: Double = 0,
        pointerActive: Bool = false
    ) -> MorphMascotInlineTargets {
        let sag = usage.postureSag
        let eyeBaseH = usage.eyeOpenness

        var tg = MorphMascotInlineTargets(
            blob0: MorphMascotBlobTarget(x: defaultHead.x, y: defaultHead.y + sag, eyeHeightScale: eyeBaseH, eyeOpacity: 1),
            blob1: MorphMascotBlobTarget(x: defaultLeft.x, y: defaultLeft.y + sag, eyeHeightScale: eyeBaseH, eyeOpacity: 0),
            blob2: MorphMascotBlobTarget(x: defaultRight.x, y: defaultRight.y + sag, eyeHeightScale: eyeBaseH, eyeOpacity: 0)
        )

        var pen = MorphMascotPenTarget()
        var paper = MorphMascotPaperTarget()
        var ring = MorphMascotRingTarget()

        switch state {
        case .idle:
            let b0 = sin(t * 2.0)
            let b1 = sin(t * 2.0 - 0.55)
            tg[0].y += b0 * 1.3
            tg[0].scaleY = 1.0 + b0 * 0.012
            tg[0].scaleX = 1.0 - b0 * 0.009
            tg[1].y += b1 * 0.9
            tg[2].y += b1 * 0.9
            if pointerActive {
                let cx = max(-1.0, min(1.0, gazeX))
                let cy = max(-1.0, min(1.0, gazeY))
                tg[0].eyeOffsetX = cx * 7.6
                tg[0].eyeOffsetY = cy * 6.8
                tg[0].tiltDegrees = cx * 3.8
            }

        case .working:
            let period = 1.50
            let p = t.truncatingRemainder(dividingBy: period) / period
            let normalizedP = p < 0 ? p + 1.0 : p
            let arch = sin(min(1.0, normalizedP / 0.50) * Double.pi)
            let push = normalizedP > 0.44 ? sin(min(1.0, (normalizedP - 0.44) / 0.48) * Double.pi) : 0.0

            let s = 0.84
            let baseY = 112.0 + sag

            tg[1].x = 60.0 + arch * 12.0 - push * 4.0
            tg[1].y = baseY - arch * 2.0
            tg[1].scaleX = s * (1.0 - arch * 0.025 + push * 0.025)
            tg[1].scaleY = s * (1.0 + arch * 0.025 - push * 0.022)
            tg[1].eyeScale = s
            tg[1].tiltDegrees = arch * 7.0 - push * 3.0

            tg[2].x = 100.0 + arch * 2.0 + push * 4.0
            tg[2].y = baseY - arch * 25.0 + push * 2.0
            tg[2].scaleX = s * (1.0 - arch * 0.022 + push * 0.03)
            tg[2].scaleY = s * (1.0 + arch * 0.028 - push * 0.025)
            tg[2].eyeScale = s
            tg[2].tiltDegrees = -arch * 9.0 + push * 7.0

            tg[0].x = 140.0 - arch * 9.0 + push * 8.0
            tg[0].y = baseY + arch * 2.0 - push * 2.0
            tg[0].scaleX = s * (1.0 - arch * 0.02 + push * 0.032)
            tg[0].scaleY = s * (1.0 + arch * 0.022 - push * 0.025)
            tg[0].eyeScale = s
            tg[0].tiltDegrees = -arch * 4.0 + push * 5.0
            tg[0].eyeOffsetX = 5.8 + push * 0.9
            tg[0].eyeOffsetY = -0.3 + arch * 0.8

        case .writing:
            let scribbleX = sin(t * 11.0) * 6.4 + sin(t * 3.1) * 4.4
            let scribbleY = cos(t * 22.0) * 2.4 + cos(t * 6.2) * 1.2
            let headBob = sin(t * 11.0) * 0.9

            tg[0].x = 99.0 + sin(t * 3.1) * 1.6
            tg[0].y = 93.0 + sag + headBob
            tg[0].scaleX = 1.24
            tg[0].scaleY = 1.22
            tg[0].eyeScale = 1.22
            tg[0].tiltDegrees = 3.0 + sin(t * 5.5) * 1.6
            tg[0].eyeOffsetX = 3.2 + scribbleX * 0.28
            tg[0].eyeOffsetY = 7.4 + scribbleY * 0.22
            tg[0].eyeHeightScale = eyeBaseH * 0.92

            tg[1].x = 58.0
            tg[1].y = 131.0 + sag + sin(t * 5.5) * 0.8
            tg[1].scaleX = 0.68
            tg[1].scaleY = 0.64
            tg[1].eyeScale = 0.66
            tg[1].tiltDegrees = -9.0

            tg[2].x = 136.0 + scribbleX
            tg[2].y = 129.0 + sag + scribbleY
            tg[2].scaleX = 0.68
            tg[2].scaleY = 0.64
            tg[2].eyeScale = 0.66
            tg[2].tiltDegrees = 14.0 + cos(t * 11.0) * 9.0

            pen.opacity = penStyle != .none ? 1.0 : 0.0
            pen.x = tg[2].x + 2.0
            pen.y = tg[2].y + 2.0
            pen.rotationDegrees = 26.0 + sin(t * 11.0) * 7.0

        case .searching:
            let beatDur = 1.35
            let beatIndex = Int(floor(t / beatDur))
            let rawBp = t.truncatingRemainder(dividingBy: beatDur) / beatDur
            let bp = rawBp < 0 ? rawBp + 1.0 : rawBp
            let throwLeft = (beatIndex & 1) == 0
            let dir = throwLeft ? -1.0 : 1.0

            let snapKick = bp < 0.19 ? sin((bp / 0.19) * Double.pi) : 0.0
            let holdFloat = bp > 0.22 ? sin(((bp - 0.22) / 0.78) * Double.pi) * 2.0 : 0.0
            let antic = bp > 0.86 ? sin(((bp - 0.86) / 0.14) * Double.pi) : 0.0

            tg[0].x = 100.0 + dir * 2.5
            tg[0].y = 96.0 + sag + snapKick * 2.5 + antic * 1.8
            tg[0].scaleX = 1.14 + snapKick * 0.02
            tg[0].scaleY = 1.14 - snapKick * 0.02
            tg[0].eyeScale = 1.14
            tg[0].tiltDegrees = dir * (7.0 + snapKick * 4.0) - dir * antic * 3.0

            let scanX = bp > 0.28 ? sin(((bp - 0.28) / 0.72) * Double.pi * 2.0) * 2.4 : dir * 3.4
            tg[0].eyeOffsetX = scanX
            tg[0].eyeOffsetY = 7.4 - snapKick * 1.4 + antic * 1.0
            tg[0].eyeHeightScale = eyeBaseH * 0.92

            if throwLeft {
                tg[1].x = 48.0 - snapKick * 6.0
                tg[1].y = 58.0 + sag - snapKick * 8.0 - holdFloat
                tg[1].scaleX = 0.56
                tg[1].scaleY = 0.57
                tg[1].tiltDegrees = -26.0 - snapKick * 14.0

                tg[2].x = 140.0
                tg[2].y = 132.0 + sag + antic * 4.0 + holdFloat * 0.5
                tg[2].scaleX = 0.56
                tg[2].scaleY = 0.54
                tg[2].tiltDegrees = -8.0 - antic * 8.0
            } else {
                tg[1].x = 60.0
                tg[1].y = 132.0 + sag + antic * 4.0 + holdFloat * 0.5
                tg[1].scaleX = 0.56
                tg[1].scaleY = 0.54
                tg[1].tiltDegrees = 8.0 + antic * 8.0

                tg[2].x = 152.0 + snapKick * 6.0
                tg[2].y = 58.0 + sag - snapKick * 8.0 - holdFloat
                tg[2].scaleX = 0.56
                tg[2].scaleY = 0.57
                tg[2].tiltDegrees = 26.0 + snapKick * 14.0
            }
            tg[1].eyeScale = 0.56
            tg[2].eyeScale = 0.56

            if showPaper {
                let tossP = min(1.0, bp / 0.52)
                let te = easeOutCubic(tossP)
                if bp < 0.52 {
                    paper.tossOpacity = tossP < 0.55
                        ? tossPaperMaxOpacity
                        : max(0.0, tossPaperMaxOpacity * (1.0 - (tossP - 0.55) / 0.45))
                } else {
                    paper.tossOpacity = 0.0
                }
                paper.tossX = 100.0 + dir * (te * 78.0)
                paper.tossY = 154.0 + sag - sin(tossP * Double.pi * 0.78) * 98.0 + tossP * 14.0
                paper.tossRotationDegrees = dir * (te * 68.0)
                paper.tossScale = 0.94 - te * 0.24

                let riseP = bp > 0.20 ? min(1.0, (bp - 0.20) / 0.22) : 0.0
                let re = easeOutCubic(riseP)
                paper.heldOpacity = bp > 0.20 ? re : 0.0
                paper.heldX = 100.0 - dir * (1.0 - re) * 5.0 + sin(bp * Double.pi * 2.0) * 1.0
                paper.heldY = 165.0 + sag + (1.0 - re) * 14.0 + antic * 3.0
                paper.heldRotationDegrees = -dir * 3.0 + antic * dir * 4.0
                paper.heldScale = 0.92 + re * 0.08
            }

        case .thinking:
            switch thinkingStyle {
            case .orbit:
                let u = t * 2.55
                let a1 = u - 0.18 * sin(2.0 * u)
                let a2 = a1 + Double.pi
                let centerSpeed = pow(sin(a1), 2.0)
                tg[0].x = 100.0
                tg[0].y = 119.0 + sag + sin(u) * 1.4
                tg[0].scaleX = 1.18
                tg[0].scaleY = 1.18
                tg[0].eyeScale = 1.18
                tg[0].tiltDegrees = cos(a1) * 4.4
                tg[0].eyeOffsetX = cos(a1) * 6.2
                tg[0].eyeOffsetY = -6.8 + sin(a1) * 1.5

                let d1 = (sin(a1) + 1.0) * 0.5
                let d2 = (sin(a2) + 1.0) * 0.5
                let s1 = 0.46 + d1 * 0.12
                let s2 = 0.46 + d2 * 0.12

                tg[1].x = 100.0 + cos(a1) * 48.0
                tg[1].y = 68.0 + sag + sin(a1) * 11.5
                tg[1].scaleX = s1 * (1.0 + centerSpeed * 0.05)
                tg[1].scaleY = s1 * (1.0 - centerSpeed * 0.03)
                tg[1].eyeScale = s1
                tg[1].tiltDegrees = cos(a1) * 14.0

                tg[2].x = 100.0 + cos(a2) * 48.0
                tg[2].y = 68.0 + sag + sin(a2) * 11.5
                tg[2].scaleX = s2 * (1.0 + centerSpeed * 0.05)
                tg[2].scaleY = s2 * (1.0 - centerSpeed * 0.03)
                tg[2].eyeScale = s2
                tg[2].tiltDegrees = cos(a2) * 14.0

            case .wave:
                let w1 = max(0.0, sin(t * 2.8))
                let w0 = max(0.0, sin(t * 2.8 - 0.85))
                let w2 = max(0.0, sin(t * 2.8 - 1.7))

                tg[1].y += 3.0 - w1 * 5.8
                tg[1].scaleX = 1.0 + w1 * 0.05
                tg[1].scaleY = 1.0 + w1 * 0.05

                tg[0].y += 3.0 - w0 * 6.2
                tg[0].scaleX = 1.0 + w0 * 0.045
                tg[0].scaleY = 1.0 + w0 * 0.045
                tg[0].eyeOffsetX = 4.5 + sin(t * 1.4) * 1.6
                tg[0].eyeOffsetY = -6.2

                tg[2].y += 3.0 - w2 * 5.8
                tg[2].scaleX = 1.0 + w2 * 0.05
                tg[2].scaleY = 1.0 + w2 * 0.05

            case .tilt:
                tg[0].x = 100.0
                tg[0].y = 85.0 + sag + sin(t * 1.7) * 1.4
                tg[0].scaleX = 1.16
                tg[0].scaleY = 1.16
                tg[0].eyeScale = 1.16
                tg[0].tiltDegrees = 10.0 + sin(t * 1.3) * 2.5
                tg[0].eyeOffsetX = sin(t * 1.25) * 6.8
                tg[0].eyeOffsetY = -5.6 + cos(t * 2.5) * 1.1

                tg[1].x = 64.0
                tg[1].y = 131.0 + sag + sin(t * 1.7 + 0.5) * 1.1
                tg[1].scaleX = 0.72
                tg[1].scaleY = 0.72
                tg[1].eyeScale = 0.72
                tg[1].tiltDegrees = -6.0

                tg[2].x = 136.0
                tg[2].y = 131.0 + sag + sin(t * 1.7 + 1.2) * 1.1
                tg[2].scaleX = 0.72
                tg[2].scaleY = 0.72
                tg[2].eyeScale = 0.72
                tg[2].tiltDegrees = 6.0

            case .bubble:
                let bob1 = sin(t * 2.4) * 2.8
                let bob2 = sin(t * 2.4 - 0.8) * 4.0

                tg[0].x = 74.0
                tg[0].y = 124.0 + sag + sin(t * 2.4) * 1.1
                tg[0].scaleX = 1.12
                tg[0].scaleY = 1.12
                tg[0].eyeScale = 1.12
                tg[0].tiltDegrees = -4.0
                tg[0].eyeOffsetX = 5.8
                tg[0].eyeOffsetY = -6.2

                tg[1].x = 114.0
                tg[1].y = 90.0 + sag + bob1
                tg[1].scaleX = 0.30
                tg[1].scaleY = 0.30
                tg[1].eyeScale = 0.30

                tg[2].x = 143.0
                tg[2].y = 60.0 + sag + bob2
                tg[2].scaleX = 0.64 + sin(t * 2.4 - 0.8) * 0.02
                tg[2].scaleY = 0.63 - sin(t * 2.4 - 0.8) * 0.02
                tg[2].eyeScale = 0.64
            }

        case .social:
            let turnDur = 1.60
            let speaker = ((Int(floor(t / turnDur)) % 3) + 3) % 3
            let rawLocalP = t.truncatingRemainder(dividingBy: turnDur) / turnDur
            let localP = rawLocalP < 0 ? rawLocalP + 1.0 : rawLocalP

            let coords0 = MorphMascotPoint(x: 100.0, y: 79.0 + sag)
            let coords1 = MorphMascotPoint(x: 58.0, y: 124.0 + sag)
            let coords2 = MorphMascotPoint(x: 142.0, y: 124.0 + sag)
            func coord(_ idx: Int) -> MorphMascotPoint {
                switch idx {
                case 0: return coords0
                case 1: return coords1
                default: return coords2
                }
            }

            for i in 0..<3 {
                let isSpeaker = i == speaker
                let bounce: Double
                if isSpeaker {
                    bounce = abs(sin(localP * Double.pi * 2.0)) * 6.5
                } else if localP > 0.45 && localP < 0.85 {
                    bounce = sin(((localP - 0.45) / 0.4) * Double.pi) * 2.8
                } else {
                    bounce = 0.0
                }

                let myCoord = coord(i)
                tg[i].x = myCoord.x
                tg[i].y = myCoord.y + (isSpeaker ? -bounce : bounce * 0.8)
                tg[i].scaleX = 0.88 + (isSpeaker ? -bounce * 0.004 : 0.0)
                tg[i].scaleY = 0.88 + (isSpeaker ? bounce * 0.005 : 0.0)
                tg[i].eyeScale = 0.88
                tg[i].tiltDegrees = isSpeaker ? sin(localP * Double.pi * 4.0) * 5.8 : 0.0
                tg[i].eyeOpacity = 1.0
                tg[i].eyeHeightScale = eyeBaseH * (isSpeaker ? 1.03 : 0.97)

                let targetIdx = isSpeaker ? (speaker + (localP < 0.5 ? 1 : 2)) % 3 : speaker
                let dstCoord = coord(targetIdx)
                let dx = dstCoord.x - myCoord.x
                let dy = dstCoord.y - myCoord.y
                let len = max(1.0, hypot(dx, dy))
                tg[i].eyeOffsetX = (dx / len) * (isSpeaker ? 4.4 : 6.0)
                tg[i].eyeOffsetY = (dy / len) * (isSpeaker ? 3.2 : 4.8)
            }

        case .coding:
            // Two steps per stride. The feet sweep back on contact and tuck up on the return.
            let stride = t * (2.0 * .pi / 0.58)
            let reach = cos(stride)
            let lift = sin(stride)
            let flight = cos(2.0 * stride)

            tg[0].x = 111.0 + flight * 2.0
            tg[0].y = 74.0 + sag - flight * 5.0
            tg[0].scaleX = 1.26 - flight * 0.035
            tg[0].scaleY = 1.26 + flight * 0.035
            tg[0].eyeScale = 1.26
            tg[0].tiltDegrees = 9.0 - flight * 3.0
            tg[0].eyeOffsetX = 6.5
            tg[0].eyeOffsetY = 1.5

            for index in 1...2 {
                let side = index == 1 ? -1.0 : 1.0
                tg[index].x = 91.0 + side * reach * 36.0
                tg[index].y = 142.0 + sag + side * lift * 14.0 + side * reach * 6.0
                tg[index].scaleX = 0.45
                tg[index].scaleY = 0.40
                tg[index].eyeScale = 0.43
                tg[index].tiltDegrees = -side * reach * 20.0
            }

            // The menu bar and widget use the separate dotted template, not the animated pose.
            let rotationDeg = (t * 60.0).truncatingRemainder(dividingBy: 360.0)
            ring = MorphMascotRingTarget(
                blend: 1.0,
                rotationDegrees: rotationDeg < 0 ? rotationDeg + 360.0 : rotationDeg
            )

        case .waiting:
            // Inquisitive head tilt with both hands tucked neatly below, gently tapping in turn while waiting.
            let sway = sin(t * 2.2)
            let tapL = max(0.0, sin(t * 4.4))
            let tapR = max(0.0, sin(t * 4.4 + Double.pi))

            tg[0].x = 100.0 + sway * 1.4
            tg[0].y = 92.0 + sag + sin(t * 2.2 - 0.4) * 1.5
            tg[0].scaleX = 1.18
            tg[0].scaleY = 1.18
            tg[0].eyeScale = 1.18
            tg[0].tiltDegrees = -10.5 + sway * 2.6
            tg[0].eyeOffsetX = 3.2 + sway * 1.6
            tg[0].eyeOffsetY = -2.8 + sin(t * 1.4) * 0.8
            tg[0].eyeHeightScale = eyeBaseH * 1.06

            tg[1].x = 64.0
            tg[1].y = 135.0 + sag - tapL * 4.5
            tg[1].scaleX = 0.56
            tg[1].scaleY = 0.54 + tapL * 0.03
            tg[1].eyeScale = 0.56
            tg[1].tiltDegrees = -12.0 - tapL * 6.0

            tg[2].x = 136.0
            tg[2].y = 135.0 + sag - tapR * 4.5
            tg[2].scaleX = 0.56
            tg[2].scaleY = 0.54 + tapR * 0.03
            tg[2].eyeScale = 0.56
            tg[2].tiltDegrees = 12.0 + tapR * 6.0

        case .success:
            // Joyful celebratory hop with raised side blobs and smiling crescent eyes.
            let period = 1.65
            let rawP = t.truncatingRemainder(dividingBy: period) / period
            let p = rawP < 0 ? rawP + 1.0 : rawP
            let hop = p < 0.46 ? sin((p / 0.46) * Double.pi) : 0.0
            let settle = (p >= 0.46 && p < 0.66) ? sin(((p - 0.46) / 0.20) * Double.pi) : 0.0

            tg[0].x = 100.0
            tg[0].y = 102.0 + sag - hop * 16.0 + settle * 4.5
            tg[0].scaleX = 1.14 - hop * 0.05 + settle * 0.06
            tg[0].scaleY = 1.14 + hop * 0.06 - settle * 0.05
            tg[0].eyeScale = 1.14
            tg[0].tiltDegrees = hop * sin((p / 0.46) * Double.pi * 2.0) * 3.0
            tg[0].eyeOffsetX = 0.0
            tg[0].eyeOffsetY = -1.6 - hop * 2.0
            tg[0].eyeHeightScale = eyeBaseH * 0.95
            tg[0].eyeMood = 1.0

            tg[1].x = 52.0 - hop * 4.0
            tg[1].y = 114.0 + sag - hop * 34.0 + settle * 3.5
            tg[1].scaleX = 0.62
            tg[1].scaleY = 0.62
            tg[1].eyeScale = 0.62
            tg[1].tiltDegrees = -14.0 - hop * 18.0

            tg[2].x = 148.0 + hop * 4.0
            tg[2].y = 114.0 + sag - hop * 34.0 + settle * 3.5
            tg[2].scaleX = 0.62
            tg[2].scaleY = 0.62
            tg[2].eyeScale = 0.62
            tg[2].tiltDegrees = 14.0 + hop * 18.0

        case .error:
            // Brief Notion-style scatter + horizontal head shake with squinted eyes, then steady recovery.
            let period = 1.90
            let rawP = t.truncatingRemainder(dividingBy: period) / period
            let p = rawP < 0 ? rawP + 1.0 : rawP
            let active = p < 0.42
            let phase = active ? (p / 0.42) : 1.0
            let decay = active ? (1.0 - phase) : 0.0
            let shake = active ? sin(phase * Double.pi * 4.0) * decay : 0.0
            let burst = active ? sin(phase * Double.pi) : 0.0
            let restBreath = active ? 0.0 : sin((p - 0.42) * Double.pi * 2.0) * 1.1

            tg[0].x = 100.0 + shake * 7.5
            tg[0].y = 95.0 + sag + burst * 4.5 + restBreath
            tg[0].scaleX = 1.12 + burst * 0.04
            tg[0].scaleY = 1.08 - burst * 0.05
            tg[0].eyeScale = 1.10
            tg[0].tiltDegrees = shake * 9.5
            tg[0].eyeOffsetX = shake * 2.8
            tg[0].eyeOffsetY = 1.8
            tg[0].eyeHeightScale = eyeBaseH * 0.64
            tg[0].eyeMood = -1.0

            tg[1].x = 56.0 - burst * 12.0 + shake * 2.5
            tg[1].y = 126.0 + sag + burst * 8.0 + restBreath * 0.6
            tg[1].scaleX = 0.68
            tg[1].scaleY = 0.68
            tg[1].eyeScale = 0.68
            tg[1].tiltDegrees = -14.0 - burst * 18.0

            tg[2].x = 144.0 + burst * 12.0 + shake * 2.5
            tg[2].y = 126.0 + sag + burst * 8.0 + restBreath * 0.6
            tg[2].scaleX = 0.68
            tg[2].scaleY = 0.68
            tg[2].eyeScale = 0.68
            tg[2].tiltDegrees = 14.0 + burst * 18.0
        }

        tg.pen = pen
        tg.paper = paper
        tg.ring = ring
        return tg
    }
}
