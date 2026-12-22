import MorphCore
import SwiftUI

/// Non-observable pointer gaze store so 120Hz hover movement updates mascot gaze without re-evaluating SwiftUI `body`.
@MainActor
public final class MorphMascotGazeController {
    public private(set) var gaze: CGPoint?

    public init() {}

    public func update(_ next: CGPoint?) {
        gaze = next
    }
}

/// Native SwiftUI 10-state morphing Morph AI mascot (`Default`, `Working`, `Writing`, `Searching`, `Thinking`, `Social`, `Coding`, `Waiting`, `Done`, `Error`).
/// Renders Apple G2 Superellipse rounded-diamond blobs with spring-physics transitions, an independent 3D gaze eye rig,
/// translucent behind-hand writing implements (`0.62`), a 7-stop gradient searching paper, and a running coding pose.
public struct MorphMascotView: View {
    public var state: MorphMascotState
    public var size: CGFloat
    public var thinkingStyle: MorphMascotThinkingStyle
    public var penStyle: MorphMascotPenStyle
    public var showPaper: Bool
    public var curveStyle: MorphMascotCurveStyle
    public var springPreset: MorphMascotSpringPreset
    public var usageLevel: MorphMascotUsageLevel
    public var tightCrop: Bool
    public var blobColor: Color
    public var eyeColor: Color
    public var tracksPointer: Bool
    public var externalGaze: CGPoint?
    public var gazeController: MorphMascotGazeController?
    public var blinkNonce: Int
    public var isPaused: Bool
    public var animateWhenIdle: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.morphWindowVisibility) private var windowVisibility
    @Environment(\.morphTabPaneVisibility) private var tabPaneVisibility
    @Environment(\.morphMacCodeMediaVisibility) private var codeMediaVisibility
    @State private var simulator = MorphMascotSimulator()
    @State private var isPointerHovering = false
    @State private var localBlinkNonce = 0
    @State private var isWakingIdle = false
    @State private var wakeTask: Task<Void, Never>?

    public init(
        state: MorphMascotState = .idle,
        size: CGFloat = 64,
        thinkingStyle: MorphMascotThinkingStyle = .orbit,
        penStyle: MorphMascotPenStyle = .quill,
        showPaper: Bool = true,
        curveStyle: MorphMascotCurveStyle = .soft,
        springPreset: MorphMascotSpringPreset = .snappy,
        usageLevel: MorphMascotUsageLevel = .low,
        tightCrop: Bool = true,
        blobColor: Color = AnymorphColor.fgPrimary,
        eyeColor: Color = AnymorphColor.fgInverse,
        tracksPointer: Bool = false,
        externalGaze: CGPoint? = nil,
        gazeController: MorphMascotGazeController? = nil,
        blinkNonce: Int = 0,
        isPaused: Bool = false,
        animateWhenIdle: Bool = false
    ) {
        self.state = state
        self.size = size
        self.thinkingStyle = thinkingStyle
        self.penStyle = penStyle
        self.showPaper = showPaper
        self.curveStyle = curveStyle
        self.springPreset = springPreset
        self.usageLevel = usageLevel
        self.tightCrop = tightCrop
        self.blobColor = blobColor
        self.eyeColor = eyeColor
        self.tracksPointer = tracksPointer
        self.externalGaze = externalGaze
        self.gazeController = gazeController
        self.blinkNonce = blinkNonce
        self.isPaused = isPaused
        self.animateWhenIdle = animateWhenIdle
    }

    private var isPointerActive: Bool {
        externalGaze != nil || (tracksPointer && isPointerHovering)
    }

    private var totalBlinkNonce: Int {
        blinkNonce + localBlinkNonce
    }

    private func resolvedLiveGaze() -> CGPoint? {
        externalGaze ?? gazeController?.gaze ?? (tracksPointer ? simulator.localPointerGaze : nil)
    }

    private func scheduleIdleWake(duration: TimeInterval) {
        wakeTask?.cancel()
        isWakingIdle = true
        let waitNs = UInt64(max(0.1, duration) * 1_000_000_000)
        wakeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled else { return }
            isWakingIdle = false
            wakeTask = nil
        }
    }

    @ViewBuilder
    private func mascotCanvas(timestamp: TimeInterval, isTimelineRunning: Bool) -> some View {
        Canvas { context, canvasSize in
            let liveGaze = resolvedLiveGaze()
            let config = MorphMascotRenderConfig(
                state: state,
                thinkingStyle: thinkingStyle,
                penStyle: penStyle,
                showPaper: showPaper,
                curveStyle: curveStyle,
                springPreset: springPreset,
                usageLevel: usageLevel,
                gazeX: Double(liveGaze?.x ?? 0),
                gazeY: Double(liveGaze?.y ?? 0),
                pointerActive: liveGaze != nil,
                reduceMotion: reduceMotion
            )
            let snapshot = simulator.advance(
                to: timestamp,
                config: config,
                blinkNonce: totalBlinkNonce,
                isTimelineRunning: isTimelineRunning
            )
            MorphMascotRenderer.draw(
                in: &context,
                canvasSize: canvasSize,
                displaySize: size,
                snapshot: snapshot,
                config: config,
                tightCrop: tightCrop,
                blobColor: blobColor,
                eyeColor: eyeColor
            )
        }
    }

    public var body: some View {
        let shouldRunTimeline = MorphMascotRenderPolicy.shouldRunTimeline(
            state: state,
            reduceMotion: reduceMotion,
            isPaused: isPaused,
            isAppBackground: scenePhase == .background,
            isWindowVisible: windowVisibility?.isVisible ?? true,
            isPaneVisible: tabPaneVisibility?.isVisible ?? true,
            isMediaVisible: codeMediaVisibility?.isVisible ?? true,
            animateWhenIdle: animateWhenIdle,
            pointerActive: isPointerActive,
            isWakingIdle: isWakingIdle
        )
        let frameInterval = MorphMascotRenderPolicy.preferredFrameInterval(displaySize: Double(size))

        Group {
            if shouldRunTimeline {
                TimelineView(.animation(minimumInterval: frameInterval, paused: false)) { timeline in
                    mascotCanvas(
                        timestamp: timeline.date.timeIntervalSinceReferenceDate,
                        isTimelineRunning: true
                    )
                }
            } else {
                mascotCanvas(timestamp: 0, isTimelineRunning: false)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .modifier(MorphMascotPointerModifier(
            enabled: tracksPointer,
            size: size,
            simulator: simulator,
            isHovering: $isPointerHovering
        ))
        .onTapGesture {
            if tracksPointer {
                localBlinkNonce += 1
            }
        }
        .onChange(of: state) { oldState, newState in
            if oldState != .idle && newState == .idle && !animateWhenIdle {
                scheduleIdleWake(duration: 0.75)
            }
        }
        .onChange(of: isPointerActive) { wasActive, nowActive in
            if wasActive && !nowActive && state == .idle && !animateWhenIdle {
                scheduleIdleWake(duration: 0.65)
            }
        }
        .onChange(of: totalBlinkNonce) { _, _ in
            if state == .idle && !animateWhenIdle {
                scheduleIdleWake(duration: 0.28)
            }
        }
        .onDisappear {
            wakeTask?.cancel()
            wakeTask = nil
            isWakingIdle = false
            simulator.localPointerGaze = nil
            isPointerHovering = false
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Morph \(state.displayName)")
    }
}

private struct MorphMascotPointerModifier: ViewModifier {
    let enabled: Bool
    let size: CGFloat
    let simulator: MorphMascotSimulator
    @Binding var isHovering: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let denom = max(1, size)
                    let nx = max(-1, min(1, (location.x / denom - 0.5) * 2))
                    let ny = max(-1, min(1, (location.y / denom - 0.5) * 2))
                    simulator.localPointerGaze = CGPoint(x: nx, y: ny)
                    if !isHovering {
                        isHovering = true
                    }
                case .ended:
                    simulator.localPointerGaze = nil
                    if isHovering {
                        isHovering = false
                    }
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Simulation Engine

private struct MorphMascotRenderConfig {
    let state: MorphMascotState
    let thinkingStyle: MorphMascotThinkingStyle
    let penStyle: MorphMascotPenStyle
    let showPaper: Bool
    let curveStyle: MorphMascotCurveStyle
    let springPreset: MorphMascotSpringPreset
    let usageLevel: MorphMascotUsageLevel
    let gazeX: Double
    let gazeY: Double
    let pointerActive: Bool
    let reduceMotion: Bool
}

private struct MorphMascotBlobState {
    var x: Double
    var vx: Double = 0
    var y: Double
    var vy: Double = 0
    var sx: Double = 1
    var vsx: Double = 0
    var sy: Double = 1
    var vsy: Double = 0
    var tilt: Double = 0
    var vtilt: Double = 0
    var ex: Double
    var vex: Double = 0
    var ey: Double
    var vey: Double = 0
    var eyeS: Double = 1
    var veyeS: Double = 0
    var eyeTilt: Double = 0
    var veyeTilt: Double = 0
    var eyeX: Double = 0
    var veyeX: Double = 0
    var eyeY: Double = 0
    var veyeY: Double = 0
    var eyeH: Double = 1
    var veyeH: Double = 0
    var eyeOp: Double = 0
    var veyeOp: Double = 0
    var eyeMood: Double = 0
    var veyeMood: Double = 0

    init(point: MorphMascotPoint, eyeOpacity: Double = 0) {
        self.x = point.x
        self.y = point.y
        self.ex = point.x
        self.ey = point.y + MorphMascotKinematics.eyeBaseOffsetY
        self.eyeOp = eyeOpacity
    }
}

private struct MorphMascotPenState {
    var op: Double = 0
    var vop: Double = 0
    var x: Double = 136
    var vx: Double = 0
    var y: Double = 115
    var vy: Double = 0
    var rot: Double = 28
    var vrot: Double = 0
}

private struct MorphMascotSnapshot {
    var blob0: MorphMascotBlobState
    var blob1: MorphMascotBlobState
    var blob2: MorphMascotBlobState
    let pen: MorphMascotPenState
    let paper: MorphMascotPaperTarget
    let blinkValue: Double

    func blob(at index: Int) -> MorphMascotBlobState {
        switch index {
        case 0: return blob0
        case 1: return blob1
        default: return blob2
        }
    }
}

@MainActor
private final class MorphMascotSimulator {
    var localPointerGaze: CGPoint?
    private var blob0 = MorphMascotBlobState(point: MorphMascotKinematics.defaultHead, eyeOpacity: 1)
    private var blob1 = MorphMascotBlobState(point: MorphMascotKinematics.defaultLeft, eyeOpacity: 0)
    private var blob2 = MorphMascotBlobState(point: MorphMascotKinematics.defaultRight, eyeOpacity: 0)
    private var pen = MorphMascotPenState()
    private var lastPaper = MorphMascotPaperTarget()
    private var simTime: Double = 0
    private var didInitialize: Bool = false
    private var lastRenderedState: MorphMascotState?
    private var lastTimestamp: TimeInterval?
    private var blinkValue: Double = 1.0
    private var blinkPhase: Double = -1.0
    private var nextBlinkAt: Double = 2.8
    private var lastBlinkNonce: Int = 0

    private static func makeSnappedBlob(from dst: MorphMascotBlobTarget) -> MorphMascotBlobState {
        var b = MorphMascotBlobState(point: MorphMascotPoint(x: dst.x, y: dst.y), eyeOpacity: dst.eyeOpacity)
        b.sx = dst.scaleX
        b.sy = dst.scaleY
        b.tilt = dst.tiltDegrees
        b.eyeS = dst.eyeScale
        b.eyeTilt = dst.tiltDegrees * 0.85
        b.eyeX = dst.eyeOffsetX
        b.eyeY = dst.eyeOffsetY
        b.eyeH = dst.eyeHeightScale
        b.eyeMood = dst.eyeMood
        let rad = b.eyeTilt * Double.pi / 180.0
        let lx = b.eyeX * b.eyeS
        let ly = (MorphMascotKinematics.eyeBaseOffsetY + b.eyeY) * b.eyeS
        b.ex = b.x + (lx * cos(rad) - ly * sin(rad))
        b.ey = b.y + (lx * sin(rad) + ly * cos(rad))
        return b
    }

    private func snapToStaticPose(config: MorphMascotRenderConfig) -> MorphMascotSnapshot {
        let sampleTime = config.state.reduceMotionSampleTime
        let t = MorphMascotKinematics.inlineTargets(
            state: config.state,
            time: sampleTime,
            thinkingStyle: config.thinkingStyle,
            penStyle: config.penStyle,
            showPaper: config.showPaper,
            usage: config.usageLevel,
            gazeX: config.gazeX,
            gazeY: config.gazeY,
            pointerActive: config.pointerActive
        )
        blob0 = Self.makeSnappedBlob(from: t.blob0)
        blob1 = Self.makeSnappedBlob(from: t.blob1)
        blob2 = Self.makeSnappedBlob(from: t.blob2)
        pen = MorphMascotPenState(op: t.pen.opacity, x: t.pen.x, y: t.pen.y, rot: t.pen.rotationDegrees)
        lastPaper = t.paper
        simTime = sampleTime
        blinkValue = 1.0
        blinkPhase = -1.0
        didInitialize = true
        lastRenderedState = config.state
        lastTimestamp = nil
        return MorphMascotSnapshot(
            blob0: blob0,
            blob1: blob1,
            blob2: blob2,
            pen: pen,
            paper: lastPaper,
            blinkValue: 1.0
        )
    }

    private static func stepBlob(
        _ b: inout MorphMascotBlobState,
        toward dst: MorphMascotBlobTarget,
        bodyStiff: Double,
        bodyDamp: Double,
        eyePosStiff: Double,
        eyePosDamp: Double,
        dt: Double
    ) {
        (b.x, b.vx) = MorphMascotKinematics.stepSpring(value: b.x, velocity: b.vx, target: dst.x, stiffness: bodyStiff, damping: bodyDamp, dt: dt)
        (b.y, b.vy) = MorphMascotKinematics.stepSpring(value: b.y, velocity: b.vy, target: dst.y, stiffness: bodyStiff, damping: bodyDamp, dt: dt)
        (b.sx, b.vsx) = MorphMascotKinematics.stepSpring(value: b.sx, velocity: b.vsx, target: dst.scaleX, stiffness: bodyStiff, damping: bodyDamp, dt: dt)
        (b.sy, b.vsy) = MorphMascotKinematics.stepSpring(value: b.sy, velocity: b.vsy, target: dst.scaleY, stiffness: bodyStiff, damping: bodyDamp, dt: dt)
        (b.tilt, b.vtilt) = MorphMascotKinematics.stepSpring(value: b.tilt, velocity: b.vtilt, target: dst.tiltDegrees, stiffness: bodyStiff, damping: bodyDamp, dt: dt)

        (b.eyeX, b.veyeX) = MorphMascotKinematics.stepSpring(value: b.eyeX, velocity: b.veyeX, target: dst.eyeOffsetX, stiffness: 270, damping: 20, dt: dt)
        (b.eyeY, b.veyeY) = MorphMascotKinematics.stepSpring(value: b.eyeY, velocity: b.veyeY, target: dst.eyeOffsetY, stiffness: 270, damping: 20, dt: dt)
        (b.eyeS, b.veyeS) = MorphMascotKinematics.stepSpring(value: b.eyeS, velocity: b.veyeS, target: dst.eyeScale, stiffness: bodyStiff, damping: bodyDamp, dt: dt)
        (b.eyeTilt, b.veyeTilt) = MorphMascotKinematics.stepSpring(value: b.eyeTilt, velocity: b.veyeTilt, target: dst.tiltDegrees * 0.85, stiffness: 175, damping: 16, dt: dt)
        (b.eyeH, b.veyeH) = MorphMascotKinematics.stepSpring(value: b.eyeH, velocity: b.veyeH, target: dst.eyeHeightScale, stiffness: 240, damping: 20, dt: dt)
        (b.eyeOp, b.veyeOp) = MorphMascotKinematics.stepSpring(value: b.eyeOp, velocity: b.veyeOp, target: dst.eyeOpacity, stiffness: 220, damping: 22, dt: dt)
        (b.eyeMood, b.veyeMood) = MorphMascotKinematics.stepSpring(value: b.eyeMood, velocity: b.veyeMood, target: dst.eyeMood, stiffness: 260, damping: 20, dt: dt)

        let rad = b.eyeTilt * Double.pi / 180.0
        let cosR = cos(rad)
        let sinR = sin(rad)
        let localX = b.eyeX * b.eyeS
        let localY = (MorphMascotKinematics.eyeBaseOffsetY + b.eyeY) * b.eyeS
        let targetEX = b.x + (localX * cosR - localY * sinR)
        let targetEY = b.y + (localX * sinR + localY * cosR)

        (b.ex, b.vex) = MorphMascotKinematics.stepSpring(value: b.ex, velocity: b.vex, target: targetEX, stiffness: eyePosStiff, damping: eyePosDamp, dt: dt)
        (b.ey, b.vey) = MorphMascotKinematics.stepSpring(value: b.ey, velocity: b.vey, target: targetEY, stiffness: eyePosStiff, damping: eyePosDamp, dt: dt)
    }

    func advance(
        to timestamp: TimeInterval,
        config: MorphMascotRenderConfig,
        blinkNonce: Int,
        isTimelineRunning: Bool
    ) -> MorphMascotSnapshot {
        if config.reduceMotion || !didInitialize {
            return snapToStaticPose(config: config)
        }

        if !isTimelineRunning {
            lastTimestamp = nil
            if lastRenderedState != config.state || config.state == .idle {
                return snapToStaticPose(config: config)
            }
            return MorphMascotSnapshot(
                blob0: blob0,
                blob1: blob1,
                blob2: blob2,
                pen: pen,
                paper: lastPaper,
                blinkValue: blinkValue
            )
        }

        if blinkNonce != lastBlinkNonce {
            lastBlinkNonce = blinkNonce
            if blinkPhase < 0 {
                blinkPhase = 0
            }
        }

        let rawDt: Double
        if let lastTimestamp {
            rawDt = min(0.05, max(0.0, timestamp - lastTimestamp))
        } else {
            rawDt = 1.0 / 30.0
        }
        lastTimestamp = timestamp
        lastRenderedState = config.state

        if rawDt > 0 {
            let scaledDt = rawDt * config.usageLevel.speedMultiplier
            simTime += scaledDt

            if blinkPhase >= 0 {
                blinkPhase += rawDt / 0.15
                if blinkPhase >= 1.0 {
                    blinkPhase = -1.0
                    blinkValue = 1.0
                    let jitter = abs(sin(simTime * 1.73)) * 2.4
                    nextBlinkAt = simTime + 2.8 + jitter
                } else {
                    blinkValue = 1.0 - sin(blinkPhase * Double.pi) * 0.93
                }
            } else if simTime >= nextBlinkAt {
                blinkPhase = 0
            }

            let isSearching = config.state == .searching
            let isRunning = config.state == .coding
            let fastGaze = config.state == .working || isRunning

            let bodyStiff: Double
            let bodyDamp: Double
            if isRunning {
                // Keep the feet apart at mid-stride even at the compact 24 Hz cadence.
                bodyStiff = 640.0
                bodyDamp = 20.0
            } else if isSearching {
                bodyStiff = 340.0
                bodyDamp = 19.0
            } else {
                bodyStiff = config.springPreset.bodyStiffness
                bodyDamp = config.springPreset.bodyDamping
            }

            let eyePosStiff = fastGaze ? 920.0 : (isSearching ? 360.0 : 230.0)
            let eyePosDamp = fastGaze ? 50.0 : (isSearching ? 21.0 : 18.0)

            let targets = MorphMascotKinematics.inlineTargets(
                state: config.state,
                time: simTime,
                thinkingStyle: config.thinkingStyle,
                penStyle: config.penStyle,
                showPaper: config.showPaper,
                usage: config.usageLevel,
                gazeX: config.gazeX,
                gazeY: config.gazeY,
                pointerActive: config.pointerActive
            )

            Self.stepBlob(&blob0, toward: targets.blob0, bodyStiff: bodyStiff, bodyDamp: bodyDamp, eyePosStiff: eyePosStiff, eyePosDamp: eyePosDamp, dt: rawDt)
            Self.stepBlob(&blob1, toward: targets.blob1, bodyStiff: bodyStiff, bodyDamp: bodyDamp, eyePosStiff: eyePosStiff, eyePosDamp: eyePosDamp, dt: rawDt)
            Self.stepBlob(&blob2, toward: targets.blob2, bodyStiff: bodyStiff, bodyDamp: bodyDamp, eyePosStiff: eyePosStiff, eyePosDamp: eyePosDamp, dt: rawDt)

            (pen.op, pen.vop) = MorphMascotKinematics.stepSpring(value: pen.op, velocity: pen.vop, target: targets.pen.opacity, stiffness: 210, damping: 20, dt: rawDt)
            (pen.x, pen.vx) = MorphMascotKinematics.stepSpring(value: pen.x, velocity: pen.vx, target: targets.pen.x, stiffness: 320, damping: 22, dt: rawDt)
            (pen.y, pen.vy) = MorphMascotKinematics.stepSpring(value: pen.y, velocity: pen.vy, target: targets.pen.y, stiffness: 320, damping: 22, dt: rawDt)
            (pen.rot, pen.vrot) = MorphMascotKinematics.stepSpring(value: pen.rot, velocity: pen.vrot, target: targets.pen.rotationDegrees, stiffness: 240, damping: 20, dt: rawDt)

            lastPaper = targets.paper
        }

        return MorphMascotSnapshot(
            blob0: blob0,
            blob1: blob1,
            blob2: blob2,
            pen: pen,
            paper: lastPaper,
            blinkValue: blinkValue
        )
    }
}

// MARK: - Canvas Renderer

private enum MorphMascotRenderer {
    private static let softDiamondPath = buildSquirclePath(halfSize: 27.9, exponent: 2.30, steps: 64)
    private static let softDiamondCompactPath = buildSquirclePath(halfSize: 27.9, exponent: 2.30, steps: 24)
    private static let rounderDiamondPath = buildSquirclePath(halfSize: 28.4, exponent: 2.16, steps: 64)
    private static let rounderDiamondCompactPath = buildSquirclePath(halfSize: 28.4, exponent: 2.16, steps: 24)
    private static let originalDiamondPath = buildOriginalArcPath(halfSize: 27.3, rxRatio: 0.42)
    private static let quillCombinedPath: Path = {
        var combined = buildQuillPlumePath()
        combined.addPath(buildTrianglePath(halfWidth: 3.5, topY: 13.0, tipY: 25.5))
        return combined
    }()
    private static let pencilCompactPath = buildPencilPath(width: 9.6)
    private static let pencilRegularPath = buildPencilPath(width: 8.4)
    private static let heldPaperPath = buildHeldPaperPath()
    private static let tossPaperPath = Path(roundedRect: CGRect(x: -15, y: -13, width: 30, height: 26), cornerRadius: 5)

    private static func blobPath(for style: MorphMascotCurveStyle, displaySize: CGFloat) -> Path {
        let compact = MorphMascotRenderPolicy.blobVertexSteps(displaySize: Double(displaySize)) <= 24
        switch style {
        case .soft: return compact ? softDiamondCompactPath : softDiamondPath
        case .rounder: return compact ? rounderDiamondCompactPath : rounderDiamondPath
        case .original: return originalDiamondPath
        }
    }

    private static func buildSquirclePath(halfSize: Double, exponent: Double, steps: Int) -> Path {
        let points = MorphMascotKinematics.squircleDiamondPoints(halfSize: halfSize, exponent: exponent, steps: steps)
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: first.x, y: first.y))
        for p in points.dropFirst() {
            path.addLine(to: CGPoint(x: p.x, y: p.y))
        }
        path.closeSubpath()
        return path
    }

    /// Single non-overlapping pencil silhouette (rounded top cap + shaft + tapered tip) so `.pencil` renders
    /// without an offscreen `drawLayer` or per-frame `Path` allocations.
    private static func buildPencilPath(width: CGFloat) -> Path {
        let r = width * 0.5
        let topArcCenterY: CGFloat = -34.0 + r
        let shoulderY: CGFloat = 13.5
        let tipY: CGFloat = 26.5
        var p = Path()
        p.addArc(
            center: CGPoint(x: 0, y: topArcCenterY),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(0),
            clockwise: false
        )
        p.addLine(to: CGPoint(x: r, y: shoulderY))
        p.addLine(to: CGPoint(x: 0, y: tipY))
        p.addLine(to: CGPoint(x: -r, y: shoulderY))
        p.closeSubpath()
        return p
    }

    private static func buildOriginalArcPath(halfSize: Double, rxRatio: Double) -> Path {
        let side = halfSize * 2.0
        let radius = side * rxRatio
        let rect = CGRect(x: -halfSize, y: -halfSize, width: side, height: side)
        let rounded = Path(roundedRect: rect, cornerRadius: radius, style: .circular)
        return rounded.applying(CGAffineTransform(rotationAngle: .pi / 4.0))
    }

    private static func buildQuillPlumePath() -> Path {
        var p = Path()
        p.move(to: CGPoint(x: -2.2, y: -5.0))
        p.addCurve(
            to: CGPoint(x: 4.5, y: -40.0),
            control1: CGPoint(x: -9.2, y: -14.0),
            control2: CGPoint(x: -8.2, y: -29.0)
        )
        p.addCurve(
            to: CGPoint(x: 8.4, y: -24.0),
            control1: CGPoint(x: 10.6, y: -34.0),
            control2: CGPoint(x: 10.8, y: -28.0)
        )
        p.addLine(to: CGPoint(x: 4.0, y: -21.5))
        p.addLine(to: CGPoint(x: 7.8, y: -20.4))
        p.addCurve(
            to: CGPoint(x: 2.2, y: -5.0),
            control1: CGPoint(x: 7.4, y: -14.0),
            control2: CGPoint(x: 4.8, y: -9.0)
        )
        p.closeSubpath()
        return p
    }

    private static func buildTrianglePath(halfWidth: CGFloat, topY: CGFloat, tipY: CGFloat) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: -halfWidth, y: topY))
        p.addLine(to: CGPoint(x: 0, y: tipY))
        p.addLine(to: CGPoint(x: halfWidth, y: topY))
        p.closeSubpath()
        return p
    }

    private static func buildHeldPaperPath() -> Path {
        var p = Path()
        p.move(to: CGPoint(x: -23, y: 21))
        p.addLine(to: CGPoint(x: -23, y: -9))
        p.addQuadCurve(to: CGPoint(x: -15, y: -17), control: CGPoint(x: -23, y: -17))
        p.addLine(to: CGPoint(x: 15, y: -17))
        p.addQuadCurve(to: CGPoint(x: 23, y: -9), control: CGPoint(x: 23, y: -17))
        p.addLine(to: CGPoint(x: 23, y: 21))
        p.closeSubpath()
        return p
    }

    static func draw(
        in context: inout GraphicsContext,
        canvasSize: CGSize,
        displaySize: CGFloat,
        snapshot: MorphMascotSnapshot,
        config: MorphMascotRenderConfig,
        tightCrop: Bool,
        blobColor: Color,
        eyeColor: Color
    ) {
        let side = min(canvasSize.width, canvasSize.height)
        guard side > 0 else { return }

        if tightCrop {
            context.clip(to: Path(CGRect(origin: .zero, size: canvasSize)))
        }

        let vbOrigin: CGFloat = tightCrop ? CGFloat(MorphMascotKinematics.tightCropOrigin) : 0
        let vbSize: CGFloat = tightCrop ? CGFloat(MorphMascotKinematics.tightCropSize) : CGFloat(MorphMascotKinematics.canvasSize)
        let scale = side / vbSize
        let dx = (canvasSize.width - side) * 0.5 - vbOrigin * scale
        let dy = (canvasSize.height - side) * 0.5 - vbOrigin * scale

        context.translateBy(x: dx, y: dy)
        context.scaleBy(x: scale, y: scale)

        // 1. Back layer: tossed blank paper flying behind shoulder (single fill — no offscreen drawLayer needed)
        let paper = snapshot.paper
        if paper.tossOpacity > 0.01 {
            var layer = context
            layer.opacity = paper.tossOpacity
            layer.translateBy(x: paper.tossX, y: paper.tossY)
            layer.rotate(by: .degrees(paper.tossRotationDegrees))
            layer.scaleBy(x: paper.tossScale, y: paper.tossScale)
            layer.fill(tossPaperPath, with: .color(blobColor))
        }

        // 2. Back layer: translucent writing implement (0.62) held behind right hand
        let clampedPenOp = max(0.0, min(1.0, snapshot.pen.op))
        if clampedPenOp > 0.01 && config.penStyle != .none {
            let penOpacity = clampedPenOp * MorphMascotKinematics.penMaxOpacity
            let penScale = 0.80 + clampedPenOp * 0.25
            switch config.penStyle {
            case .quill:
                var layer = context
                layer.opacity = penOpacity
                layer.translateBy(x: snapshot.pen.x, y: snapshot.pen.y)
                layer.rotate(by: .degrees(snapshot.pen.rot))
                layer.scaleBy(x: penScale, y: penScale)
                layer.fill(quillCombinedPath, with: .color(blobColor))
            case .pencil:
                var layer = context
                layer.opacity = penOpacity
                layer.translateBy(x: snapshot.pen.x, y: snapshot.pen.y)
                layer.rotate(by: .degrees(snapshot.pen.rot))
                layer.scaleBy(x: penScale, y: penScale)
                layer.fill(displaySize <= 32 ? pencilCompactPath : pencilRegularPath, with: .color(blobColor))
            case .none:
                break
            }
        }

        // 3. Body & independent eye rig
        drawVectorBlobs(
            in: &context,
            displaySize: displaySize,
            snapshot: snapshot,
            config: config,
            blobColor: blobColor,
            eyeColor: eyeColor
        )

        // 4. Front layer: held bottom-cropped 7-stop scrim gradient paper (single fill — no offscreen drawLayer)
        if paper.heldOpacity > 0.01 {
            var layer = context
            layer.opacity = paper.heldOpacity
            layer.translateBy(x: paper.heldX, y: paper.heldY)
            layer.rotate(by: .degrees(paper.heldRotationDegrees))
            layer.scaleBy(x: paper.heldScale, y: paper.heldScale)
            let shading = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [
                    .init(color: blobColor.opacity(0.56), location: 0.00),
                    .init(color: blobColor.opacity(0.48), location: 0.18),
                    .init(color: blobColor.opacity(0.36), location: 0.36),
                    .init(color: blobColor.opacity(0.24), location: 0.54),
                    .init(color: blobColor.opacity(0.12), location: 0.72),
                    .init(color: blobColor.opacity(0.04), location: 0.88),
                    .init(color: blobColor.opacity(0.00), location: 1.00),
                ]),
                startPoint: CGPoint(x: 0, y: -17),
                endPoint: CGPoint(x: 0, y: 21)
            )
            layer.fill(heldPaperPath, with: shading)
        }
    }

    private static func drawVectorBlobs(
        in context: inout GraphicsContext,
        displaySize: CGFloat,
        snapshot: MorphMascotSnapshot,
        config: MorphMascotRenderConfig,
        blobColor: Color,
        eyeColor: Color
    ) {
        let shapePath = blobPath(for: config.curveStyle, displaySize: displaySize)
        let order = MorphMascotKinematics.renderOrderTuple(for: config.state)
        for step in 0..<3 {
            let idx = step == 0 ? order.0 : (step == 1 ? order.1 : order.2)
            let b = snapshot.blob(at: idx)
            var bodyCtx = context
            bodyCtx.translateBy(x: b.x, y: b.y)
            bodyCtx.rotate(by: .degrees(b.tilt))
            bodyCtx.scaleBy(x: b.sx, y: b.sy)
            bodyCtx.fill(shapePath, with: .color(blobColor))

            let clampedEyeOp = max(0.0, min(1.0, b.eyeOp))
            if clampedEyeOp > 0.01 {
                var eyeCtx = context
                eyeCtx.opacity = clampedEyeOp
                eyeCtx.translateBy(x: b.ex, y: b.ey)
                eyeCtx.rotate(by: .degrees(b.eyeTilt))
                eyeCtx.scaleBy(x: b.eyeS, y: b.eyeS)

                let gx = max(-1.0, min(1.0, b.eyeX / 7.5))
                let gy = max(-1.0, min(1.0, b.eyeY / 7.5))

                let spacing = MorphMascotKinematics.eyeHalfSpacing * (1.0 - abs(gx) * 0.25)
                let vertForeshorten = 1.0 - abs(gy) * 0.26

                let wL = MorphMascotKinematics.eyeWidth * (1.0 - max(0.0, -gx) * 0.14)
                let wR = MorphMascotKinematics.eyeWidth * (1.0 - max(0.0, gx) * 0.14)

                let blinkFactor = idx == 0 ? snapshot.blinkValue : (1.0 - max(0.0, (1.0 - snapshot.blinkValue) * 0.7))
                let baseH = MorphMascotKinematics.eyeHeight * max(0.12, b.eyeH) * vertForeshorten * blinkFactor * clampedEyeOp
                let hL = max(2.0, baseH * (1.0 - max(0.0, -gx) * 0.06))
                let hR = max(2.0, baseH * (1.0 - max(0.0, gx) * 0.06))

                let leftRect = CGRect(x: -spacing - wL / 2.0, y: -hL / 2.0, width: wL, height: hL)
                let rightRect = CGRect(x: spacing - wR / 2.0, y: -hR / 2.0, width: wR, height: hR)
                let mood = max(-1.0, min(1.0, b.eyeMood))

                if mood > 0.45 {
                    let strokeWidth = max(3.2, MorphMascotKinematics.eyeWidth * 0.56)
                    let archHalfW = MorphMascotKinematics.eyeWidth * 0.66
                    let archH = max(2.0, min(hL, hR) * 0.34)
                    for cx in [-spacing, spacing] {
                        var arc = Path()
                        arc.move(to: CGPoint(x: cx - archHalfW, y: archH * 0.42))
                        arc.addQuadCurve(
                            to: CGPoint(x: cx + archHalfW, y: archH * 0.42),
                            control: CGPoint(x: cx, y: -archH * 1.15)
                        )
                        eyeCtx.stroke(
                            arc,
                            with: .color(eyeColor),
                            style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
                        )
                    }
                } else if mood < -0.45 {
                    let strokeWidth = max(3.4, MorphMascotKinematics.eyeWidth * 0.52)
                    let innerGap = 1.5
                    let chevronW = MorphMascotKinematics.eyeWidth * 1.18
                    let chevronH = max(4.2, min(hL, hR) * 0.62)
                    // Tightly paired `><` (X-like monochrome wince)
                    var leftChev = Path()
                    leftChev.move(to: CGPoint(x: -innerGap - chevronW, y: -chevronH))
                    leftChev.addLine(to: CGPoint(x: -innerGap, y: 0))
                    leftChev.addLine(to: CGPoint(x: -innerGap - chevronW, y: chevronH))
                    eyeCtx.stroke(
                        leftChev,
                        with: .color(eyeColor),
                        style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
                    )

                    var rightChev = Path()
                    rightChev.move(to: CGPoint(x: innerGap + chevronW, y: -chevronH))
                    rightChev.addLine(to: CGPoint(x: innerGap, y: 0))
                    rightChev.addLine(to: CGPoint(x: innerGap + chevronW, y: chevronH))
                    eyeCtx.stroke(
                        rightChev,
                        with: .color(eyeColor),
                        style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
                    )
                } else {
                    eyeCtx.fill(Path(roundedRect: leftRect, cornerRadius: wL / 2.0), with: .color(eyeColor))
                    eyeCtx.fill(Path(roundedRect: rightRect, cornerRadius: wR / 2.0), with: .color(eyeColor))
                }
            }
        }
    }
}
