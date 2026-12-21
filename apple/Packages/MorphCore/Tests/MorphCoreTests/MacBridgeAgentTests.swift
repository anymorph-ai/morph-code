import XCTest
@testable import MorphCore

final class MacBridgeAgentTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/dev")

    func testAgentKeepsTheDaemonRunningApartFromTheApp() throws {
        let data = try MacBridgeAgent.plistData(binaryPath: "/Users/dev/.local/bin/morphcode", path: "/usr/bin:/bin", home: home)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, "ai.anymorph.morphcode.daemon")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/Users/dev/.local/bin/morphcode", "bridge", "--listen", "127.0.0.1:4415"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        let env = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(env["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(env["HOME"], "/Users/dev")
        XCTAssertEqual(plist["StandardErrorPath"] as? String, "/Users/dev/.morph-code/daemon.log")
        XCTAssertEqual(MacBridgeAgent.installedProgram(plist: data), "/Users/dev/.local/bin/morphcode")
        XCTAssertEqual(MacBridgeAgent.plistURL(home: home).path, "/Users/dev/Library/LaunchAgents/ai.anymorph.morphcode.daemon.plist")
    }

    func testSearchPathPutsTheShellPathFirstWithoutRepeats() {
        let path = MacBridgeAgent.searchPath(
            shellPath: "/Users/dev/.bun/bin:/opt/homebrew/bin:/usr/bin",
            binaryPath: "/Users/dev/.local/bin/morphcode",
            home: home
        )
        XCTAssertEqual(
            path,
            "/Users/dev/.bun/bin:/opt/homebrew/bin:/usr/bin:/Users/dev/.local/bin:/Users/dev/.local/share/mise/shims:/Users/dev/go/bin:/Users/dev/.cargo/bin:/usr/local/bin:/bin:/usr/sbin:/sbin"
        )
    }

    func testSearchPathWithoutAShellPathUsesTheInstallFolders() {
        let path = MacBridgeAgent.searchPath(shellPath: nil, binaryPath: "/opt/homebrew/bin/morphcode", home: home)
        XCTAssertEqual(path, "/opt/homebrew/bin:/Users/dev/.local/bin:/Users/dev/.local/share/mise/shims:/Users/dev/go/bin:/Users/dev/.cargo/bin:/Users/dev/.bun/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    }

    func testInstalledProgramReadsProgramOrNothing() throws {
        let program = try PropertyListSerialization.data(fromPropertyList: ["Label": "x", "Program": "/bin/morphcode"], format: .xml, options: 0)
        XCTAssertEqual(MacBridgeAgent.installedProgram(plist: program), "/bin/morphcode")
        XCTAssertNil(MacBridgeAgent.installedProgram(plist: Data("not a plist".utf8)))
    }

    func testBundledBinaryPreferredOnlyFromInstalledApplicationsFolder() {
        let installedBundle = URL(fileURLWithPath: "/Applications/Morph Code.app")
        let userInstalledBundle = URL(fileURLWithPath: "/Users/dev/Applications/Morph Code.app")
        let derivedDataBundle = URL(fileURLWithPath: "/Users/dev/Library/Developer/Xcode/DerivedData/MorphCode/Build/Products/Debug/Morph Code.app")

        XCTAssertTrue(MacBridgeAgent.isStableBundleLocation(installedBundle, home: home))
        XCTAssertTrue(MacBridgeAgent.isStableBundleLocation(userInstalledBundle, home: home))
        XCTAssertFalse(MacBridgeAgent.isStableBundleLocation(derivedDataBundle, home: home))

        let installedCandidates = MacBridgeAgent.binaryCandidates(home: home, bundleURL: installedBundle)
        XCTAssertEqual(installedCandidates.first, "/Applications/Morph Code.app/Contents/Helpers/morphcode")
        XCTAssertTrue(installedCandidates.contains("/Users/dev/.local/bin/morphcode"))

        let devCandidates = MacBridgeAgent.binaryCandidates(home: home, bundleURL: derivedDataBundle)
        XCTAssertEqual(devCandidates.first, "/Users/dev/.local/bin/morphcode")
        XCTAssertFalse(devCandidates.contains(derivedDataBundle.appendingPathComponent("Contents/Helpers/morphcode").path))

        let directCandidates = MacBridgeAgent.directProcessBinaryCandidates(home: home, bundleURL: derivedDataBundle)
        XCTAssertEqual(directCandidates.first, "/Users/dev/.local/bin/morphcode")
        XCTAssertEqual(directCandidates.last, derivedDataBundle.appendingPathComponent("Contents/Helpers/morphcode").path)
    }

    func testShouldUpgradeBundledBridgeWhenProgramOrStampChanges() {
        let bundled = "/Applications/Morph Code.app/Contents/Helpers/morphcode"
        XCTAssertTrue(
            MacBridgeAgent.shouldUpgradeBundledBridge(
                existingProgram: "/Users/dev/.local/bin/morphcode",
                bundledBinary: bundled,
                currentStamp: "1000:1700000000",
                storedStamp: "1000:1700000000"
            )
        )
        XCTAssertTrue(
            MacBridgeAgent.shouldUpgradeBundledBridge(
                existingProgram: bundled,
                bundledBinary: bundled,
                currentStamp: "1000:1700000123",
                storedStamp: "1000:1700000000"
            )
        )
        XCTAssertFalse(
            MacBridgeAgent.shouldUpgradeBundledBridge(
                existingProgram: bundled,
                bundledBinary: bundled,
                currentStamp: "1000:1700000000",
                storedStamp: "1000:1700000000"
            )
        )
    }
}
