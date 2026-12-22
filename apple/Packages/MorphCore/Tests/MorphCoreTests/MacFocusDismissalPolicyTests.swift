import XCTest
@testable import MorphCore

final class MacFocusDismissalPolicyTests: XCTestCase {
    // MARK: - MacFocusDismissalPolicy

    func testDismissesEditableTextInputOnNonFocusableContentClick() {
        let decision = MacFocusDismissalPolicy.decide(.init(
            firstResponder: .editableTextInput,
            hitTarget: .nonFocusableContent
        ))
        XCTAssertEqual(decision, .dismissFocus)
    }

    func testKeepsFocusWhenClickingInsideActiveInputOrPreserveRegion() {
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                firstResponder: .editableTextInput,
                hitTarget: .activeTextInput
            )),
            .keepFocus
        )
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                firstResponder: .editableTextInput,
                hitTarget: .activeInputPreserveRegion
            )),
            .keepFocus
        )
    }

    func testLeavesFocusTransferToOtherFocusableControlsAndTitlebar() {
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                firstResponder: .editableTextInput,
                hitTarget: .otherFocusableControl
            )),
            .keepFocus
        )
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                firstResponder: .editableTextInput,
                hitTarget: .outsideContent
            )),
            .keepFocus
        )
    }

    func testIgnoresNonPrimaryClicksInactiveWindowsDropdownsAndNonActivatingPanels() {
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                isLeftMouseDown: false,
                firstResponder: .editableTextInput,
                hitTarget: .nonFocusableContent
            )),
            .keepFocus
        )
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                isWindowKey: false,
                firstResponder: .editableTextInput,
                hitTarget: .nonFocusableContent
            )),
            .keepFocus
        )
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                isDropdownOpen: true,
                firstResponder: .editableTextInput,
                hitTarget: .nonFocusableContent
            )),
            .keepFocus
        )
        XCTAssertEqual(
            MacFocusDismissalPolicy.decide(.init(
                isNonActivatingPanel: true,
                firstResponder: .editableTextInput,
                hitTarget: .nonFocusableContent
            )),
            .keepFocus
        )
    }

    func testDoesNotDismissNonEditableTextOrOtherResponders() {
        for responder: MacFocusDismissalPolicy.FirstResponderKind in [.none, .nonEditableText, .otherInteractive] {
            XCTAssertEqual(
                MacFocusDismissalPolicy.decide(.init(
                    firstResponder: responder,
                    hitTarget: .nonFocusableContent
                )),
                .keepFocus,
                "Unexpected dismissal for responder \(responder)"
            )
        }
    }

    // MARK: - MacComposerFocusSync

    func testProgrammaticFocusAndBlurTransitions() {
        var sync = MacComposerFocusSync()

        // Programmatic false -> true requests becomeFirstResponder once.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
        XCTAssertTrue(sync.desiredFocus)

        // Repeated update before async makeFirstResponder completes is a no-op.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .none
        )

        // AppKit confirms firstResponder.
        sync.didBecomeFirstResponder()
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: true),
            .none
        )

        // Programmatic true -> false requests resignFirstResponder.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: false, isEnabled: true, isAttachedToWindow: true, isFirstResponder: true),
            .resignFirstResponder
        )
        XCTAssertFalse(sync.desiredFocus)

        // Repeated update before async resign completes is a no-op.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: false, isEnabled: true, isAttachedToWindow: true, isFirstResponder: true),
            .none
        )
    }

    func testDefersInitialFocusUntilAttachedToWindow() {
        var sync = MacComposerFocusSync()

        // Binding becomes true before view has a window.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: false, isFirstResponder: false),
            .none
        )
        XCTAssertTrue(sync.pendingFocusOnAttach)

        // Once attached to a window, pending focus fires.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
        XCTAssertFalse(sync.pendingFocusOnAttach)
    }

    func testDisablingResignsActiveComposerAndCancelsPendingFocus() {
        var sync = MacComposerFocusSync()
        _ = sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: false, isFirstResponder: false)
        XCTAssertTrue(sync.pendingFocusOnAttach)

        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: false, isAttachedToWindow: true, isFirstResponder: true),
            .resignFirstResponder
        )
        XCTAssertFalse(sync.pendingFocusOnAttach)
        XCTAssertFalse(sync.desiredFocus)
    }

    func testOutsideClickResignFollowedByButtonRefocus() {
        var sync = MacComposerFocusSync()
        _ = sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false)
        sync.didBecomeFirstResponder()

        // Outside click calls makeFirstResponder(nil) -> resignFirstResponder().
        sync.didResignFirstResponder()
        XCTAssertFalse(sync.desiredFocus)

        // Clicking a button (e.g. slash command or mention) sets binding back to true.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
        XCTAssertTrue(sync.desiredFocus)
    }

    func testUserClickIntoComposerDoesNotBounceOut() {
        var sync = MacComposerFocusSync()
        sync.didBecomeFirstResponder()
        XCTAssertTrue(sync.desiredFocus)

        // Binding catches up to true -> no duplicate makeFirstResponder.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: true),
            .none
        )
    }

    func testFailedBecomeFirstResponderAllowsLaterRetry() {
        var sync = MacComposerFocusSync()
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
        sync.didFailBecomeFirstResponder()
        XCTAssertFalse(sync.desiredFocus)

        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
    }

    func testFlippingBindingBeforeAsyncDispatchUpdatesDesiredFocus() {
        var sync = MacComposerFocusSync()
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: true, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .becomeFirstResponder
        )
        XCTAssertTrue(sync.desiredFocus)

        // Binding flips back to false before async block runs -> desiredFocus turns false so async block aborts.
        XCTAssertEqual(
            sync.reconcile(bindingIsFocused: false, isEnabled: true, isAttachedToWindow: true, isFirstResponder: false),
            .none
        )
        XCTAssertFalse(sync.desiredFocus)
    }
}
