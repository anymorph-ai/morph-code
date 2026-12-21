import XCTest
@testable import MorphCore

final class CodeSlashCommandTests: XCTestCase {
    private func sampleSkills(count: Int) -> [CodeSkillItem] {
        (1...count).map { index in
            CodeSkillItem(
                name: String(format: "custom-skill-%02d", index),
                description: "Custom workflow skill #\(index)",
                source: "project",
                path: "/tmp/skills/custom-skill-\(index)/SKILL.md"
            )
        }
    }

    func testEmptyQueryReturnsAllBuiltInsAndSkillsWithoutCap() {
        let skills = sampleSkills(count: 12)
        let matches = MorphCodeSlashCommand.matching(.query(""), skills: skills)

        XCTAssertEqual(matches.count, MorphCodeSlashCommand.builtIns.count + skills.count)
        XCTAssertGreaterThan(matches.count, 30)
        XCTAssertEqual(matches.first?.command, "/plan")
        XCTAssertEqual(matches.last?.command, "/custom-skill-12")
        XCTAssertTrue(matches.prefix(MorphCodeSlashCommand.builtIns.count).allSatisfy { !$0.isSkill })
        XCTAssertTrue(matches.suffix(skills.count).allSatisfy(\.isSkill))
    }

    func testExplicitLimitStillCapsResults() {
        let skills = sampleSkills(count: 5)
        XCTAssertEqual(
            MorphCodeSlashCommand.matching(.query(""), skills: skills, limit: 5).count,
            5
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.matching(.query(""), skills: skills, limit: 0),
            []
        )
    }

    func testSearchMatchesAllResultsAndRanksPrefixBeforeMentioned() {
        let skills = sampleSkills(count: 12) + [
            CodeSkillItem(name: "deploy-check", description: "Verify plan before deploy", source: "project", path: "/tmp/deploy-check/SKILL.md"),
            CodeSkillItem(name: "planner-extra", description: "Additional planning helper", source: "project", path: "/tmp/planner-extra/SKILL.md"),
        ]

        let skillMatches = MorphCodeSlashCommand.matching(.query("custom-skill"), skills: skills)
        XCTAssertEqual(skillMatches.count, 12)
        XCTAssertEqual(skillMatches.first?.command, "/custom-skill-01")
        XCTAssertEqual(skillMatches.last?.command, "/custom-skill-12")

        let planMatches = MorphCodeSlashCommand.matching(.query("plan"), skills: skills)
        let prefixedEnd = planMatches.lastIndex { $0.command.dropFirst().lowercased().hasPrefix("plan") } ?? -1
        let mentionedStart = planMatches.firstIndex { !$0.command.dropFirst().lowercased().hasPrefix("plan") } ?? planMatches.count
        XCTAssertGreaterThanOrEqual(prefixedEnd, 1)
        XCTAssertLessThan(prefixedEnd, mentionedStart)
        XCTAssertTrue(planMatches.contains { $0.command == "/plan" })
        XCTAssertTrue(planMatches.contains { $0.command == "/planner-extra" })
        XCTAssertTrue(planMatches.contains { $0.command == "/deploy-check" })
    }

    func testDeduplicatesSkillsAndSkipsNamesTakenByBuiltIns() {
        let skills = [
            CodeSkillItem(name: "plan", description: "Should be skipped", source: "project", path: "/tmp/plan/SKILL.md"),
            CodeSkillItem(name: "GOAL", description: "Should be skipped case-insensitively", source: "project", path: "/tmp/goal/SKILL.md"),
            CodeSkillItem(name: "release-check", description: "First release skill", source: "project", path: "/tmp/a/SKILL.md"),
            CodeSkillItem(name: "Release-Check", description: "Duplicate skill", source: "global", path: "/tmp/b/SKILL.md"),
        ]

        let all = MorphCodeSlashCommand.all(skills: skills)
        let skillCommands = all.filter(\.isSkill)
        XCTAssertEqual(skillCommands.count, 1)
        XCTAssertEqual(skillCommands.first?.command, "/release-check")
        XCTAssertEqual(skillCommands.first?.detail, "First release skill")
    }

    func testSideChatFiltersUnsupportedCommandsAndRespectsAvailability() {
        let skills = sampleSkills(count: 3)

        let sideChatMatches = MorphCodeSlashCommand.matching(
            .query(""),
            skills: skills,
            inSideChat: true,
            sideChatAvailable: true
        )
        XCTAssertTrue(sideChatMatches.contains { $0.command == "/plan" })
        XCTAssertTrue(sideChatMatches.contains { $0.command == "/high" })
        XCTAssertTrue(sideChatMatches.contains { $0.command == "/custom-skill-03" })
        XCTAssertFalse(sideChatMatches.contains { $0.command == "/compact" })
        XCTAssertFalse(sideChatMatches.contains { $0.command == "/goal" })
        XCTAssertFalse(sideChatMatches.contains { $0.command == "/side" })

        let mainWithoutSideChat = MorphCodeSlashCommand.matching(
            .query(""),
            skills: skills,
            inSideChat: false,
            sideChatAvailable: false
        )
        XCTAssertFalse(mainWithoutSideChat.contains { $0.command == "/side" || $0.command == "/btw" })
        XCTAssertTrue(mainWithoutSideChat.contains { $0.command == "/goal" })
        XCTAssertTrue(mainWithoutSideChat.contains { $0.command == "/custom-skill-03" })
    }

    func testNonQueryInputsReturnEmpty() {
        let skills = sampleSkills(count: 2)
        XCTAssertEqual(MorphCodeSlashCommand.matching(.none, skills: skills), [])
        XCTAssertEqual(MorphCodeSlashCommand.matching(.awaitingGoal, skills: skills), [])
    }

    func testSideChatQuestionParsing() {
        XCTAssertEqual(MorphCodeSlashCommand.sideChatQuestion("/side why this lock?"), "why this lock?")
        XCTAssertEqual(MorphCodeSlashCommand.sideChatQuestion("  /BTW   check tests  "), "check tests")
        XCTAssertNil(MorphCodeSlashCommand.sideChatQuestion("/side"))
        XCTAssertNil(MorphCodeSlashCommand.sideChatQuestion("/side   "))
        XCTAssertNil(MorphCodeSlashCommand.sideChatQuestion("/sidecar test"))
        XCTAssertNil(MorphCodeSlashCommand.sideChatQuestion("hello /side test"))
    }

    func testHoverGateSuppressesStationaryPointerDuringKeyboardNavigation() {
        var gate = CodeSlashPopoverHoverGate()

        XCTAssertTrue(gate.shouldAcceptHover(x: 100, y: 50))

        gate.beginKeyboardNavigation()
        XCTAssertFalse(gate.shouldAcceptHover(x: 100, y: 50))
        XCTAssertFalse(gate.shouldAcceptHover(x: 100.5, y: 50.5))

        XCTAssertTrue(gate.shouldAcceptHover(x: 104, y: 50))
        XCTAssertTrue(gate.shouldAcceptHover(x: 104, y: 50))
    }

    func testHoverGateWithoutPriorPointerWaitsForActualMovementAfterKeyboardScroll() {
        var gate = CodeSlashPopoverHoverGate()
        gate.beginKeyboardNavigation()

        // First hover fired by a newly scrolled row landing under a stationary cursor establishes baseline only.
        XCTAssertFalse(gate.shouldAcceptHover(x: 120, y: 80))
        XCTAssertFalse(gate.shouldAcceptHover(x: 120.4, y: 80.2))

        // Actual pointer motion unlocks hover immediately.
        XCTAssertTrue(gate.shouldAcceptHover(x: 125, y: 80))

        // Leaving the popover clears the lock so re-entry works on the first event.
        gate.beginKeyboardNavigation()
        gate.pointerExited()
        XCTAssertTrue(gate.shouldAcceptHover(x: 40, y: 20))
    }

    func testPopoverListHeightShrinkWrapsAndCapsAtMaxHeight() {
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverListHeight(measuredContentHeight: 96, itemCount: 3, maxHeight: 280),
            96
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverListHeight(measuredContentHeight: 1120, itemCount: 40, maxHeight: 280),
            280
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverListHeight(measuredContentHeight: 0, itemCount: 2, maxHeight: 280),
            60
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverListHeight(measuredContentHeight: 0, itemCount: 20, maxHeight: 280),
            280
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverListHeight(measuredContentHeight: 0, itemCount: 0, maxHeight: 280),
            0
        )
    }

    func testSkillsLocalizationKeyExistsInEnglishAndKorean() {
        XCTAssertEqual(MorphLocalization.withLanguage(.en) { L("Skills") }, "Skills")
        XCTAssertEqual(MorphLocalization.withLanguage(.ko) { L("Skills") }, "스킬")
    }

    func testBuiltInsAreGroupedContiguouslyBySectionWithUnifiedEffortIcons() {
        let builtIns = MorphCodeSlashCommand.builtIns
        var seenSections: [MorphCodeSlashCommand.Section] = []
        for command in builtIns {
            if seenSections.last != command.section {
                seenSections.append(command.section)
            }
        }
        XCTAssertEqual(seenSections, [.mode, .effort, .thread, .workflows])

        let effortIcons = builtIns.filter { $0.section == .effort }.map(\.icon)
        XCTAssertEqual(effortIcons, [
            "gauge.with.dots.needle.0percent",
            "gauge.with.dots.needle.33percent",
            "gauge.with.dots.needle.50percent",
            "gauge.with.dots.needle.67percent",
            "gauge.with.dots.needle.100percent",
        ])
    }

    func testSectionHeadersGroupWhenBrowsingAndStayFlatWhenSearching() {
        let skills = sampleSkills(count: 3)
        let fullList = MorphCodeSlashCommand.matching(.query(""), skills: skills)
        let fullHeaders = MorphCodeSlashCommand.sectionHeaders(for: fullList, query: "")

        let orderedFull = fullHeaders.sorted { $0.key < $1.key }
        XCTAssertEqual(orderedFull.map(\.value.section), [.mode, .effort, .thread, .workflows, .skills])
        XCTAssertEqual(orderedFull.first?.key, 0)
        XCTAssertEqual(orderedFull.first?.value.showDivider, false)
        XCTAssertTrue(orderedFull.dropFirst().allSatisfy(\.value.showDivider))
        XCTAssertEqual(orderedFull.last?.value.count, 3)

        let sideChatList = MorphCodeSlashCommand.matching(.query(""), skills: skills, inSideChat: true)
        let sideHeaders = MorphCodeSlashCommand.sectionHeaders(for: sideChatList, query: "")
        let orderedSide = sideHeaders.sorted { $0.key < $1.key }
        XCTAssertEqual(orderedSide.map(\.value.section), [.mode, .effort, .skills])
        XCTAssertEqual(orderedSide.first?.value.showDivider, false)
        XCTAssertTrue(orderedSide.dropFirst().allSatisfy(\.value.showDivider))

        let searchedList = MorphCodeSlashCommand.matching(.query("plan"), skills: skills)
        XCTAssertTrue(MorphCodeSlashCommand.sectionHeaders(for: searchedList, query: "plan").isEmpty)
    }

    func testSectionTitlesExistInEnglishAndKorean() {
        MorphLocalization.withLanguage(.en) {
            XCTAssertEqual(MorphCodeSlashCommand.Section.allCases.map(\.title), [
                "Mode", "Effort", "Thread", "Workflows", "Skills",
            ])
        }
        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(MorphCodeSlashCommand.Section.allCases.map(\.title), [
                "모드", "추론 강도", "스레드", "워크플로", "스킬",
            ])
        }
    }

    func testPopoverScrollTargetUsesDistinctRowIDsAndBottomAnchorForLastSkill() {
        let singleSkillList = MorphCodeSlashCommand.matching(.query(""), skills: sampleSkills(count: 1))
        let lastIndex = singleSkillList.count - 1
        let lastSkill = singleSkillList[lastIndex]
        XCTAssertTrue(lastSkill.isSkill)

        // First item scrolls to the top anchor so the leading section header stays visible.
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverScrollTarget(for: singleSkillList, highlightedIndex: 0),
            MorphCodeSlashCommand.PopoverScrollTarget(id: MorphCodeSlashCommand.popoverTopAnchorID, anchor: .top)
        )

        // Middle item targets its distinct row ID (never colliding with ForEach's command.id or section header IDs).
        let middle = singleSkillList[5]
        let middleTarget = MorphCodeSlashCommand.popoverScrollTarget(for: singleSkillList, highlightedIndex: 5)
        XCTAssertEqual(
            middleTarget,
            MorphCodeSlashCommand.PopoverScrollTarget(
                id: MorphCodeSlashCommand.popoverRowID(for: middle.id),
                anchor: .automatic
            )
        )
        XCTAssertNotEqual(middleTarget?.id, middle.id)

        // Last item (including a lone skill immediately under the Skills section header) targets its distinct row ID with .bottom.
        let lastTarget = MorphCodeSlashCommand.popoverScrollTarget(for: singleSkillList, highlightedIndex: lastIndex)
        XCTAssertEqual(
            lastTarget,
            MorphCodeSlashCommand.PopoverScrollTarget(
                id: MorphCodeSlashCommand.popoverRowID(for: lastSkill.id),
                anchor: .bottom
            )
        )
        XCTAssertNotEqual(lastTarget?.id, lastSkill.id)
        XCTAssertNotEqual(lastTarget?.id, MorphCodeSlashCommand.popoverHeaderID(for: .skills))

        // Out-of-bounds indices clamp cleanly and empty lists return nil.
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverScrollTarget(for: singleSkillList, highlightedIndex: -3),
            MorphCodeSlashCommand.PopoverScrollTarget(id: MorphCodeSlashCommand.popoverTopAnchorID, anchor: .top)
        )
        XCTAssertEqual(
            MorphCodeSlashCommand.popoverScrollTarget(for: singleSkillList, highlightedIndex: 999),
            lastTarget
        )
        XCTAssertNil(MorphCodeSlashCommand.popoverScrollTarget(for: [], highlightedIndex: 0))
    }
}
