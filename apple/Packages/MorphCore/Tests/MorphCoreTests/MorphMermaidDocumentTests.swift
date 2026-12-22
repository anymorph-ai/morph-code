import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import MorphCore

final class MorphMermaidDocumentTests: XCTestCase {
    func testComputeFitScaleScalesUpMediumDiagramToViewport() {
        let scale = MorphMermaidDocument.computeFitScale(
            contentWidth: 600,
            contentHeight: 400,
            viewportWidth: 1400,
            viewportHeight: 900,
            padding: 36
        )
        // availW = 1328 -> 2.2133, availH = 828 -> 2.07
        XCTAssertEqual(scale, 828.0 / 400.0, accuracy: 0.0001)
    }

    func testComputeFitScaleCapsTinyDiagramAtFitMaxScale() {
        let scale = MorphMermaidDocument.computeFitScale(
            contentWidth: 160,
            contentHeight: 90,
            viewportWidth: 1400,
            viewportHeight: 900
        )
        XCTAssertEqual(scale, MorphMermaidDocument.fitMaxScale, accuracy: 0.0001)
    }

    func testComputeFitScaleShrinksWideDiagramAndClampsAtMinScale() {
        let mediumWide = MorphMermaidDocument.computeFitScale(
            contentWidth: 2600,
            contentHeight: 600,
            viewportWidth: 1372,
            viewportHeight: 900,
            padding: 36
        )
        XCTAssertEqual(mediumWide, 0.5, accuracy: 0.0001)

        let huge = MorphMermaidDocument.computeFitScale(
            contentWidth: 20000,
            contentHeight: 1000,
            viewportWidth: 1000,
            viewportHeight: 800
        )
        XCTAssertEqual(huge, MorphMermaidDocument.minScale, accuracy: 0.0001)
    }

    func testComputeFitScaleHandlesInvalidDimensionsSafely() {
        XCTAssertEqual(
            MorphMermaidDocument.computeFitScale(contentWidth: 0, contentHeight: 100, viewportWidth: 800, viewportHeight: 600),
            1.0
        )
        XCTAssertEqual(
            MorphMermaidDocument.computeFitScale(contentWidth: 200, contentHeight: -10, viewportWidth: 800, viewportHeight: 600),
            1.0
        )
        XCTAssertEqual(
            MorphMermaidDocument.computeFitScale(contentWidth: .nan, contentHeight: 200, viewportWidth: 800, viewportHeight: 600),
            1.0
        )
    }

    func testStepZoomAndPercentageFormattingStayWithinBounds() {
        XCTAssertEqual(MorphMermaidDocument.steppedZoomIn(from: 1.0), 1.25, accuracy: 0.0001)
        XCTAssertEqual(MorphMermaidDocument.steppedZoomOut(from: 1.25), 1.0, accuracy: 0.0001)
        XCTAssertEqual(MorphMermaidDocument.steppedZoomIn(from: MorphMermaidDocument.maxScale), MorphMermaidDocument.maxScale)
        XCTAssertEqual(MorphMermaidDocument.steppedZoomOut(from: MorphMermaidDocument.minScale), MorphMermaidDocument.minScale)

        let state = MorphMermaidDocument.ViewerState(scale: 1.496)
        XCTAssertEqual(state.percentageText, "150%")
    }

    func testInlineDocumentEnablesUseMaxWidthAndSingleClickExpandHook() {
        let html = MorphMermaidDocument.build(source: "graph TD\nA-->B", isDark: false, expanded: false)

        XCTAssertTrue(html.contains("data-theme=\"light\""))
        XCTAssertTrue(html.contains("cursor: zoom-in;"))
        XCTAssertTrue(html.contains("action: 'expand'"))
        XCTAssertTrue(html.contains("morphInlineAction"))
        XCTAssertTrue(html.contains("er: { useMaxWidth: true }"))
        XCTAssertTrue(html.contains("class: { useMaxWidth: true }"))
        XCTAssertTrue(html.contains("state: { useMaxWidth: true }"))
        XCTAssertFalse(html.contains("window.__morphMermaid"))
    }

    func testExpandedDocumentDisablesUseMaxWidthAcrossAllDiagramTypesAndIncludesPanZoomBridge() {
        let html = MorphMermaidDocument.build(source: "erDiagram\nUSER ||--o{ ORDER : places", isDark: true, expanded: true)

        XCTAssertTrue(html.contains("data-theme=\"dark\""))
        XCTAssertTrue(html.contains("window.__morphMermaid"))
        XCTAssertTrue(html.contains("magnify: function"))
        XCTAssertTrue(html.contains("smartMagnify: function"))
        XCTAssertTrue(html.contains("action: 'zoomState'"))
        XCTAssertTrue(html.contains("max-width: none !important;"))
        for diagramType in MorphMermaidDocument.diagramTypesSupportingUseMaxWidth {
            if diagramType == "flowchart" {
                XCTAssertTrue(html.contains("useMaxWidth: false"), "flowchart should disable useMaxWidth")
            } else {
                XCTAssertTrue(
                    html.contains("\(diagramType): { useMaxWidth: false }"),
                    "expanded document should disable useMaxWidth for \(diagramType)"
                )
            }
        }
    }

    func testViewerCommandGeneratesSafeJavascriptInvocations() {
        XCTAssertEqual(
            MorphMermaidDocument.ViewerCommand(action: .zoomIn).javascriptInvocation,
            "window.__morphMermaid && window.__morphMermaid.command('zoomIn');"
        )
        XCTAssertEqual(
            MorphMermaidDocument.ViewerCommand(action: .zoomOut).javascriptInvocation,
            "window.__morphMermaid && window.__morphMermaid.command('zoomOut');"
        )
        XCTAssertEqual(
            MorphMermaidDocument.ViewerCommand(action: .fit).javascriptInvocation,
            "window.__morphMermaid && window.__morphMermaid.command('fit');"
        )
        XCTAssertEqual(
            MorphMermaidDocument.ViewerCommand(action: .actualSize).javascriptInvocation,
            "window.__morphMermaid && window.__morphMermaid.command('actualSize');"
        )
    }

    #if canImport(JavaScriptCore)
    func testGeneratedInlineAndExpandedScriptsParseAsValidJavaScript() throws {
        for expanded in [false, true] {
            let html = MorphMermaidDocument.build(
                source: "flowchart LR\n  A[\"Start </script>\"] --> B[End]",
                isDark: expanded,
                expanded: expanded
            )
            let startMarker = "<script>\n"
            let endMarker = "\n</script>"
            let start = try XCTUnwrap(html.range(of: startMarker)?.upperBound)
            let end = try XCTUnwrap(html.range(of: endMarker, range: start..<html.endIndex)?.lowerBound)
            let script = String(html[start..<end])

            let ctx = try XCTUnwrap(JSContext())
            var jsError: String?
            ctx.exceptionHandler = { _, exception in
                jsError = exception?.toString()
            }
            // Compile without executing by wrapping in a Function constructor.
            let checkFn = ctx.evaluateScript("(function(src) { new Function(src); return true; })")
            let result = checkFn?.call(withArguments: [script])
            XCTAssertNil(jsError, "expanded=\(expanded) script failed JS parse: \(jsError ?? "")")
            XCTAssertEqual(result?.toBool(), true)
        }
    }
    #endif
}
