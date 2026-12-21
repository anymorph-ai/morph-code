import Foundation
import XCTest
@testable import MorphCore

final class MacWindowPlacementPolicyTests: XCTestCase {
    private let display1 = MacDisplayDescriptor(
        uuid: "0C87446C-FB16-45A7-A111-AEDC226360EE",
        displayID: 2,
        frame: MacWindowRect(x: 0, y: 0, width: 2560, height: 1440),
        visibleFrame: MacWindowRect(x: 0, y: 0, width: 2560, height: 1410)
    )

    private let display2 = MacDisplayDescriptor(
        uuid: "746CED87-D628-4ED3-8462-3F5B76CAAB67",
        displayID: 1,
        frame: MacWindowRect(x: 2560, y: 0, width: 2560, height: 1440),
        visibleFrame: MacWindowRect(x: 2560, y: 0, width: 2560, height: 1410)
    )

    func testRestoresDisplay1FrameEvenWhenDisplay2IsActive() {
        let savedFrame = MacWindowRect(x: 238, y: 111, width: 2051, height: 1108)
        let snapshot = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: savedFrame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil,
                now: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )

        // Even if screens are ordered differently or Display 2 is active, UUID pins back to Display 1.
        let restored = MacWindowPlacementPolicy.resolveRestoredFrame(
            from: snapshot,
            screens: [display2, display1]
        )
        XCTAssertEqual(restored, savedFrame)
    }

    func testRestoresDisplay2FrameForIdenticalDualDisplays() {
        let savedFrame = MacWindowRect(x: 2798, y: 111, width: 2051, height: 1108)
        let snapshot = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: savedFrame,
                screen: display2,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        let restored = MacWindowPlacementPolicy.resolveRestoredFrame(
            from: snapshot,
            screens: [display1, display2]
        )
        XCTAssertEqual(restored, savedFrame)
    }

    func testTracksDisplayWhenPhysicalArrangementShifts() {
        let savedFrame = MacWindowRect(x: 238, y: 111, width: 2051, height: 1108)
        let snapshot = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: savedFrame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        // Display 1 was moved to the left of Display 2 (negative X coordinates) and shrunk slightly.
        let shiftedDisplay1 = MacDisplayDescriptor(
            uuid: display1.uuid,
            displayID: 99,
            frame: MacWindowRect(x: -1920, y: 0, width: 1920, height: 1080),
            visibleFrame: MacWindowRect(x: -1920, y: 0, width: 1920, height: 1050)
        )
        let shiftedDisplay2 = MacDisplayDescriptor(
            uuid: display2.uuid,
            displayID: 2, // Recycled displayID must not hijack Display 1's UUID match.
            frame: MacWindowRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: MacWindowRect(x: 0, y: 0, width: 2560, height: 1410)
        )

        let restored = try! XCTUnwrap(
            MacWindowPlacementPolicy.resolveRestoredFrame(
                from: snapshot,
                screens: [shiftedDisplay2, shiftedDisplay1]
            )
        )

        // Fits cleanly within shiftedDisplay1's visibleFrame, never jumping to shiftedDisplay2.
        XCTAssertGreaterThanOrEqual(restored.minX, shiftedDisplay1.visibleFrame.minX)
        XCTAssertLessThanOrEqual(restored.maxX, shiftedDisplay1.visibleFrame.maxX)
        XCTAssertGreaterThanOrEqual(restored.minY, shiftedDisplay1.visibleFrame.minY)
        XCTAssertLessThanOrEqual(restored.maxY, shiftedDisplay1.visibleFrame.maxY)
        XCTAssertEqual(restored.width, 1920)
        XCTAssertEqual(restored.height, 1050)
    }

    func testReturnsNilWhenSavedExternalDisplayIsDisconnected() {
        let savedFrame = MacWindowRect(x: 2798, y: 111, width: 2051, height: 1108)
        let snapshot = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: savedFrame,
                screen: display2,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        // Only Display 1 remains connected; Display 2 was unplugged.
        let restored = MacWindowPlacementPolicy.resolveRestoredFrame(
            from: snapshot,
            screens: [display1]
        )
        XCTAssertNil(restored)
    }

    func testFallsBackToScreenGeometryWhenDisplayUUIDChangesAfterReconnect() {
        let savedFrame = MacWindowRect(x: 2798, y: 111, width: 2051, height: 1108)
        let snapshot = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: savedFrame,
                screen: display2,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        let reconnectedDisplay2 = MacDisplayDescriptor(
            uuid: "NEW-UUID-AFTER-DOCK-RECONNECT",
            displayID: 15,
            frame: display2.frame,
            visibleFrame: display2.visibleFrame
        )
        let restored = MacWindowPlacementPolicy.resolveRestoredFrame(
            from: snapshot,
            screens: [display1, reconnectedDisplay2]
        )
        XCTAssertEqual(restored, savedFrame)
    }

    func testFullScreenCapturePreservesPreviousWindowedSizeOnSameDisplay() {
        let normalFrame = MacWindowRect(x: 238, y: 111, width: 1600, height: 1000)
        let previous = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: normalFrame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        let fullScreenCaptured = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: display1.frame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: true,
                isMiniaturized: false,
                previousSnapshot: previous
            )
        )
        XCTAssertEqual(fullScreenCaptured.frame, normalFrame)
        XCTAssertEqual(fullScreenCaptured.screenUUID, display1.uuid)
        XCTAssertTrue(fullScreenCaptured.isFullScreen)
    }

    func testFullScreenCaptureOnOtherDisplayCentersWindowedSizeOnNewDisplay() {
        let normalFrame = MacWindowRect(x: 238, y: 111, width: 1600, height: 1000)
        let previous = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: normalFrame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        let fullScreenOnDisplay2 = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: display2.frame,
                screen: display2,
                screens: [display1, display2],
                isFullScreen: true,
                isMiniaturized: false,
                previousSnapshot: previous
            )
        )
        XCTAssertEqual(fullScreenOnDisplay2.screenUUID, display2.uuid)
        XCTAssertEqual(fullScreenOnDisplay2.frame.width, 1600)
        XCTAssertEqual(fullScreenOnDisplay2.frame.height, 1000)
        XCTAssertGreaterThanOrEqual(fullScreenOnDisplay2.frame.minX, display2.visibleFrame.minX)
        XCTAssertLessThanOrEqual(fullScreenOnDisplay2.frame.maxX, display2.visibleFrame.maxX)
    }

    func testMiniaturizedCaptureKeepsPreviousSnapshotUnchanged() {
        let normalFrame = MacWindowRect(x: 238, y: 111, width: 1600, height: 1000)
        let previous = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: normalFrame,
                screen: display1,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )

        let result = MacWindowPlacementPolicy.captureSnapshot(
            frame: MacWindowRect(x: 0, y: 0, width: 100, height: 100),
            screen: nil,
            screens: [display1, display2],
            isFullScreen: false,
            isMiniaturized: true,
            previousSnapshot: previous
        )
        XCTAssertEqual(result, previous)
    }

    func testCaptureResolvesScreenByIntersectionWhenWindowScreenIsNil() {
        let frameOnDisplay2 = MacWindowRect(x: 2798, y: 111, width: 1600, height: 1000)
        let captured = try! XCTUnwrap(
            MacWindowPlacementPolicy.captureSnapshot(
                frame: frameOnDisplay2,
                screen: nil,
                screens: [display1, display2],
                isFullScreen: false,
                isMiniaturized: false,
                previousSnapshot: nil
            )
        )
        XCTAssertEqual(captured.screenUUID, display2.uuid)
    }

    func testBestScreenSelectsLargestOverlapForClamping() {
        // Window straddles Display 1 and Display 2, with 80% on Display 2.
        let frame = MacWindowRect(x: 2360, y: 100, width: 1000, height: 800)
        let best = MacWindowPlacementPolicy.bestScreen(for: frame, in: [display1, display2])
        XCTAssertEqual(best?.uuid, display2.uuid)
    }

    func testClampedFrameIfNeededOnlyClampsWhenExceedingTargetVisibleScreen() {
        let narrowVisible = MacWindowRect(x: 0, y: 0, width: 1024, height: 740)
        let oversized = MacWindowRect(x: 100, y: 20, width: 1180, height: 780)
        let clamped = try! XCTUnwrap(
            MacWindowPlacementPolicy.clampedFrameIfNeeded(
                frame: oversized,
                minWidth: 640,
                minHeight: 560,
                visibleFrame: narrowVisible
            )
        )
        XCTAssertEqual(clamped.width, 1024)
        XCTAssertEqual(clamped.height, 740)
        XCTAssertEqual(clamped.x, 0)
        XCTAssertEqual(clamped.y, 0)

        let fitting = MacWindowRect(x: 238, y: 111, width: 2051, height: 1108)
        XCTAssertNil(
            MacWindowPlacementPolicy.clampedFrameIfNeeded(
                frame: fitting,
                minWidth: 640,
                minHeight: 560,
                visibleFrame: display1.visibleFrame
            )
        )
    }

    func testNeedsFrameAdjustmentRespectsTolerance() {
        let target = MacWindowRect(x: 238, y: 111, width: 2051, height: 1108)
        let withinTolerance = MacWindowRect(x: 239, y: 110, width: 2051, height: 1108)
        let jumpedToDisplay2 = MacWindowRect(x: 2798, y: 111, width: 2051, height: 1108)

        XCTAssertFalse(MacWindowPlacementPolicy.needsFrameAdjustment(current: withinTolerance, target: target))
        XCTAssertTrue(MacWindowPlacementPolicy.needsFrameAdjustment(current: jumpedToDisplay2, target: target))
    }

    func testUserDefaultsRoundTripInIsolatedSuite() {
        let suiteName = "ai.anymorph.morph.tests.windowPlacement.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let snapshot = MacWindowPlacementSnapshot(
            frame: MacWindowRect(x: 238, y: 111, width: 2051, height: 1108),
            screenUUID: display1.uuid,
            screenDisplayID: display1.displayID,
            screenFrame: display1.frame,
            screenVisibleFrame: display1.visibleFrame,
            isFullScreen: false,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        XCTAssertNil(MacWindowPlacementPolicy.loadSnapshot(from: defaults))
        MacWindowPlacementPolicy.saveSnapshot(snapshot, to: defaults)
        XCTAssertEqual(MacWindowPlacementPolicy.loadSnapshot(from: defaults), snapshot)
    }
}
