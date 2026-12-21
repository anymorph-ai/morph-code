import Foundation
import XCTest
@testable import MorphCore

#if os(macOS)
import AppKit
#endif

final class MacMarkdownLinkRenderingPolicyTests: XCTestCase {
    private static let colorKey = NSAttributedString.Key("NSColor")
    private static let underlineKey = NSAttributedString.Key("NSUnderline")
    private static let cursorKey = NSAttributedString.Key("NSCursor")

    func testDropsTemporaryAttributesWhenNotDrawingToScreen() {
        var queriedExplicit = false
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: [Self.colorKey: "linkColor", Self.underlineKey: 1],
            drawingToScreen: false,
            hasAttachedTextView: false,
            hasLinkAtCharacter: true,
            proposedRange: NSRange(location: 0, length: 5),
            explicitTemporaryAttributes: {
                queriedExplicit = true
                return ([:], NSRange(location: 0, length: 5))
            }
        )

        XCTAssertNil(resolution.attributes)
        XCTAssertEqual(resolution.effectiveRange, NSRange(location: 0, length: 5))
        XCTAssertFalse(queriedExplicit)
    }

    func testPassesThroughProposedAttributesWhenTextViewIsAttached() {
        var queriedLink = false
        var queriedExplicit = false
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: [Self.cursorKey: "pointingHand"],
            drawingToScreen: true,
            hasAttachedTextView: true,
            hasLinkAtCharacter: {
                queriedLink = true
                return true
            }(),
            proposedRange: NSRange(location: 0, length: 5),
            explicitTemporaryAttributes: {
                queriedExplicit = true
                return ([:], NSRange(location: 0, length: 5))
            }
        )

        XCTAssertEqual(resolution.attributes?[Self.cursorKey] as? String, "pointingHand")
        XCTAssertEqual(resolution.effectiveRange, NSRange(location: 0, length: 5))
        XCTAssertFalse(queriedLink)
        XCTAssertFalse(queriedExplicit)
    }

    func testPassesThroughNonLinkRunsUnchanged() {
        var queriedExplicit = false
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: [Self.colorKey: "findActiveInk"],
            drawingToScreen: true,
            hasAttachedTextView: false,
            hasLinkAtCharacter: false,
            proposedRange: NSRange(location: 10, length: 4),
            explicitTemporaryAttributes: {
                queriedExplicit = true
                return ([:], NSRange(location: 10, length: 4))
            }
        )

        XCTAssertEqual(resolution.attributes?[Self.colorKey] as? String, "findActiveInk")
        XCTAssertEqual(resolution.effectiveRange, NSRange(location: 10, length: 4))
        XCTAssertFalse(queriedExplicit)
    }

    func testStripsAppKitDefaultLinkOverridesOnDetachedTileWhenNoExplicitTemporaryAttributesExist() {
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: [Self.colorKey: "systemLinkColor", Self.underlineKey: 1],
            drawingToScreen: true,
            hasAttachedTextView: false,
            hasLinkAtCharacter: true,
            proposedRange: NSRange(location: 0, length: 9),
            explicitTemporaryAttributes: {
                ([:], NSRange(location: 0, length: 20))
            }
        )

        XCTAssertNil(resolution.attributes)
        XCTAssertEqual(resolution.effectiveRange, NSRange(location: 0, length: 9))
    }

    func testPreservesExplicitTemporaryAttributesAndClipsRangeOnDetachedTileLink() {
        let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
            proposed: [Self.colorKey: "findActiveInk", Self.underlineKey: 1],
            drawingToScreen: true,
            hasAttachedTextView: false,
            hasLinkAtCharacter: true,
            proposedRange: NSRange(location: 0, length: 9),
            explicitTemporaryAttributes: {
                ([Self.colorKey: "findActiveInk"], NSRange(location: 0, length: 3))
            }
        )

        XCTAssertEqual(resolution.attributes?.count, 1)
        XCTAssertEqual(resolution.attributes?[Self.colorKey] as? String, "findActiveInk")
        XCTAssertNil(resolution.attributes?[Self.underlineKey])
        XCTAssertEqual(resolution.effectiveRange, NSRange(location: 0, length: 3))
    }

    #if os(macOS)
    @MainActor
    func testDetachedTileMatchesAttachedTextViewAcrossLightDarkAndFindHighlight() {
        final class TestLinkLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
            var underlineRanges: [NSRange] = []

            override init() {
                super.init()
                delegate = self
            }

            required init?(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            override func drawUnderline(
                forGlyphRange glyphRange: NSRange,
                underlineType underlineVal: NSUnderlineStyle,
                baselineOffset: CGFloat,
                lineFragmentRect lineRect: NSRect,
                lineFragmentGlyphRange lineGlyphRange: NSRange,
                containerOrigin: NSPoint
            ) {
                underlineRanges.append(glyphRange)
                super.drawUnderline(
                    forGlyphRange: glyphRange,
                    underlineType: underlineVal,
                    baselineOffset: baselineOffset,
                    lineFragmentRect: lineRect,
                    lineFragmentGlyphRange: lineGlyphRange,
                    containerOrigin: containerOrigin
                )
            }

            func layoutManager(
                _ layoutManager: NSLayoutManager,
                shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any] = [:],
                forDrawingToScreen toScreen: Bool,
                atCharacterIndex charIndex: Int,
                effectiveRange effectiveCharRange: NSRangePointer?
            ) -> [NSAttributedString.Key: Any]? {
                let resolution = MacMarkdownLinkRenderingPolicy.resolveTemporaryAttributes(
                    proposed: attrs,
                    drawingToScreen: toScreen,
                    hasAttachedTextView: textContainers.first?.textView != nil,
                    hasLinkAtCharacter: textStorage.map {
                        charIndex < $0.length && $0.attribute(.link, at: charIndex, effectiveRange: nil) != nil
                    } ?? false,
                    proposedRange: effectiveCharRange?.pointee,
                    explicitTemporaryAttributes: {
                        var tempRange = NSRange(location: charIndex, length: 0)
                        let explicit = self.temporaryAttributes(atCharacterIndex: charIndex, effectiveRange: &tempRange)
                        return (explicit, tempRange)
                    }
                )
                if let effectiveCharRange, let updatedRange = resolution.effectiveRange {
                    effectiveCharRange.pointee = updatedRange
                }
                return resolution.attributes
            }
        }

        let dynamicLinkInk = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.45, green: 0.72, blue: 1.0, alpha: 1.0)
                : NSColor(srgbRed: 0.14, green: 0.39, blue: 0.92, alpha: 1.0)
        }
        let findActiveInk = NSColor(srgbRed: 0.95, green: 0.20, blue: 0.15, alpha: 1.0)

        let storage = NSTextStorage(
            string: "Foo.swift https://a.co Plain",
            attributes: [
                .font: NSFont.systemFont(ofSize: 16),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        let fileLinkRange = NSRange(location: 0, length: 9)
        let webLinkRange = NSRange(location: 10, length: 12)
        storage.addAttributes(
            [.link: URL(string: "file:///tmp/Foo.swift")!, .foregroundColor: dynamicLinkInk],
            range: fileLinkRange
        )
        storage.addAttributes(
            [
                .link: URL(string: "https://a.co")!,
                .foregroundColor: dynamicLinkInk,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ],
            range: webLinkRange
        )

        let layoutManager = TestLinkLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 360, height: 48))
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        layoutManager.ensureLayout(for: textContainer)

        func render(appearanceName: NSAppearance.Name) -> NSBitmapImageRep {
            layoutManager.underlineRanges.removeAll()
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 360,
                pixelsHigh: 48,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSAppearance(named: appearanceName)!.performAsCurrentDrawingAppearance {
                NSColor.textBackgroundColor.setFill()
                NSRect(x: 0, y: 0, width: 360, height: 48).fill()
                let glyphs = layoutManager.glyphRange(for: textContainer)
                layoutManager.drawBackground(forGlyphRange: glyphs, at: .zero)
                layoutManager.drawGlyphs(forGlyphRange: glyphs, at: .zero)
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        func pixelDifferenceCount(_ lhs: NSBitmapImageRep, _ rhs: NSBitmapImageRep) -> Int {
            guard let left = lhs.bitmapData, let right = rhs.bitmapData else { return -1 }
            let byteCount = lhs.bytesPerRow * lhs.pixelsHigh
            var diff = 0
            for idx in 0..<byteCount where left[idx] != right[idx] {
                diff += 1
            }
            return diff
        }

        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            textContainer.textView = nil
            let initialTile = render(appearanceName: mode)
            XCTAssertEqual(layoutManager.underlineRanges, [webLinkRange], "Only the web link should underline in \(mode.rawValue)")

            let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 48), textContainer: textContainer)
            textView.isEditable = false
            textView.isSelectable = true
            textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
            let attachedRender = render(appearanceName: mode)
            XCTAssertEqual(layoutManager.underlineRanges, [webLinkRange])
            XCTAssertEqual(pixelDifferenceCount(initialTile, attachedRender), 0, "Initial tile must match attached NSTextView in \(mode.rawValue)")

            textContainer.textView = nil
            let detachedTile = render(appearanceName: mode)
            XCTAssertEqual(layoutManager.underlineRanges, [webLinkRange])
            XCTAssertEqual(pixelDifferenceCount(attachedRender, detachedTile), 0, "Detaching NSTextView (e.g. Esc) must not add link underlines or change link ink in \(mode.rawValue)")
        }

        // Active Find highlight overlapping both file link and web link stays identical between tile and NSTextView.
        layoutManager.addTemporaryAttributes([.foregroundColor: findActiveInk], forCharacterRange: NSRange(location: 0, length: 3))
        layoutManager.addTemporaryAttributes([.foregroundColor: findActiveInk], forCharacterRange: NSRange(location: 10, length: 5))

        textContainer.textView = nil
        let tileWithFind = render(appearanceName: .aqua)
        let tileFindUnderlines = layoutManager.underlineRanges

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 48), textContainer: textContainer)
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        let attachedWithFind = render(appearanceName: .aqua)
        let attachedFindUnderlines = layoutManager.underlineRanges

        XCTAssertEqual(tileFindUnderlines, attachedFindUnderlines)
        XCTAssertFalse(tileFindUnderlines.contains { NSIntersectionRange($0, fileLinkRange).length > 0 })
        XCTAssertEqual(pixelDifferenceCount(tileWithFind, attachedWithFind), 0)
    }
    #endif
}
