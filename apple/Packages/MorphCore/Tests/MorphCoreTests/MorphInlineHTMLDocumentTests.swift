import XCTest
@testable import MorphCore

final class MorphInlineHTMLDocumentTests: XCTestCase {
    private let quoteDocument = """
    <!DOCTYPE html>
    <html lang="ko">
    <head>
    <meta charset="utf-8">
    <style>
    body { background: #e9e9e9; }
    .page { background: #ffffff; padding: 40px; }
    .muted { color: #666; }
    </style>
    </head>
    <body>
    <div class="page"><h1>견 적 서</h1><p>주식회사 딥다이브컴퍼니</p><p class="muted">사업자등록번호</p></div>
    </body>
    </html>
    """

    func testFragmentFollowsDarkAppearance() {
        let doc = MorphInlineHTMLDocument.build(html: "<div>chart</div>", isDark: true, isSVG: false)
        XCTAssertTrue(doc.contains("data-theme=\"dark\""))
        XCTAssertTrue(doc.contains("color-scheme: dark"))
        XCTAssertTrue(doc.contains("color: var(--foreground);"))
        XCTAssertTrue(doc.contains("<div>chart</div>"))
        XCTAssertTrue(doc.contains("anymorph-height-observer"))
    }

    func testFullDocumentStaysOnLightPaperInDarkAppearance() {
        // MR-0001: authored white pages rendered with inherited #FAFAFA text in Dark appearance.
        let doc = MorphInlineHTMLDocument.build(html: quoteDocument, isDark: true, isSVG: false)
        XCTAssertTrue(doc.contains("color-scheme: light"))
        XCTAssertFalse(doc.contains("color-scheme: dark"))
        XCTAssertFalse(doc.contains("#FAFAFA;\n  font-family"))
        XCTAssertTrue(doc.contains("--foreground: #161616;"))
    }

    func testFullDocumentThemeIsInjectedBeforeAuthorStylesWithZeroSpecificity() throws {
        let doc = MorphInlineHTMLDocument.build(html: quoteDocument, isDark: true, isSVG: false)
        let tokens = try XCTUnwrap(doc.range(of: "anymorph-theme-tokens"))
        let authorStyle = try XCTUnwrap(doc.range(of: "body { background: #e9e9e9; }"))
        XCTAssertLessThan(tokens.lowerBound, authorStyle.lowerBound, "author CSS must cascade after injected defaults")
        XCTAssertTrue(doc.contains(":where(html)"))
        XCTAssertFalse(doc.contains("html, body {\n  margin: 0;"), "authored layout must not be overridden")
    }

    func testFullDocumentHeightScriptIsAppendedBeforeBodyClose() throws {
        let doc = MorphInlineHTMLDocument.build(html: quoteDocument, isDark: false, isSVG: false)
        let script = try XCTUnwrap(doc.range(of: "anymorph-height-observer"))
        let bodyClose = try XCTUnwrap(doc.range(of: "</body>", options: .backwards))
        XCTAssertLessThan(script.lowerBound, bodyClose.lowerBound)
        XCTAssertEqual(doc.components(separatedBy: "anymorph-theme-tokens").count, 2)
    }

    func testFullDocumentDeclaringDarkSupportGetsDarkTokens() {
        let html = """
        <!doctype html><html><head><style>
        @media (prefers-color-scheme: dark) { body { background: #111; color: #eee; } }
        </style></head><body>hi</body></html>
        """
        XCTAssertTrue(MorphInlineHTMLDocument.declaresDarkSupport(html))
        let doc = MorphInlineHTMLDocument.build(html: html, isDark: true, isSVG: false)
        XCTAssertTrue(doc.contains("color-scheme: dark"))

        let meta = "<html><head><meta name=\"color-scheme\" content=\"light dark\"></head><body></body></html>"
        XCTAssertEqual(MorphInlineHTMLDocument.fullDocumentPalette(html: meta, isDark: true), .dark)
        XCTAssertEqual(MorphInlineHTMLDocument.fullDocumentPalette(html: meta, isDark: false), .light)
        XCTAssertFalse(MorphInlineHTMLDocument.declaresDarkSupport(quoteDocument))
    }

    func testHeadLookupIgnoresHeaderElementAndHandlesAttributes() throws {
        let html = "<html><body><header>top</header><p>x</p></body></html>"
        XCTAssertNil(MorphInlineHTMLDocument.openingTagStart(named: "head", in: html))
        let doc = MorphInlineHTMLDocument.build(html: html, isDark: false, isSVG: false)
        let head = try XCTUnwrap(doc.range(of: "<head><style id=\"anymorph-theme-tokens\">"))
        let body = try XCTUnwrap(doc.range(of: "<body>"))
        XCTAssertLessThan(head.lowerBound, body.lowerBound)
        XCTAssertTrue(doc.contains("<header>top</header>"))

        let withAttrs = "<html><head data-x=\"1\"><title>t</title></head><body></body></html>"
        let built = MorphInlineHTMLDocument.build(html: withAttrs, isDark: false, isSVG: false)
        let injected = try XCTUnwrap(built.range(of: "anymorph-theme-tokens"))
        let title = try XCTUnwrap(built.range(of: "<title>"))
        XCTAssertLessThan(injected.lowerBound, title.lowerBound)
    }

    func testIsFullDocument() {
        XCTAssertTrue(MorphInlineHTMLDocument.isFullDocument("<!doctype html><p>x</p>"))
        XCTAssertTrue(MorphInlineHTMLDocument.isFullDocument("<HTML lang=\"ko\"><body></body></HTML>"))
        XCTAssertFalse(MorphInlineHTMLDocument.isFullDocument("<div class=\"html-chart\">x</div>"))
        XCTAssertFalse(MorphInlineHTMLDocument.isFullDocument("<htmlish>x</htmlish>"))
    }

    func testSVGUsesAppearanceTheme() {
        let doc = MorphInlineHTMLDocument.build(html: "<svg></svg>", isDark: true, isSVG: true)
        XCTAssertTrue(doc.contains("data-theme=\"dark\""))
        XCTAssertTrue(doc.contains("<svg></svg>"))
    }

    func testLightMutedForegroundMeetsBodyTextContrast() {
        // Muted text matches the app's light tertiary ink (62%), 4.5:1 or better on both `--background` and `--muted`.
        let css = MorphInlineHTMLDocument.tokensCSS(palette: .light)
        XCTAssertTrue(css.contains("--muted-foreground: rgba(22, 22, 22, 0.62);"))
        XCTAssertTrue(MorphInlineHTMLDocument.tokensCSS(palette: .dark).contains("--muted-foreground: rgba(250, 250, 250, 0.56);"))
    }
}
