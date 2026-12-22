import CoreGraphics
import Foundation
import XCTest
@testable import MorphCore

#if os(macOS)
import AppKit
#endif

final class MacMarkdownSelectionRenderingPolicyTests: XCTestCase {
    func testMatchingSelectionRangeFindsContainingRangeAcrossSingleAndMultiSelections() {
        let selections = [
            NSRange(location: 4, length: 12),
            NSRange(location: 30, length: 40),
        ]

        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                for: NSRange(location: 4, length: 12),
                in: selections
            ),
            NSRange(location: 4, length: 12)
        )
        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                for: NSRange(location: 40, length: 20),
                in: selections
            ),
            NSRange(location: 30, length: 40)
        )
        XCTAssertNil(
            MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                for: NSRange(location: 20, length: 5),
                in: selections
            )
        )
        XCTAssertNil(
            MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                for: NSRange(location: 10, length: 0),
                in: selections
            )
        )
        XCTAssertNil(
            MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                for: NSRange(location: NSNotFound, length: 4),
                in: selections
            )
        )
    }

    func testPixelAlignedSelectionRectsPreserveHalfPointRetinaBoundsWithoutOverlapOrBleed() {
        let raw = [
            CGRect(x: 111.76875, y: 0.0, width: 649.23125, height: 19.0),
            CGRect(x: 0.0, y: 19.0, width: 761.0, height: 70.5),
            CGRect(x: 0.0, y: 89.5, width: 286.2890625, height: 19.0),
        ]

        let aligned = MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
            raw,
            origin: .zero,
            pixelScale: 2
        )

        XCTAssertEqual(aligned.count, 3)
        XCTAssertEqual(aligned[0], CGRect(x: 112.0, y: 0.0, width: 649.0, height: 19.0))
        XCTAssertEqual(aligned[1], CGRect(x: 0.0, y: 19.0, width: 761.0, height: 70.5))
        XCTAssertEqual(aligned[2], CGRect(x: 0.0, y: 89.5, width: 286.5, height: 19.0))

        // Shared boundaries stay exact with zero vertical overlap and zero gap.
        XCTAssertEqual(aligned[0].maxY, aligned[1].minY)
        XCTAssertEqual(aligned[1].maxY, aligned[2].minY)
        XCTAssertTrue(aligned[0].intersection(aligned[1]).isEmpty)
        XCTAssertTrue(aligned[1].intersection(aligned[2]).isEmpty)
    }

    func testPixelAlignedSelectionRectsApplyOriginAndFallbackScaleSafely() {
        let translated = MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
            [CGRect(x: 0, y: 10.25, width: 100.2, height: 19.0)],
            origin: CGPoint(x: 4.0, y: 2.25),
            pixelScale: 2
        )
        XCTAssertEqual(translated, [CGRect(x: 4.0, y: 12.5, width: 100.0, height: 19.0)])

        let fallback1x = MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
            [CGRect(x: 0, y: 0, width: 10.4, height: 19.6)],
            origin: .zero,
            pixelScale: 0
        )
        XCTAssertEqual(fallback1x, [CGRect(x: 0, y: 0, width: 10.0, height: 20.0)])

        let filtered = MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
            [.null, .zero, CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)],
            origin: .zero,
            pixelScale: 2
        )
        XCTAssertTrue(filtered.isEmpty)
    }

    func testExpandedInvalidationRectOutsetsPartialRectsAndPreservesFullViewSentinels() {
        let bounds = CGRect(x: 0, y: 0, width: 761, height: 240)

        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(
                CGRect(x: 0, y: 0, width: 761, height: 17),
                bounds: bounds
            ),
            CGRect(x: 0, y: 0, width: 761, height: 18)
        )

        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(
                CGRect(x: 0, y: 17, width: 761, height: 84.5),
                bounds: bounds
            ),
            CGRect(x: 0, y: 16, width: 761, height: 86.5)
        )

        // AppKit's full-view dirty sentinel must pass through untouched without overflow.
        let appKitSentinel = CGRect(
            x: -CGFloat.greatestFiniteMagnitude / 2,
            y: -CGFloat.greatestFiniteMagnitude / 2,
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(appKitSentinel, bounds: bounds),
            appKitSentinel
        )
        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(.infinite, bounds: bounds),
            .infinite
        )
        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(.zero, bounds: bounds),
            .zero
        )
        XCTAssertEqual(
            MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(
                CGRect(x: 10, y: 20, width: 50, height: 18),
                bounds: .zero
            ),
            CGRect(x: 9, y: 19, width: 52, height: 20)
        )
    }

    #if os(macOS)
    @MainActor
    func testTextKitSelectionRectsProduceNoTranslucentSeamAndNoStrayPixelsAfterShrink() {
        final class FractionalLineLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
            var pixelScale: CGFloat = 2
            var currentDrawOrigin: NSPoint?

            override init() {
                super.init()
                delegate = self
            }

            required init?(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            func layoutManager(
                _ layoutManager: NSLayoutManager,
                shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
                baselineOffset: UnsafeMutablePointer<CGFloat>,
                in textContainer: NSTextContainer,
                forGlyphRange glyphRange: NSRange
            ) -> Bool {
                guard let storage = textStorage else { return false }
                let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                guard characters.location < storage.length else { return false }
                let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: characters.location, length: 0))
                let isFirstLine = characters.location == paragraph.location
                let isLastLine = NSMaxRange(characters) >= NSMaxRange(paragraph)
                let before: CGFloat = (isFirstLine && paragraph.location > 0) ? 14 : 0
                let content: CGFloat = 19
                let after: CGFloat = isLastLine ? 0 : 6.5

                lineFragmentRect.pointee.size.height = before + content + after
                lineFragmentUsedRect.pointee.origin.y = lineFragmentRect.pointee.minY + before
                lineFragmentUsedRect.pointee.size.height = content
                baselineOffset.pointee = before + 15
                return true
            }

            override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
                currentDrawOrigin = origin
                defer { currentDrawOrigin = nil }
                super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
            }

            func alignedSelectionRects(
                for charRange: NSRange,
                in container: NSTextContainer,
                selectedRanges: [NSRange],
                origin: NSPoint
            ) -> [NSRect] {
                guard let matching = MacMarkdownSelectionRenderingPolicy.matchingSelectionRange(
                    for: charRange,
                    in: selectedRanges
                ) else {
                    return []
                }
                var count = 0
                guard let pointer = rectArray(
                    forCharacterRange: charRange,
                    withinSelectedCharacterRange: matching,
                    in: container,
                    rectCount: &count
                ), count > 0 else {
                    return []
                }
                let raw = (0..<count).map { pointer[$0] }
                return MacMarkdownSelectionRenderingPolicy.pixelAlignedSelectionRects(
                    raw,
                    origin: origin,
                    pixelScale: pixelScale
                )
            }
        }

        let storage = NSTextStorage()
        let font = NSFont.systemFont(ofSize: 15)
        let text = [
            "첫 번째 문단 요약입니다.",
            "두 번째 문단은 길게 작성해서 자동 줄바꿈이 발생하고 body의 6.5pt 줄 간격으로 0.5pt 경계가 생기도록 만듭니다. 충분히 긴 문장을 이어서 작성합니다.",
            "세 번째 문단입니다.",
        ].joined(separator: "\n")
        storage.setAttributedString(NSAttributedString(string: text, attributes: [.font: font]))

        let layoutManager = FractionalLineLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 360, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        layoutManager.ensureLayout(for: container)

        // Multi-line partial selection crossing the 0.5pt wrapped line boundary.
        let selection = NSRange(location: 4, length: storage.length - 8)
        let rects = layoutManager.alignedSelectionRects(
            for: selection,
            in: container,
            selectedRanges: [selection],
            origin: .zero
        )
        XCTAssertGreaterThanOrEqual(rects.count, 3)

        // Render translucent ice-blue wash into a 2x Retina bitmap and verify zero double-painted seam pixels.
        let scale = 2
        let widthPt = 360
        let heightPt = 180
        let widthPx = widthPt * scale
        let heightPx = heightPt * scale
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(heightPx))
        ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        ctx.setFillColor(CGColor(srgbRed: 0xB4 / 255.0, green: 0xD5 / 255.0, blue: 0xFE / 255.0, alpha: 0.4))
        for rect in rects {
            ctx.fill(rect)
        }
        ctx.restoreGState()

        // Single wash of #B4D5FE @ 0.4 over white is R≈225; double-painted overlap would drop R to ~196.
        let pixels = ctx.data!.bindMemory(to: UInt8.self, capacity: widthPx * heightPx * 4)
        var doublePaintedPixels = 0
        for index in stride(from: 0, to: widthPx * heightPx * 4, by: 4) {
            if pixels[index] < 215 {
                doublePaintedPixels += 1
            }
        }
        XCTAssertEqual(doublePaintedPixels, 0, "Adjacent selection rects must not overlap and double-paint translucent color")

        // Verify clearing via expandedInvalidationRect erases every single painted pixel.
        let bounds = CGRect(x: 0, y: 0, width: widthPt, height: heightPt)
        let rawDirty = rects.reduce(CGRect.null) { $0.union($1) }
        let expandedDirty = MacMarkdownSelectionRenderingPolicy.expandedInvalidationRect(rawDirty, bounds: bounds)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(heightPx))
        ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        ctx.clip(to: expandedDirty)
        ctx.setFillColor(CGColor.white)
        ctx.fill(expandedDirty)
        ctx.restoreGState()

        var strayPixels = 0
        for index in stride(from: 0, to: widthPx * heightPx * 4, by: 4) {
            if pixels[index] != 255 || pixels[index + 1] != 255 || pixels[index + 2] != 255 {
                strayPixels += 1
            }
        }
        XCTAssertEqual(strayPixels, 0, "Clearing selection must leave zero stray pixels")
    }
    #endif
}
