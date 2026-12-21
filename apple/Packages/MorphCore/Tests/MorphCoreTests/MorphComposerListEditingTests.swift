import XCTest
@testable import MorphCore

/// `|` marks the caret and `«…»` a selection, in both the input and the expected text.
final class MorphComposerListEditingTests: XCTestCase {
    private typealias Op = (String, NSRange) -> MorphComposerListEditing.Edit?

    private func parse(_ marked: String) -> (String, NSRange) {
        var text = ""
        var caret: Int?
        var start: Int?
        var end: Int?
        for ch in marked {
            switch ch {
            case "|": caret = text.utf16.count
            case "«": start = text.utf16.count
            case "»": end = text.utf16.count
            default: text.append(ch)
            }
        }
        if let start, let end {
            return (text, NSRange(location: start, length: end - start))
        }
        return (text, NSRange(location: caret ?? text.utf16.count, length: 0))
    }

    private func render(_ text: String, _ selection: NSRange) -> String {
        let ns = NSMutableString(string: text)
        if selection.length == 0 {
            ns.insert("|", at: selection.location)
        } else {
            ns.insert("»", at: selection.location + selection.length)
            ns.insert("«", at: selection.location)
        }
        return ns as String
    }

    private func run(_ op: Op, _ marked: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        let (text, selection) = parse(marked)
        guard let edit = op(text, selection) else { return nil }
        let ns = NSMutableString(string: text)
        ns.replaceCharacters(in: edit.range, with: edit.replacement)
        return render(ns as String, edit.selection)
    }

    private let newline: Op = MorphComposerListEditing.newline(in:selection:)
    private let indent: Op = MorphComposerListEditing.indent(in:selection:)
    private let outdent: Op = MorphComposerListEditing.outdent(in:selection:)

    // MARK: Line break

    func testLineBreakContinuesTheList() {
        XCTAssertEqual(run(newline, "1. a|"), "1. a\n2. |")
        XCTAssertEqual(run(newline, "- a|"), "- a\n- |")
        XCTAssertEqual(run(newline, "* a|"), "* a\n* |")
        XCTAssertEqual(run(newline, "+ a|"), "+ a\n+ |")
        XCTAssertEqual(run(newline, "10. a|"), "10. a\n11. |")
        XCTAssertEqual(run(newline, "1) a|"), "1) a\n2) |")
        XCTAssertEqual(run(newline, "3. a|"), "3. a\n4. |")
        XCTAssertEqual(run(newline, "1. 한글 항목|"), "1. 한글 항목\n2. |")
    }

    func testLineBreakStartsAnUncheckedTask() {
        XCTAssertEqual(run(newline, "- [x] a|"), "- [x] a\n- [ ] |")
        XCTAssertEqual(run(newline, "1. [ ] a|"), "1. [ ] a\n2. [ ] |")
    }

    func testLineBreakRenumbersTheItemsAfter() {
        XCTAssertEqual(run(newline, "1. a|\n2. b"), "1. a\n2. |\n3. b")
        XCTAssertEqual(run(newline, "1. a|\n   - x\n2. b"), "1. a\n2. |\n   - x\n3. b")
        XCTAssertEqual(run(newline, "1. a\n   1. b|\n2. c"), "1. a\n   1. b\n   2. |\n2. c")
    }

    func testLineBreakInNestedItemKeepsItsIndent() {
        XCTAssertEqual(run(newline, "1. a\n   - b|"), "1. a\n   - b\n   - |")
    }

    func testLineBreakSplitsTheItemAtTheCaret() {
        XCTAssertEqual(run(newline, "- hello| world"), "- hello\n- |world")
    }

    func testLineBreakInEmptyItemEndsTheList() {
        XCTAssertEqual(run(newline, "1. a\n2. |"), "1. a\n|")
        XCTAssertEqual(run(newline, "- |"), "|")
        XCTAssertEqual(run(newline, "- [ ] |"), "|")
        XCTAssertEqual(run(newline, "1. a\n2. |\n3. b"), "1. a\n|\n3. b")
    }

    func testLineBreakInEmptyNestedItemLiftsIt() {
        XCTAssertEqual(run(newline, "- a\n  - |"), "- a\n- |")
        XCTAssertEqual(run(newline, "1. a\n   1. |"), "1. a\n2. |")
    }

    func testLineBreakLeavesOtherLinesAlone() {
        XCTAssertNil(run(newline, "hello|"))
        XCTAssertNil(run(newline, "|- a"))
        XCTAssertNil(run(newline, "- «a»"))
        XCTAssertNil(run(newline, "1.a|"))
        XCTAssertNil(run(newline, "- a\n  more|"))
        XCTAssertNil(run(newline, "```\n- a|\n```"))
        XCTAssertEqual(run(newline, "```\ncode\n```\n- a|"), "```\ncode\n```\n- a\n- |")
    }

    // MARK: Tab

    func testTabNestsTheItemUnderTheOneAbove() {
        XCTAssertEqual(run(indent, "1. a\n2. b|"), "1. a\n   1. b|")
        XCTAssertEqual(run(indent, "- a\n- b|"), "- a\n  - b|")
        XCTAssertEqual(run(indent, "10. a\n11. b|"), "10. a\n    1. b|")
    }

    func testTabRenumbersTheListsOnBothLevels() {
        XCTAssertEqual(run(indent, "1. a\n2. b|\n3. c"), "1. a\n   1. b|\n2. c")
        XCTAssertEqual(run(indent, "1. a\n   1. x\n2. b|"), "1. a\n   1. x\n   2. b|")
    }

    func testTabMovesTheItemsChildrenWithIt() {
        XCTAssertEqual(run(indent, "- a\n- b|\n  - c"), "- a\n  - b|\n    - c")
    }

    func testTabKeepsTheCaretBeforeTheMarker() {
        XCTAssertEqual(run(indent, "1. a\n|2. b"), "1. a\n   |1. b")
    }

    func testTabOnTheFirstItemIsTakenButChangesNothing() {
        let (text, selection) = parse("- a|")
        let edit = MorphComposerListEditing.indent(in: text, selection: selection)
        XCTAssertNotNil(edit)
        XCTAssertEqual(edit?.changesText, false)
        XCTAssertEqual(edit?.selection, selection)
    }

    func testTabNestsEverySelectedItem() {
        XCTAssertEqual(run(indent, "- a\n- «b\n- c»"), "- a\n  - «b\n  - c»")
    }

    func testTabLeavesOtherLinesAlone() {
        XCTAssertNil(run(indent, "hello|"))
        XCTAssertNil(run(indent, "```\n- a\n- b|\n```"))
    }

    // MARK: Shift-Tab

    func testShiftTabLiftsTheItemALevel() {
        XCTAssertEqual(run(outdent, "- a\n  - b|"), "- a\n- b|")
        XCTAssertEqual(run(outdent, "1. a\n   1. b|"), "1. a\n2. b|")
    }

    func testShiftTabMovesTheItemsChildrenWithIt() {
        XCTAssertEqual(run(outdent, "- a\n  - b|\n    - c"), "- a\n- b|\n  - c")
    }

    func testShiftTabMakesTheFollowingSiblingsItsChildren() {
        XCTAssertEqual(run(outdent, "1. a\n   1. b|\n   2. c\n2. d"), "1. a\n2. b|\n   1. c\n3. d")
    }

    func testShiftTabOnATopLevelItemTakesItOutOfTheList() {
        XCTAssertEqual(run(outdent, "- a|"), "a|")
        XCTAssertEqual(run(outdent, "1. a|"), "a|")
    }

    func testShiftTabLiftsEverySelectedItem() {
        XCTAssertEqual(run(outdent, "- a\n  - «b\n  - c»"), "- a\n- «b\n- c»")
    }

    func testShiftTabLeavesOtherLinesAlone() {
        XCTAssertNil(run(outdent, "hello|"))
        XCTAssertNil(run(outdent, "  indented|"))
    }
}
