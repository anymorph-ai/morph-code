import AppKit
import MorphCore

/// Renders and caches static 2x Retina template `NSImage` bitmaps for all 10 `MorphMascotState` poses.
/// Draws blobs directly into a `CGContext` and cuts out eyes with `.clear` blend mode (~4KB per cached state).
@MainActor
enum MorphMenuBarIcon {
    private static var cache: [MorphMascotState: NSImage] = [:]
    private static let backingScale: CGFloat = 2.0

    private static let squircleUnitCGPath: CGPath = {
        let pts = MorphMascotKinematics.squircleDiamondPoints(halfSize: 27.9, exponent: 2.30, steps: 36)
        let p = CGMutablePath()
        if let first = pts.first {
            p.move(to: CGPoint(x: first.x, y: first.y))
            for pt in pts.dropFirst() {
                p.addLine(to: CGPoint(x: pt.x, y: pt.y))
            }
            p.closeSubpath()
        }
        return p.copy() ?? p
    }()

    private static let quillSilhouetteCGPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: -2.4, y: -5.0))
        p.addCurve(
            to: CGPoint(x: 5.0, y: -42.0),
            control1: CGPoint(x: -10.0, y: -15.0),
            control2: CGPoint(x: -8.5, y: -30.0)
        )
        p.addCurve(
            to: CGPoint(x: 9.2, y: -24.0),
            control1: CGPoint(x: 11.5, y: -35.0),
            control2: CGPoint(x: 11.8, y: -28.0)
        )
        p.addCurve(
            to: CGPoint(x: 2.4, y: -5.0),
            control1: CGPoint(x: 8.2, y: -14.0),
            control2: CGPoint(x: 5.2, y: -9.0)
        )
        p.closeSubpath()
        p.move(to: CGPoint(x: -4.0, y: 12.0))
        p.addLine(to: CGPoint(x: 0, y: 26.5))
        p.addLine(to: CGPoint(x: 4.0, y: 12.0))
        p.closeSubpath()
        return p.copy() ?? p
    }()

    static var image: NSImage {
        image(for: .idle)
    }

    static func image(for state: MorphMascotState) -> NSImage {
        if let cached = cache[state] {
            return cached
        }

        let size = iconSize(for: state)
        let rendered = rasterizeTemplateImage(for: state, time: state.reduceMotionSampleTime, size: size)
        rendered.isTemplate = true
        rendered.accessibilityDescription = "Morph Code \(state.displayName)"
        cache[state] = rendered
        return rendered
    }

    private static func iconSize(for state: MorphMascotState) -> NSSize {
        switch state {
        case .idle:
            return NSSize(width: 18, height: 14.5)
        case .working:
            return NSSize(width: 22, height: 14)
        case .coding:
            return NSSize(width: 16.5, height: 16.5)
        case .writing, .searching, .thinking, .social, .waiting, .success, .error:
            return NSSize(width: 18.5, height: 15.5)
        }
    }

    private static func rasterizeTemplateImage(
        for state: MorphMascotState,
        time: Double,
        size: NSSize
    ) -> NSImage {
        let pxW = max(1, Int(ceil(size.width * backingScale)))
        let pxH = max(1, Int(ceil(size.height * backingScale)))
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(size: size)
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        // CGBitmapContext is bottom-left origin; flip into SVG/SwiftUI top-left origin matching `MorphMascotKinematics`.
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: CGFloat(pxW) / size.width, y: -(CGFloat(pxH) / size.height))
        drawPose(for: state, time: time, in: ctx, rect: CGRect(origin: .zero, size: size))

        guard let cgImage = ctx.makeImage() else {
            return NSImage(size: size)
        }
        return NSImage(cgImage: cgImage, size: size)
    }

    private static func drawPose(
        for state: MorphMascotState,
        time: Double,
        in ctx: CGContext,
        rect: CGRect
    ) {
        let targets = MorphMascotKinematics.inlineTargets(
            state: state,
            time: time,
            thinkingStyle: .orbit,
            penStyle: .quill,
            showPaper: false,
            usage: .low
        )

        if state == .coding {
            drawDottedRingCoding(ring: targets.ring, in: ctx, rect: rect)
            return
        }

        let penTransform: CGAffineTransform? = (state == .writing && targets.pen.opacity > 0.1)
            ? CGAffineTransform(translationX: targets.pen.x, y: targets.pen.y)
                .rotated(by: CGFloat(targets.pen.rotationDegrees * .pi / 180.0))
                .scaledBy(x: 1.05, y: 1.05)
            : nil

        let b0Transform = blobTransform(for: targets.blob0)
        let b1Transform = blobTransform(for: targets.blob1)
        let b2Transform = blobTransform(for: targets.blob2)

        var bounds = transformedBoundingBox(of: squircleUnitCGPath, transform: b0Transform)
            .union(transformedBoundingBox(of: squircleUnitCGPath, transform: b1Transform))
            .union(transformedBoundingBox(of: squircleUnitCGPath, transform: b2Transform))
        if let penTransform {
            bounds = bounds.union(transformedBoundingBox(of: quillSilhouetteCGPath, transform: penTransform))
        }
        guard bounds.width > 0, bounds.height > 0 else { return }

        ctx.saveGState()
        applyFitTransform(bounds: bounds, into: rect, context: ctx)

        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let penTransform {
            ctx.saveGState()
            ctx.concatenate(penTransform)
            ctx.addPath(quillSilhouetteCGPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        for transform in [b0Transform, b1Transform, b2Transform] {
            ctx.saveGState()
            ctx.concatenate(transform)
            ctx.addPath(squircleUnitCGPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Cut transparent eyes out of the monochrome template silhouette using `.clear` blend mode.
        ctx.setBlendMode(.clear)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        drawEyeCutout(for: targets.blob0, in: ctx)
        drawEyeCutout(for: targets.blob1, in: ctx)
        drawEyeCutout(for: targets.blob2, in: ctx)

        ctx.restoreGState()
    }

    private static func blobTransform(for b: MorphMascotBlobTarget) -> CGAffineTransform {
        CGAffineTransform(translationX: b.x, y: b.y)
            .rotated(by: CGFloat(b.tiltDegrees * .pi / 180.0))
            .scaledBy(x: b.scaleX, y: b.scaleY)
    }

    private static func transformedBoundingBox(of path: CGPath, transform: CGAffineTransform) -> CGRect {
        var t = transform
        return path.copy(using: &t)?.boundingBoxOfPath ?? path.boundingBoxOfPath.applying(transform)
    }

    private static func applyFitTransform(bounds: CGRect, into rect: CGRect, context ctx: CGContext) {
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        let scaledW = bounds.width * scale
        let scaledH = bounds.height * scale
        let ox = rect.minX + (rect.width - scaledW) / 2 - bounds.minX * scale
        let oy = rect.minY + (rect.height - scaledH) / 2 - bounds.minY * scale
        ctx.translateBy(x: ox, y: oy)
        ctx.scaleBy(x: scale, y: scale)
    }

    private static func drawEyeCutout(for b: MorphMascotBlobTarget, in ctx: CGContext) {
        guard b.eyeOpacity > 0.25 else { return }

        let eyeTiltRad = b.tiltDegrees * 0.85 * Double.pi / 180.0
        let lx = b.eyeOffsetX * b.eyeScale
        let ly = (MorphMascotKinematics.eyeBaseOffsetY + b.eyeOffsetY) * b.eyeScale
        let ex = b.x + (lx * cos(eyeTiltRad) - ly * sin(eyeTiltRad))
        let ey = b.y + (lx * sin(eyeTiltRad) + ly * cos(eyeTiltRad))

        let eyeTransform = CGAffineTransform(translationX: ex, y: ey)
            .rotated(by: CGFloat(eyeTiltRad))
            .scaledBy(x: b.eyeScale, y: b.eyeScale)

        let gx = max(-1.0, min(1.0, b.eyeOffsetX / 7.5))
        let gy = max(-1.0, min(1.0, b.eyeOffsetY / 7.5))
        let spacing = MorphMascotKinematics.eyeHalfSpacing * (1.0 - abs(gx) * 0.25)
        let vertForeshorten = 1.0 - abs(gy) * 0.26
        let eyeW = max(8.8, MorphMascotKinematics.eyeWidth * 1.12)
        let eyeH = max(14.5, MorphMascotKinematics.eyeHeight * max(0.45, b.eyeHeightScale) * vertForeshorten * 1.05)

        ctx.saveGState()
        ctx.concatenate(eyeTransform)

        if b.eyeMood > 0.45 {
            let sw = CGFloat(max(4.6, MorphMascotKinematics.eyeWidth * 0.62))
            let archHalfW = MorphMascotKinematics.eyeWidth * 0.72
            let archH = max(4.2, eyeH * 0.36)
            ctx.setLineWidth(sw)
            for cx in [-spacing, spacing] {
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cx - archHalfW, y: archH * 0.42))
                ctx.addQuadCurve(
                    to: CGPoint(x: cx + archHalfW, y: archH * 0.42),
                    control: CGPoint(x: cx, y: -archH * 1.18)
                )
                ctx.strokePath()
            }
        } else if b.eyeMood < -0.45 {
            let sw = CGFloat(max(4.6, MorphMascotKinematics.eyeWidth * 0.60))
            let innerGap = 1.6
            let chevW = MorphMascotKinematics.eyeWidth * 1.24
            let chevH = max(6.2, eyeH * 0.48)
            ctx.setLineWidth(sw)

            ctx.beginPath()
            ctx.move(to: CGPoint(x: -innerGap - chevW, y: -chevH))
            ctx.addLine(to: CGPoint(x: -innerGap, y: 0))
            ctx.addLine(to: CGPoint(x: -innerGap - chevW, y: chevH))
            ctx.move(to: CGPoint(x: innerGap + chevW, y: -chevH))
            ctx.addLine(to: CGPoint(x: innerGap, y: 0))
            ctx.addLine(to: CGPoint(x: innerGap + chevW, y: chevH))
            ctx.strokePath()
        } else {
            for sign in [-1.0, 1.0] {
                let rect = CGRect(
                    x: sign * spacing - eyeW / 2,
                    y: -eyeH / 2,
                    width: eyeW,
                    height: eyeH
                )
                let capsule = CGPath(roundedRect: rect, cornerWidth: eyeW / 2, cornerHeight: eyeW / 2, transform: nil)
                ctx.addPath(capsule)
                ctx.fillPath()
            }
        }

        ctx.restoreGState()
    }

    private static func drawDottedRingCoding(
        ring: MorphMascotRingTarget,
        in ctx: CGContext,
        rect: CGRect
    ) {
        let cx = 100.0
        let cy = 100.0
        let count = max(1, ring.dotCount)
        let radius = ring.ringRadius
        let dotR = max(9.0, ring.dotRadius * 1.08)
        let rotRad = ring.rotationDegrees * Double.pi / 180.0

        let extent = radius + dotR
        let fixedBounds = CGRect(x: cx - extent, y: cy - extent, width: extent * 2.0, height: extent * 2.0)

        ctx.saveGState()
        applyFitTransform(bounds: fixedBounds, into: rect, context: ctx)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)

        for i in 0..<count {
            let angle = (Double(i) / Double(count)) * Double.pi * 2.0 + rotRad - Double.pi / 2.0
            let x = cx + cos(angle) * radius
            let y = cy + sin(angle) * radius
            ctx.addEllipse(in: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2.0, height: dotR * 2.0))
        }

        let eyeW = 9.4
        let eyeH = 18.2
        let halfSpacing = 10.6
        for sign in [-1.0, 1.0] {
            let eyeRect = CGRect(
                x: cx + sign * halfSpacing - eyeW * 0.5,
                y: cy - eyeH * 0.5,
                width: eyeW,
                height: eyeH
            )
            ctx.addPath(CGPath(roundedRect: eyeRect, cornerWidth: eyeW * 0.5, cornerHeight: eyeW * 0.5, transform: nil))
        }

        ctx.fillPath()
        ctx.restoreGState()
    }
}
