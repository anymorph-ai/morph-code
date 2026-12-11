import XCTest
@testable import MorphCore

final class MorphCodeNoticeTests: XCTestCase {
    /// A delivered notification carries morphcode's notice under `morph`, beside Apple's `aps`.
    func testReadsTheNoticeFromANotificationPayload() throws {
        let userInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "승인이 필요합니다", "body": "make deploy"], "category": "MORPH_CODE_APPROVAL"],
            "morph": [
                "kind": "approval_required",
                "host": "mac",
                "threadId": "th-1",
                "projectId": "proj-1",
                "approvalId": "apr-1",
                "allowThread": true,
                "title": "승인이 필요합니다",
                "subtitle": "빌드 고치기",
                "body": "make deploy",
            ],
        ]
        let notice = try XCTUnwrap(MorphCodeNotice(userInfo: userInfo))
        XCTAssertEqual(notice.kind, .approvalRequired)
        XCTAssertTrue(notice.isOnMac)
        XCTAssertEqual(notice.approvalId, "apr-1")
        XCTAssertEqual(notice.allowThread, true)

        XCTAssertNil(MorphCodeNotice(userInfo: ["aps": ["alert": "hi"]]))
        XCTAssertNil(MorphCodeNotice(userInfo: ["morph": ["kind": "something_else", "host": "cloud", "threadId": "t", "title": "", "body": ""]]))
    }

    /// The notice morphcode writes decodes as it is: optional ids are left out when empty.
    func testDecodesMorphcodeJSON() throws {
        let json = #"{"kind":"turn_done","host":"cloud","threadId":"cth-1","projectId":"proj-1","title":"테스트","subtitle":"Repo","body":"통과"}"#
        let notice = try JSONDecoder().decode(MorphCodeNotice.self, from: Data(json.utf8))
        XCTAssertEqual(notice, MorphCodeNotice(kind: .turnDone, host: .cloud, threadId: "cth-1", projectId: "proj-1", title: "테스트", subtitle: "Repo", body: "통과"))
    }

    func testDeviceTokenIsLowercaseHex() {
        XCTAssertEqual(PushDeviceRegistration.hexToken(Data([0x00, 0xAB, 0x0F, 0xFF])), "00ab0fff")
    }

    func testPushDeviceRegistrationEncodesPreferencesIncludingEmptyChatSources() throws {
        let prefs = PushNotificationPreferences(
            codeEnabled: true,
            codeTurnDone: false,
            codeTurnFailed: true,
            codeAttention: true,
            codeSound: false,
            chatEnabled: true,
            chatSound: true,
            chatSources: []
        )
        let reg = PushDeviceRegistration(
            token: String(repeating: "a", count: 64),
            environment: .sandbox,
            platform: "ios",
            deviceName: "iPhone",
            preferences: prefs
        )
        let data = try JSONEncoder().encode(reg)
        let decoded = try JSONDecoder().decode(PushDeviceRegistration.self, from: data)
        XCTAssertEqual(decoded.preferences, prefs)

        let rawObj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let prefsObj = try XCTUnwrap(rawObj["preferences"] as? [String: Any])
        let sources = try XCTUnwrap(prefsObj["chatSources"] as? [String])
        XCTAssertTrue(sources.isEmpty)
    }

    func testMorphNotificationTextStripsMarkdownSlackAndHTML() {
        let md = """
        ## 결과

        ```swift
        let x = 1
        ```
        - **테스트**가 통과함
        - `swift test` 깨끗함
        """
        let first = MorphNotificationText.excerpt(md, limit: 160)
        XCTAssertEqual(first, "결과: 테스트가 통과함\n• swift test 깨끗함")
        XCTAssertEqual(MorphNotificationText.excerpt(first, limit: 160), first, "excerpt must be idempotent")

        let rich = "수정 완료: [SettingsView.swift](/Users/a/SettingsView.swift:42)에서 *알림*과 ~~구버전~~을 정리하고 `turn_done` 및 my_var_name 유지.\n![preview](/tmp/a.png)\n| 항목 | 상태 |\n| --- | --- |\n| iOS | 통과 |"
        let cleanRich = MorphNotificationText.excerpt(rich, limit: 240)
        for forbidden in ["[SettingsView.swift]", "/Users/a/", "*알림*", "~~구버전~~", "`turn_done`", "![", "| --- |"] {
            XCTAssertFalse(cleanRich.contains(forbidden), "leaked \(forbidden) in \(cleanRich)")
        }
        for expected in ["SettingsView.swift", "알림", "구버전", "turn_done", "my_var_name", "iOS · 통과"] {
            XCTAssertTrue(cleanRich.contains(expected), "missing \(expected) in \(cleanRich)")
        }

        let slack = "<@U12345> <!here> <https://example.com/docs|Guide> check &amp; 2 * 3 = 6<br>_emphasis_"
        XCTAssertEqual(MorphNotificationText.excerpt(slack, limit: 160), "@here Guide check & 2 * 3 = 6\nemphasis")

        XCTAssertEqual(MorphNotificationText.cleanInline("## **제목** [링크](https://a.com)", limit: 40), "제목 링크")
        XCTAssertEqual(MorphNotificationText.excerpt(String(repeating: "a", count: 50), limit: 10), "aaaaaaaaa…")
    }

    func testLocalNotificationPolicyDelegatesSoundToNotificationCenter() {
        XCTAssertTrue(MorphLocalNotificationPolicy.usesDefaultSystemSound(soundEnabled: true))
        XCTAssertFalse(MorphLocalNotificationPolicy.usesDefaultSystemSound(soundEnabled: false))

        XCTAssertEqual(
            MorphLocalNotificationPolicy.foregroundPresentation(hasNotificationSound: true),
            .init(banner: true, list: true, sound: true)
        )
        XCTAssertEqual(
            MorphLocalNotificationPolicy.foregroundPresentation(hasNotificationSound: false),
            .init(banner: true, list: true, sound: false)
        )
    }
}
