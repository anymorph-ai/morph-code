import XCTest
@testable import MorphCore

final class CodeComposerDraftTests: XCTestCase {
    func testSlashCompletionEndsAtArgumentSeparator() {
        XCTAssertEqual(CodeComposerSlashInput("/"), .query(""))
        XCTAssertEqual(CodeComposerSlashInput("  /Go"), .query("go"))
        XCTAssertEqual(CodeComposerSlashInput("/goal"), .query("goal"))
        XCTAssertEqual(CodeComposerSlashInput("/goal "), .awaitingGoal)
        XCTAssertEqual(CodeComposerSlashInput(" /GOAL  "), .awaitingGoal)
        XCTAssertEqual(CodeComposerSlashInput("/goal 목표"), .none)
        XCTAssertEqual(CodeComposerSlashInput("/goal pause "), .none)
        XCTAssertEqual(CodeComposerSlashInput("/boost "), .none)
        XCTAssertEqual(CodeComposerSlashInput("/learn\n"), .none)
        XCTAssertEqual(CodeComposerSlashInput("see /goal"), .query("goal"))
        XCTAssertEqual(CodeComposerSlashInput("see /"), .query(""))
        XCTAssertEqual(CodeComposerSlashInput("line1\n/Safe"), .query("safe"))
        XCTAssertEqual(CodeComposerSlashInput("see/goal"), .none)
        XCTAssertEqual(CodeComposerSlashInput("https://example.com"), .none)
        XCTAssertEqual(CodeComposerSlashInput("apps/server"), .none)
        XCTAssertEqual(CodeComposerSlashInput("/Users/dev/file"), .none)
        XCTAssertEqual(CodeComposerSlashInput("check /Users/sy"), .none)
        XCTAssertEqual(CodeComposerSlashInput("see /goal "), .none)
        XCTAssertEqual(CodeComposerSlashInput("/" + String(repeating: "a", count: 65)), .none)
    }

    func testMidTextSlashDetectionAndRemovalPreservesSurroundingText() {
        // Caret at end after Korean text + space + slash token (UTF-16 offsets).
        let text1 = "작업 진행해줘 /safe"
        let match1 = CodeComposerSlashMatch.active(in: text1, utf16Caret: text1.utf16.count)
        XCTAssertEqual(match1?.query, "safe")
        XCTAssertEqual(match1?.removing(from: text1), "작업 진행해줘 ")

        // Caret in the middle of a sentence collapses the duplicate space cleanly.
        let text2 = "작업 /safe 진행해줘"
        let caret2 = ("작업 /sa" as NSString).length
        let match2 = CodeComposerSlashMatch.active(in: text2, utf16Caret: caret2)
        XCTAssertEqual(match2?.query, "safe")
        XCTAssertEqual(match2?.removing(from: text2), "작업 진행해줘")

        // Leading token before body strips the single separator space.
        let text3 = "/safe 작업 진행해줘"
        let match3 = CodeComposerSlashMatch.active(in: text3, utf16Caret: 5)
        XCTAssertEqual(match3?.query, "safe")
        XCTAssertEqual(match3?.removing(from: text3), "작업 진행해줘")

        // Newline boundaries preserve newlines without leaving an extra blank line.
        let text4 = "첫줄\n/safe\n둘째줄"
        let caret4 = ("첫줄\n/safe" as NSString).length
        let match4 = CodeComposerSlashMatch.active(in: text4, utf16Caret: caret4)
        XCTAssertEqual(match4?.removing(from: text4), "첫줄\n둘째줄")

        // Diff-based detection finds mid-text edit without an explicit caret.
        let diffMatch = CodeComposerSlashMatch.active(old: "작업 진행해줘 ", new: "작업 진행해줘 /bo")
        XCTAssertEqual(diffMatch?.query, "bo")
        XCTAssertEqual(diffMatch?.removing(from: "작업 진행해줘 /bo"), "작업 진행해줘 ")

        // Paths and URLs never trigger.
        for nonCommand in ["https://example.com/docs", "apps/server/main.go", "check /Users/dev/file", "foo/bar"] {
            XCTAssertNil(CodeComposerSlashMatch.active(in: nonCommand, utf16Caret: nonCommand.utf16.count), nonCommand)
        }
    }

    func testMultiChipCompositionDeduplicationAndRoundTrip() {
        let safeWork = CodeSkillItem(slug: "safe-work", name: "safe-work", description: "Safe work", source: "account", path: "/tmp/safe-work/SKILL.md")
        let deployCheck = CodeSkillItem(slug: "deploy-check", name: "deploy-check", description: "Deploy check", source: "project", path: "/tmp/deploy-check/SKILL.md")
        let skills = [safeWork, deployCheck]

        // Adding multiple chips deduplicates by key and preserves order.
        var input = CodeComposerInput(text: "배포 전 점검")
        input.addChip(.skill(name: safeWork.slashToken, path: safeWork.path))
        input.addChip(.boost)
        input.addChip(.skill(name: deployCheck.slashToken, path: deployCheck.path))
        input.addChip(.boost) // duplicate ignored
        XCTAssertEqual(input.chips, [
            .skill(name: "safe-work", path: safeWork.path),
            .boost,
            .skill(name: "deploy-check", path: deployCheck.path),
        ])
        XCTAssertEqual(input.prompt, "/safe-work /boost /deploy-check 배포 전 점검")
        XCTAssertEqual(CodeComposerInput(prompt: input.prompt, skills: skills), input)

        // Removing a single chip leaves the others and body intact.
        input.removeChip(.boost)
        XCTAssertEqual(input.prompt, "/safe-work /deploy-check 배포 전 점검")
        XCTAssertEqual(CodeComposerInput(prompt: input.prompt, skills: skills), input)

        // Empty body is blocked when every mounted chip requires a body, allowed when any chip is self-contained.
        let bodyRequired = CodeComposerInput(text: "", chips: [.skill(name: "safe-work", path: safeWork.path), .boost])
        XCTAssertTrue(bodyRequired.isMissingRequiredText)
        XCTAssertFalse(bodyRequired.hasSubmittableText)
        XCTAssertEqual(bodyRequired.prompt, "/safe-work /boost ")
        XCTAssertEqual(CodeComposerInput(prompt: bodyRequired.prompt, skills: skills), bodyRequired)

        let withReview = CodeComposerInput(text: "", chips: [.review, .skill(name: "safe-work", path: safeWork.path)])
        XCTAssertFalse(withReview.isMissingRequiredText)
        XCTAssertTrue(withReview.hasSubmittableText)
        XCTAssertEqual(withReview.prompt, "/safe-work " + CodeComposerSlashPrompt.review)
        let restoredReview = CodeComposerInput(prompt: withReview.prompt, skills: skills)
        XCTAssertEqual(restoredReview.chips, [.skill(name: "safe-work", path: safeWork.path), .review])
        XCTAssertEqual(restoredReview.text, "")

        let withReviewAndBody = CodeComposerInput(text: "보안 위주로", chips: [.review, .skill(name: "safe-work", path: safeWork.path)])
        XCTAssertEqual(withReviewAndBody.prompt, "/safe-work " + CodeComposerSlashPrompt.review + "\n\n보안 위주로")
        let restoredReviewBody = CodeComposerInput(prompt: withReviewAndBody.prompt, skills: skills)
        XCTAssertEqual(restoredReviewBody.chips, [.skill(name: "safe-work", path: safeWork.path), .review])
        XCTAssertEqual(restoredReviewBody.text, "보안 위주로")

        // Loop always emits first so `/loop <interval> <prompt>` stays parseable.
        let withLoop = CodeComposerInput(text: "check CI", chips: [.skill(name: "safe-work", path: safeWork.path), .loop(interval: "5m")])
        XCTAssertEqual(withLoop.prompt, "/loop 5m /safe-work check CI")
        if case .start(let rrule, _, let prompt)? = CodeLoopCommand.parse(withLoop.prompt) {
            XCTAssertEqual(rrule, "FREQ=MINUTELY;INTERVAL=5")
            XCTAssertEqual(prompt, "/safe-work check CI")
        } else {
            XCTFail("multi-chip loop did not parse as start command")
        }

        // Inline references stay inside the multi-chip prompt.
        let reference = CodeContextReference(kind: "thread", id: "th-1", label: "Spec")
        let inlined = input.prompt(inlining: [reference])
        XCTAssertTrue(inlined.hasPrefix("/safe-work /deploy-check [Referenced context]"))
        XCTAssertTrue(inlined.hasSuffix("배포 전 점검"))
    }

    func testGoalChipSeparatesEditableTextFromPrompt() {
        var input = CodeComposerInput(prompt: "/goal ")
        XCTAssertEqual(input.chip, .goal)
        XCTAssertEqual(input.text, "")
        XCTAssertTrue(input.isMissingRequiredText)
        input.text = "  \n"
        XCTAssertTrue(input.isMissingRequiredText)
        XCTAssertEqual(CodeComposerInput(prompt: input.prompt), input)
        input.text = "테스트 통과\n회귀 확인"
        XCTAssertFalse(input.isMissingRequiredText)
        XCTAssertEqual(input.prompt, "/goal 테스트 통과\n회귀 확인")
        XCTAssertEqual(CodeThreadGoal.parseSlashCommand(input.prompt)?.arg, input.text)
        XCTAssertEqual(CodeComposerInput(prompt: input.prompt), input)
        input.chip = nil
        XCTAssertEqual(input.prompt, "테스트 통과\n회귀 확인")
    }

    func testInputCommandsBecomeChipsAndRoundTrip() {
        let workflows: [(String, CodeComposerChip, String, String)] = [
            ("/boost", .boost, "/boost", "인증 감사"),
            ("/swarm", .swarm, "/swarm", "병렬 조사"),
            ("/teamwork", .teamwork, "/teamwork", "설계와 구현"),
            ("/grill-me", .grillMe, "/grill-me", "새 기능 기획"),
            ("/GRILLME", .grillMe, "/grill-me", "대소문자"),
            ("/learn", .learn, "/learn", "규칙 정리"),
        ]
        for (command, chip, canonical, body) in workflows {
            var input = CodeComposerInput(prompt: "\(command) \(body)")
            XCTAssertEqual(input.chip, chip, command)
            XCTAssertEqual(input.text, body, command)
            XCTAssertEqual(input.prompt, "\(canonical) \(body)", command)
            XCTAssertEqual(CodeComposerInput(prompt: input.prompt), input, command)
            input.chip = nil
            XCTAssertEqual(input.prompt, body, command)
        }

        var loop = CodeComposerInput(prompt: "/loop 2h check CI")
        XCTAssertEqual(loop.chip, .loop(interval: "2h"))
        XCTAssertEqual(loop.text, "check CI")
        XCTAssertEqual(loop.prompt, "/loop 2h check CI")
        XCTAssertEqual(CodeComposerInput(prompt: loop.prompt), loop)

        loop = CodeComposerInput(prompt: "/loop 5m ")
        XCTAssertEqual(loop.chip, .loop(interval: "5m"))
        XCTAssertEqual(loop.text, "")
        XCTAssertTrue(loop.isMissingRequiredText)
        XCTAssertFalse(loop.hasSubmittableText)
        loop.text = "check CI"
        XCTAssertTrue(loop.hasSubmittableText)
        if case .start(let rrule, _, let prompt)? = CodeLoopCommand.parse(loop.prompt) {
            XCTAssertEqual(rrule, "FREQ=MINUTELY;INTERVAL=5")
            XCTAssertEqual(prompt, "check CI")
        } else {
            XCTFail("loop chip did not produce a start command")
        }
    }

    func testSelfContainedCommandsRunWithoutBody() {
        let learn = CodeComposerInput(prompt: "/learn ")
        XCTAssertEqual(learn.chip, .learn)
        XCTAssertEqual(learn.prompt, "/learn ")
        XCTAssertFalse(learn.isMissingRequiredText)
        XCTAssertTrue(learn.hasSubmittableText)

        var review = CodeComposerInput(prompt: CodeComposerSlashPrompt.review)
        XCTAssertEqual(review.chip, .review)
        XCTAssertEqual(review.text, "")
        XCTAssertFalse(review.isMissingRequiredText)
        XCTAssertTrue(review.hasSubmittableText)
        review.text = "보안 위주로"
        XCTAssertEqual(review.prompt, CodeComposerSlashPrompt.review + "\n\n보안 위주로")
        XCTAssertEqual(CodeComposerInput(prompt: review.prompt), review)
    }

    func testSkillPromptRestoresAsNamedChip() {
        let skill = CodeSkillItem(slug: "release-check", name: "release-check", description: "Check release", source: "project", path: "/tmp/release-check/SKILL.md")
        let selected = CodeComposerInput(text: "배포 전 점검", chip: .skill(name: skill.slashToken, path: skill.path))
        XCTAssertEqual(selected.prompt, "/release-check 배포 전 점검")
        XCTAssertEqual(CodeComposerInput(prompt: selected.prompt, skills: [skill]), selected)
        let blank = CodeComposerInput(chip: .skill(name: skill.slashToken, path: skill.path))
        XCTAssertEqual(blank.prompt, "/release-check ")
        let restoredBlank = CodeComposerInput(prompt: blank.prompt, skills: [skill])
        XCTAssertEqual(restoredBlank, blank)
        XCTAssertTrue(restoredBlank.isMissingRequiredText)
        XCTAssertEqual(CodeComposerInput(prompt: "Read something else", skills: [skill]).chip, nil)

        // Legacy Read-the-skill drafts still decode into a skill chip and emit the host-agnostic slash prompt.
        let legacyPrompt = CodeComposerSlashPrompt.skill(name: skill.name, path: skill.path) + "이전 드래프트"
        let restoredLegacy = CodeComposerInput(prompt: legacyPrompt, skills: [skill])
        XCTAssertEqual(restoredLegacy.chip, .skill(name: "release-check", path: skill.path))
        XCTAssertEqual(restoredLegacy.text, "이전 드래프트")
        XCTAssertEqual(restoredLegacy.prompt, "/release-check 이전 드래프트")

        // Skills whose display name contains spaces invoke via their whitespace-free slug.
        let spaced = CodeSkillItem(slug: "deploy-check", name: "Deploy Check", description: "Check deploy", source: "global", path: "/tmp/deploy-check/SKILL.md")
        XCTAssertEqual(spaced.slashToken, "deploy-check")
        let spacedInput = CodeComposerInput(text: "run it", chip: .skill(name: spaced.slashToken, path: spaced.path))
        XCTAssertEqual(spacedInput.prompt, "/deploy-check run it")
        XCTAssertEqual(CodeComposerInput(prompt: spacedInput.prompt, skills: [spaced]), spacedInput)
    }

    func testGoalControlsAndUnselectedCommandsRemainEditable() {
        let unchanged = ["", "/goal", "/goal status ", "/goal pause ", "/goal resume ", "/goal done ", "/goal clear ", "/plan", "/compact", "/loop", "/loop stop", "/loop 5mfoo", "/boostx ", "/memory remember x", "/review 이거"]
        for prompt in unchanged {
            let input = CodeComposerInput(prompt: prompt)
            XCTAssertNil(input.chip, prompt)
            XCTAssertEqual(input.text, prompt)
            XCTAssertEqual(input.prompt, prompt)
        }
        XCTAssertTrue(CodeComposerInput(prompt: "/boost ").isMissingRequiredText)
        XCTAssertTrue(CodeComposerInput(prompt: "/boost").chip == nil)
        XCTAssertTrue(CodeComposerInput(prompt: "/loop gibberish").chip == nil)
    }

    func testInlineContextStaysInsideSelectedCommand() {
        let reference = CodeContextReference(kind: "thread", id: "th-1", label: "Spec")
        let goal = CodeComposerInput(prompt: "/goal 테스트 통과")
        let goalPrompt = goal.prompt(inlining: [reference])
        XCTAssertTrue(goalPrompt.hasPrefix("/goal [Referenced context]"))
        XCTAssertTrue(goalPrompt.hasSuffix("테스트 통과"))

        let review = CodeComposerInput(text: "보안 위주로", chip: .review)
        XCTAssertTrue(review.prompt(inlining: [reference]).hasPrefix(CodeComposerSlashPrompt.review + "\n\n[Referenced context]"))

        let skill = CodeComposerInput(text: "작업", chip: .skill(name: "release-check", path: "/tmp/SKILL.md"))
        let skillPrompt = skill.prompt(inlining: [reference])
        XCTAssertTrue(skillPrompt.hasPrefix("/release-check [Referenced context]"))

        let loop = CodeComposerInput(text: "check CI", chip: .loop(interval: "5m"))
        XCTAssertTrue(loop.prompt(inlining: [reference]).hasPrefix("/loop 5m [Referenced context]"))
    }

    private func sampleImage(id: String = "img-1", name: String = "photo.png") -> CodeImageAttachment {
        CodeImageAttachment(
            id: id,
            name: name,
            mimeType: "image/png",
            dataBase64: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString()
        )
    }

    func testNewThreadDraftKeyIsSharedAcrossProjects() {
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: nil), "new")
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: ""), "new")
        XCTAssertEqual(CodeComposerDraftKey.newThread, "new")
    }

    func testExistingThreadDraftKeyUsesThreadPrefix() {
        XCTAssertEqual(CodeComposerDraftKey.key(forSelectedThreadId: "th-123"), "thread:th-123")
        XCTAssertEqual(CodeComposerDraftKey.thread("th-123"), "thread:th-123")
    }

    func testDraftWithOnlyAttachmentIsNotEmpty() {
        let draft = CodeComposerDraft(text: "   \n ", attachments: [sampleImage()])
        XCTAssertFalse(draft.isEmpty)
    }

    func testDraftWithWhitespaceAndNoAttachmentsIsEmpty() {
        let draft = CodeComposerDraft(text: "   \n\t ", attachments: [])
        XCTAssertTrue(draft.isEmpty)
    }

    func testSwitchingFromNewThreadToThreadAndBackPreservesAttachments() {
        var drafts: [String: CodeComposerDraft] = [:]
        var activeThreadId: String? = nil
        var composerText = ""
        var composerAttachments: [CodeImageAttachment] = []

        func saveDraft() {
            let key = CodeComposerDraftKey.key(forSelectedThreadId: activeThreadId)
            let draft = CodeComposerDraft(text: composerText, attachments: composerAttachments)
            if draft.isEmpty {
                drafts.removeValue(forKey: key)
            } else {
                drafts[key] = draft
            }
        }

        func restoreDraft() {
            let key = CodeComposerDraftKey.key(forSelectedThreadId: activeThreadId)
            let draft = drafts[key] ?? CodeComposerDraft()
            composerText = draft.text
            composerAttachments = draft.attachments
        }

        // Attach a photo in new-thread compose (with no text).
        let photo = sampleImage()
        composerAttachments.append(photo)

        // Switch to another thread: save BEFORE changing activeThreadId.
        saveDraft()
        activeThreadId = "th-other"
        restoreDraft()

        XCTAssertTrue(composerAttachments.isEmpty)
        XCTAssertEqual(composerText, "")

        // Type something in the other thread.
        composerText = "다른 스레드 초안"

        // Return to new-thread compose (even if opened under a different project).
        saveDraft()
        activeThreadId = nil
        restoreDraft()

        XCTAssertEqual(composerAttachments, [photo])
        XCTAssertEqual(composerText, "")
        XCTAssertEqual(drafts["thread:th-other"]?.text, "다른 스레드 초안")
    }
}
