import Foundation
import XCTest
@testable import MorphCore

final class CodePreviewModelsTests: XCTestCase {
    func testDecodesPreviewStatusResponseWithPresetsAndSession() throws {
        let json = """
        {
          "presets": [
            {
              "id": "dashboard-design",
              "name": "Dashboard (Design Light)",
              "cwd": "apps/dashboard",
              "command": "pnpm run dev:design -- --port {{port}}",
              "buildCommand": "pnpm run build",
              "distDir": "dist",
              "path": "/w/anymorph/visibility?preview=mock",
              "mode": "dev",
              "source": "morph.json"
            }
          ],
          "defaultPreset": "dashboard-design",
          "session": {
            "id": "prev-1",
            "projectId": "proj-1",
            "threadId": "th-1",
            "cwd": "/tmp/repo/apps/dashboard",
            "presetId": "dashboard-design",
            "presetName": "Dashboard (Design Light)",
            "mode": "dev",
            "state": "ready",
            "url": "http://127.0.0.1:51234/w/anymorph/visibility?preview=mock",
            "baseUrl": "http://127.0.0.1:51234",
            "path": "/w/anymorph/visibility?preview=mock",
            "port": 51234,
            "pid": 4242,
            "rssBytes": 192937984,
            "idleTimeoutSeconds": 600
          }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(CodePreviewStatusResponse.self, from: json)
        XCTAssertEqual(decoded.presets.count, 1)
        XCTAssertEqual(decoded.defaultPreset, "dashboard-design")
        XCTAssertTrue(decoded.presets[0].supportsDevMode)
        XCTAssertTrue(decoded.presets[0].supportsStaticMode)
        XCTAssertEqual(decoded.session?.state, .ready)
        XCTAssertEqual(decoded.session?.mode, .dev)
        XCTAssertEqual(decoded.session?.formattedMemory, "184 MB")
        XCTAssertEqual(decoded.session?.worktree, false)
        XCTAssertTrue(decoded.sessions.isEmpty)
        XCTAssertEqual(decoded.liveDevCount, 0)
    }

    func testDecodesMultiSessionPoolStatusResponseAndSleepingState() throws {
        let json = """
        {
          "presets": [],
          "session": {
            "id": "prev-sleep",
            "projectId": "proj-1",
            "threadId": "th-sleep",
            "branch": "feat/mobile-cards",
            "worktree": true,
            "cwd": "/tmp/wt-mobile/apps/dashboard",
            "presetId": "dashboard-design",
            "presetName": "Dashboard (Design Light)",
            "mode": "dev",
            "state": "sleeping",
            "url": "http://127.0.0.1:52104/w/anymorph/visibility?preview=mock",
            "baseUrl": "http://127.0.0.1:52104",
            "port": 52104,
            "pid": 0,
            "rssBytes": 0
          },
          "sessions": [
            {
              "id": "prev-live-1",
              "projectId": "proj-1",
              "threadId": "th-1",
              "branch": "feat/site-audit",
              "worktree": true,
              "cwd": "/tmp/wt-1/apps/dashboard",
              "presetId": "dashboard-design",
              "presetName": "Dashboard (Design Light)",
              "mode": "dev",
              "state": "ready",
              "url": "http://127.0.0.1:52101/w/anymorph/visibility?preview=mock",
              "baseUrl": "http://127.0.0.1:52101",
              "port": 52101,
              "pid": 1111,
              "rssBytes": 199229440
            },
            {
              "id": "prev-sleep",
              "projectId": "proj-1",
              "threadId": "th-sleep",
              "branch": "feat/mobile-cards",
              "worktree": true,
              "cwd": "/tmp/wt-mobile/apps/dashboard",
              "presetId": "dashboard-design",
              "presetName": "Dashboard (Design Light)",
              "mode": "dev",
              "state": "sleeping",
              "url": "http://127.0.0.1:52104/w/anymorph/visibility?preview=mock",
              "baseUrl": "http://127.0.0.1:52104",
              "port": 52104,
              "pid": 0,
              "rssBytes": 0
            }
          ],
          "liveDevCount": 1,
          "maxLiveDevSlots": 3,
          "totalRssBytes": 199229440
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(CodePreviewStatusResponse.self, from: json)
        XCTAssertEqual(decoded.liveDevCount, 1)
        XCTAssertEqual(decoded.maxLiveDevSlots, 3)
        XCTAssertEqual(decoded.totalRssBytes, 199_229_440)
        XCTAssertEqual(decoded.sessions.count, 2)
        XCTAssertEqual(decoded.session?.state, .sleeping)
        XCTAssertEqual(decoded.session?.state.isActive, false)
        XCTAssertEqual(decoded.session?.state.isAvailable, true)
        XCTAssertEqual(decoded.session?.branch, "feat/mobile-cards")
        XCTAssertEqual(decoded.session?.worktree, true)
        XCTAssertEqual(decoded.session?.formattedMemory, "0 MB")
        XCTAssertEqual(decoded.sessions[0].branch, "feat/site-audit")
        XCTAssertEqual(decoded.sessions[0].formattedMemory, "190 MB")
    }

    func testStaticReadySessionReportsNearZeroMemory() {
        let session = CodePreviewSession(
            id: "prev-2",
            projectId: "proj-1",
            cwd: "/tmp/repo",
            presetId: "auto:static",
            presetName: "Static HTML",
            mode: .static,
            state: .ready,
            url: "http://127.0.0.1:51235",
            baseUrl: "http://127.0.0.1:51235",
            port: 51235,
            pid: 0,
            rssBytes: 0
        )
        XCTAssertEqual(session.formattedMemory, "~0 MB")
        XCTAssertEqual(CodePreviewSession.formatBytes(1_288_490_189), "1.2 GB")
    }

    func testWindowTargetEqualityAndCoding() throws {
        let target = CodePreviewWindowTarget(tabId: "browser-1", projectId: "proj-1", threadId: "th-1")
        let data = try JSONEncoder().encode(target)
        let roundTrip = try JSONDecoder().decode(CodePreviewWindowTarget.self, from: data)
        XCTAssertEqual(roundTrip, target)
    }

    func testDecodesPreviewOpenStreamEvent() throws {
        let json = """
        {
          "type": "preview_open",
          "threadId": "cth-99",
          "preview": {
            "id": "prev-99",
            "projectId": "proj-anymorph",
            "threadId": "cth-99",
            "cwd": "/Users/dev/anymorph-monorepo/apps/dashboard",
            "presetId": "dashboard-design",
            "presetName": "Dashboard (Design Light)",
            "mode": "dev",
            "state": "ready",
            "url": "http://127.0.0.1:52001/w/anymorph/visibility?preview=mock",
            "baseUrl": "http://127.0.0.1:52001",
            "path": "/w/anymorph/visibility?preview=mock",
            "port": 52001,
            "pid": 8888,
            "rssBytes": 160432128
          },
          "timestamp": "2026-12-16T14:50:00Z"
        }
        """.data(using: .utf8)!

        let event = try JSONDecoder().decode(CodeStreamEvent.self, from: json)
        XCTAssertEqual(event.type, "preview_open")
        XCTAssertEqual(event.threadId, "cth-99")
        XCTAssertEqual(event.preview?.id, "prev-99")
        XCTAssertEqual(event.preview?.state, .ready)
        XCTAssertEqual(event.preview?.url, "http://127.0.0.1:52001/w/anymorph/visibility?preview=mock")
    }
}
