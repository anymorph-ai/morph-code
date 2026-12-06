import XCTest
@testable import MorphCore

final class CommonPluginsTests: XCTestCase {
    func testCodeMCPServerConfigEncodesAndDecodesHeadersAndHeaderKeys() throws {
        let server = CodeMCPServerConfig(
            name: "docs-mcp",
            transport: "http",
            url: "https://mcp.example.com/mcp",
            headers: ["Authorization": "Bearer test_secret"],
            headerKeys: ["Authorization"],
            env: ["MODE": "prod"],
            envKeys: ["MODE"],
            enabled: true,
            source: "custom"
        )
        let data = try JSONEncoder().encode(server)
        let decoded = try JSONDecoder().decode(CodeMCPServerConfig.self, from: data)
        XCTAssertEqual(decoded.name, "docs-mcp")
        XCTAssertEqual(decoded.headers?["Authorization"], "Bearer test_secret")
        XCTAssertEqual(decoded.headerKeys, ["Authorization"])
        XCTAssertEqual(decoded.env?["MODE"], "prod")
        XCTAssertEqual(decoded.envKeys, ["MODE"])
    }

    func testCodeMCPServerConfigDecodesLegacyPayloadWithoutHeaders() throws {
        let json = #"{"name":"docs","transport":"stdio","command":"npx","enabled":true}"#
        let decoded = try JSONDecoder().decode(CodeMCPServerConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.name, "docs")
        XCTAssertNil(decoded.headers)
        XCTAssertNil(decoded.headerKeys)
    }
}
