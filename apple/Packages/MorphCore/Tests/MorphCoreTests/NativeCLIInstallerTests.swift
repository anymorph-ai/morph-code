import XCTest
@testable import MorphCore

final class NativeCLIInstallerTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.ko) { super.invokeTest() }
    }

    func testFindInstalledBinaryDetectsExecutableAndIgnoresDirectoriesOrNonExecutables() throws {
        let tempHome = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("morph-cli-test-\(UUID().uuidString)")
        let localBin = tempHome.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Initially missing in isolated temp home (using empty searchPath so host PATH doesn't leak).
        XCTAssertNil(NativeCLIInstaller.findInstalledBinary(for: .agy, home: tempHome, searchPath: localBin.path, includeSystemDirs: false))

        // Directory with the same name must be ignored.
        let dirNamedAgy = localBin.appendingPathComponent("agy")
        try FileManager.default.createDirectory(at: dirNamedAgy, withIntermediateDirectories: true)
        XCTAssertNil(NativeCLIInstaller.findInstalledBinary(for: .agy, home: tempHome, searchPath: localBin.path, includeSystemDirs: false))
        try FileManager.default.removeItem(at: dirNamedAgy)

        // Non-executable file must be ignored.
        try Data("#!/bin/sh\n".utf8).write(to: dirNamedAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dirNamedAgy.path)
        XCTAssertNil(NativeCLIInstaller.findInstalledBinary(for: .agy, home: tempHome, searchPath: localBin.path, includeSystemDirs: false))

        // Executable file is found.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dirNamedAgy.path)
        XCTAssertEqual(
            NativeCLIInstaller.findInstalledBinary(for: .agy, home: tempHome, searchPath: localBin.path, includeSystemDirs: false),
            dirNamedAgy.path
        )
        XCTAssertEqual(
            NativeCLIInstaller.missingTools(home: tempHome, searchPath: localBin.path, includeSystemDirs: false),
            [.claude, .codex]
        )
    }

    func testSearchPathPrefersUserExistingInstallOverLocalBin() throws {
        let tempHome = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("morph-cli-test-\(UUID().uuidString)")
        let customBin = tempHome.appendingPathComponent("custom/bin")
        let localBin = tempHome.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: customBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let customClaude = customBin.appendingPathComponent("claude")
        let localClaude = localBin.appendingPathComponent("claude")
        for url in [customClaude, localClaude] {
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        XCTAssertEqual(
            NativeCLIInstaller.findInstalledBinary(for: .claude, home: tempHome, searchPath: customBin.path, includeSystemDirs: false),
            customClaude.path
        )
    }

    func testInstallScriptsUseOfficialInstallersAndNonInteractiveLocalBin() {
        let agyScript = NativeCLIInstaller.installScript(for: .agy)
        XCTAssertTrue(agyScript.contains("https://antigravity.google/cli/install.sh"))
        XCTAssertTrue(agyScript.contains("-d \"$LOCAL_BIN\""))
        XCTAssertTrue(agyScript.contains("mkdir -p \"$LOCAL_BIN\""))

        let claudeScript = NativeCLIInstaller.installScript(for: .claude)
        XCTAssertTrue(claudeScript.contains("https://claude.ai/install.sh"))
        XCTAssertTrue(claudeScript.contains("/bin/bash \"$tmp\""))

        let codexScript = NativeCLIInstaller.installScript(for: .codex)
        XCTAssertTrue(codexScript.contains("https://chatgpt.com/codex/install.sh"))
        XCTAssertTrue(codexScript.contains("CODEX_NON_INTERACTIVE=1"))
        XCTAssertTrue(codexScript.contains("CODEX_INSTALL_DIR=\"$LOCAL_BIN\""))
    }

    func testInstallEnvironmentIncludesLocalBinAndNonInteractiveFlags() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let env = NativeCLIInstaller.installEnvironment(home: home, shellPath: "/usr/bin:/bin")
        XCTAssertEqual(env["HOME"], "/Users/tester")
        XCTAssertEqual(env["LOCAL_BIN"], "/Users/tester/.local/bin")
        XCTAssertEqual(env["CI"], "1")
        XCTAssertEqual(env["NO_COLOR"], "1")
        XCTAssertTrue((env["PATH"] ?? "").contains("/Users/tester/.local/bin"))
    }

    func testSummarizeFailureExtractsLastNonEmptyLine() {
        let msg = NativeCLIInstaller.summarizeFailure(exitCode: 22, output: "\nDownloading...\ncurl: (22) 404 Not Found\n\n")
        XCTAssertEqual(msg, "설치 실패 (exit 22): curl: (22) 404 Not Found")
        XCTAssertEqual(NativeCLIInstaller.summarizeFailure(exitCode: 1, output: "   \n"), "설치 실패 (exit 1)")
    }
}
