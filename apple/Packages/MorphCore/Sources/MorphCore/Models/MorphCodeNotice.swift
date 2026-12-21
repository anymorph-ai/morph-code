import Foundation

/// What a Morph Code notification tells the member: a turn that answered or failed, or an approval or a question
/// that waits for them. morphcode writes it (`morphcode/internal/push`) and sends it under `morph` in the APNs
/// payload. A Mac bridge puts the same notice on its workspace feed, and the Morph app on the Mac passes it on.
public struct MorphCodeNotice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case turnDone = "turn_done"
        case turnFailed = "turn_failed"
        case approvalRequired = "approval_required"
        case questionRequired = "question_required"
        case snoozeWakeup = "snooze_wakeup"
    }

    /// Where the thread lives, which says where an answer from the notification goes.
    public enum Host: String, Codable, Sendable {
        case cloud
        case mac
    }

    public var kind: Kind
    public var host: Host
    public var threadId: String
    public var projectId: String?
    public var approvalId: String?
    public var questionId: String?
    public var source: String?
    public var allowThread: Bool?
    public var title: String
    public var subtitle: String?
    public var body: String

    public init(
        kind: Kind,
        host: Host,
        threadId: String,
        projectId: String? = nil,
        approvalId: String? = nil,
        questionId: String? = nil,
        source: String? = nil,
        allowThread: Bool? = nil,
        title: String,
        subtitle: String? = nil,
        body: String
    ) {
        self.kind = kind
        self.host = host
        self.threadId = threadId
        self.projectId = projectId
        self.approvalId = approvalId
        self.questionId = questionId
        self.source = source
        self.allowThread = allowThread
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }

    /// The notice inside a delivered notification's payload, or nil for a notification that is not one.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let morph = userInfo["morph"],
              JSONSerialization.isValidJSONObject(morph),
              let data = try? JSONSerialization.data(withJSONObject: morph),
              let notice = try? JSONDecoder().decode(MorphCodeNotice.self, from: data) else {
            return nil
        }
        self = notice
    }

    /// Whether the thread runs on the local Mac daemon.
    public var isOnMac: Bool { host == .mac }
}

/// The destination a delivered notification opens when clicked.
public enum MorphNotificationTarget: Equatable, Sendable {
    case codeThread(String)

    /// Parses either a `MorphCodeNotice` payload (`userInfo["morph"]`) or a local notification's
    /// flat `userInfo` (`threadId`).
    public init?(userInfo: [AnyHashable: Any]) {
        if let notice = MorphCodeNotice(userInfo: userInfo), !notice.threadId.isEmpty {
            self = .codeThread(notice.threadId)
            return
        }
        guard let threadId = userInfo["threadId"] as? String, !threadId.isEmpty else {
            return nil
        }
        self = .codeThread(threadId)
    }
}

/// Notification categories and actions for Morph Code.
public enum MorphCodeNotificationCategory {
    public static let thread = "MORPH_CODE_THREAD"
    public static let approval = "MORPH_CODE_APPROVAL"
    public static let question = "MORPH_CODE_QUESTION"

    /// Allows the step once. Allowing for the whole thread stays in the app.
    public static let allowOnceAction = "MORPH_CODE_ALLOW_ONCE"
    public static let denyAction = "MORPH_CODE_DENY"
}

/// Per-device notification preferences synced to the morphcode APNs push broker so disabled categories or muted
/// channels stay quiet even when the iOS app is closed or locked.
public struct PushNotificationPreferences: Codable, Equatable, Sendable {
    public var codeEnabled: Bool
    public var codeTurnDone: Bool
    public var codeTurnFailed: Bool
    public var codeAttention: Bool
    public var codeSound: Bool
    public var chatEnabled: Bool
    public var chatSound: Bool
    public var chatSources: [String]

    public init(
        codeEnabled: Bool = true,
        codeTurnDone: Bool = true,
        codeTurnFailed: Bool = true,
        codeAttention: Bool = true,
        codeSound: Bool = true,
        chatEnabled: Bool = true,
        chatSound: Bool = true,
        chatSources: [String] = []
    ) {
        self.codeEnabled = codeEnabled
        self.codeTurnDone = codeTurnDone
        self.codeTurnFailed = codeTurnFailed
        self.codeAttention = codeAttention
        self.codeSound = codeSound
        self.chatEnabled = chatEnabled
        self.chatSound = chatSound
        self.chatSources = chatSources.map { $0.lowercased() }.sorted()
    }
}

/// One of the member's iPhones or iPads that takes notifications, as morphcode keeps it.
public struct PushDeviceRegistration: Codable, Equatable, Sendable {
    /// The APNs environment the token came from: `sandbox` for a development build, `production` for TestFlight and
    /// the App Store. morphcode tries the other one when Apple calls the token bad.
    public enum Environment: String, Codable, Sendable {
        case production
        case sandbox
    }

    public var token: String
    public var environment: Environment
    public var platform: String
    public var deviceName: String
    public var preferences: PushNotificationPreferences?

    public init(
        token: String,
        environment: Environment,
        platform: String,
        deviceName: String,
        preferences: PushNotificationPreferences? = nil
    ) {
        self.token = token
        self.environment = environment
        self.platform = platform
        self.deviceName = deviceName
        self.preferences = preferences
    }

    /// The token APNs gave the app, as the lowercase hex morphcode takes.
    public static func hexToken(_ deviceToken: Data) -> String {
        deviceToken.map { String(format: "%02x", $0) }.joined()
    }
}

/// Turns Markdown, Slack mrkdwn, and HTML fragments into crisp, readable notification text for iOS and macOS alerts.
public enum MorphNotificationText {
    private static let maxBodyLines = 3

    /// Strips inline Markdown, Slack mrkdwn, and HTML markup onto a single clipped line (for title / subtitle).
    public static func cleanInline(_ raw: String, limit: Int = 80) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        s = replaceRegex(#"(?i)<\s*(?:br\s*/?|/\s*(?:p|div|li|tr|h[1-6]))\s*>"#, in: s, with: " ")
        s = replaceRegex(#"^#{1,6}\s+"#, in: s, with: "")
        s = stripInlineMarkup(s)
        s = replaceRegex(#"\s+"#, in: s, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return clip(s, limit: limit)
    }

    /// Produces a clean, Markdown-free notification body (up to 3 lines). Idempotent on already-cleaned text.
    public static func excerpt(_ markdown: String, limit: Int = 160) -> String {
        var normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        normalized = replaceRegex(#"(?i)<\s*(?:br\s*/?|/\s*(?:p|div|li|tr|h[1-6]))\s*>"#, in: normalized, with: "\n")

        struct CleanLine {
            var text: String
            var isHeading = false
            var isBullet = false
        }

        var lines: [CleanLine] = []
        var inFence = false
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence || trimmed.isEmpty { continue }
            if trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "-*_=|: ")).isEmpty { continue }
            if matchesRegex(#"^\|?[\s:]*-{3,}[\s:]*(?:\|[\s:]*-{3,}[\s:]*)+\|?$"#, in: trimmed) { continue }
            if matchesRegex(#"^\s*\[[^\]]+\]:\s+\S+"#, in: trimmed) { continue }
            if matchesRegex(#"^!\[[^\]]*\]\([^)]*\)$"#, in: trimmed) { continue }

            trimmed = replaceRegex(#"^(?:>\s*)+"#, in: trimmed, with: "").trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            var item = CleanLine(text: "")
            if let m = firstCapture(#"^#{1,6}\s+(.*)$"#, in: trimmed) {
                let heading = m.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                item.text = stripInlineMarkup(heading)
                item.isHeading = true
            } else if let m = firstCapture(#"^[-*+]\s+\[[xX]\]\s+(.*)$"#, in: trimmed) {
                item.text = "✓ " + stripInlineMarkup(m)
                item.isBullet = true
            } else if let m = firstCapture(#"^[-*+]\s+\[\s\]\s+(.*)$"#, in: trimmed) {
                item.text = stripInlineMarkup(m)
                item.isBullet = true
            } else if let m = firstCapture(#"^[-*+]\s+(.*)$"#, in: trimmed) {
                item.text = stripInlineMarkup(m)
                item.isBullet = true
            } else if let m = firstCapture(#"^\d+[.)]\s+(.*)$"#, in: trimmed) {
                item.text = stripInlineMarkup(m)
                item.isBullet = true
            } else if trimmed.hasPrefix("✓ ") || trimmed.hasPrefix("• ") {
                item.text = stripInlineMarkup(trimmed)
            } else if trimmed.contains("|") && (trimmed.hasPrefix("|") || trimmed.hasSuffix("|")) {
                let inner = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                let cells = inner.split(separator: "|").compactMap { cell -> String? in
                    let cleaned = stripInlineMarkup(String(cell))
                    return cleaned.isEmpty ? nil : cleaned
                }
                item.text = cells.joined(separator: " · ")
            } else {
                item.text = stripInlineMarkup(trimmed)
            }

            if item.text.isEmpty { continue }
            lines.append(item)
            if lines.count >= maxBodyLines + 2 { break }
        }

        guard !lines.isEmpty else { return "" }

        var out: [String] = []
        var pendingHeading: String?
        for line in lines {
            if line.isHeading {
                if let prev = pendingHeading { out.append(prev) }
                pendingHeading = line.text
                continue
            }
            if let heading = pendingHeading {
                let sep = endsSentence(heading) ? " " : ": "
                out.append("\(heading)\(sep)\(line.text)")
                pendingHeading = nil
            } else if line.isBullet {
                if line.text.hasPrefix("✓ ") {
                    out.append(line.text)
                } else {
                    out.append("• \(line.text)")
                }
            } else {
                out.append(line.text)
            }
            if out.count >= maxBodyLines { break }
        }
        if let heading = pendingHeading, out.count < maxBodyLines {
            out.append(heading)
        }
        return clip(out.joined(separator: "\n"), limit: limit)
    }

    private static func stripInlineMarkup(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        s = replaceRegex(#"<!(channel|here|everyone)(?:\|[^>]*)?>"#, in: s, with: "@$1")
        s = replaceRegex(#"<!subteam\^[^|>]+(?:\|([^>]+))?>"#, in: s, with: "$1")
        s = replaceRegex(#"<(?:https?://|mailto:)[^|>]+\|([^>]+)>"#, in: s, with: "$1")
        s = replaceRegex(#"<(https?://[^>]+)>"#, in: s, with: "$1")
        s = replaceRegex(#"<#[^|>]+\|([^>]+)>"#, in: s, with: "#$1")
        s = replaceRegex(#"<@[^|>]+\|([^>]+)>"#, in: s, with: "@$1")
        s = replaceRegex(#"<@[A-Z0-9_-]+>"#, in: s, with: "")
        s = replaceRegex(#"!\[([^\]]*)\]\([^)]*\)"#, in: s, with: "$1")
        s = replaceRegex(#"\[([^\]]+)\]\((?:[^()\s]|\([^)]*\))*\)"#, in: s, with: "$1")
        s = replaceRegex(#"\[([^\]]+)\]\[[^\]]*\]"#, in: s, with: "$1")
        s = replaceRegex(#"</?[A-Za-z][A-Za-z0-9-]*(?:\s+[^>]*)?/?>"#, in: s, with: "")
        s = s
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        s = replaceRegex(#"`+([^`]+)`+"#, in: s, with: "$1")
        s = replaceRegex(#"\*\*\*([^\s*](?:[^*]*[^\s*])?)\*\*\*"#, in: s, with: "$1")
        s = replaceRegex(#"\*\*([^\s*](?:[^*]*[^\s*])?)\*\*"#, in: s, with: "$1")
        s = replaceRegex(#"~~([^\s~](?:[^~]*[^\s~])?)~~"#, in: s, with: "$1")
        s = replaceRegex(#"\*([^\s*](?:[^*]*[^\s*])?)\*"#, in: s, with: "$1")
        s = stripUnderscoreEmphasis(s, delim: "__")
        s = stripUnderscoreEmphasis(s, delim: "_")
        s = replaceRegex(#"\\([\\`*_~#\[\]()>+-])"#, in: s, with: "$1")
        s = replaceRegex(#"[ \t\f\v]+"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripUnderscoreEmphasis(_ input: String, delim: String) -> String {
        let chars = Array(input)
        let dChars = Array(delim)
        let dLen = dChars.count
        var out: [Character] = []
        out.reserveCapacity(chars.count)

        func isASCIIWord(_ c: Character) -> Bool {
            guard let ascii = c.asciiValue else { return false }
            return (ascii >= 97 && ascii <= 122) || (ascii >= 65 && ascii <= 90) || (ascii >= 48 && ascii <= 57)
        }
        func matches(at idx: Int) -> Bool {
            guard idx + dLen <= chars.count else { return false }
            for k in 0..<dLen where chars[idx + k] != dChars[k] { return false }
            return true
        }

        var i = 0
        while i < chars.count {
            if matches(at: i) {
                let prevWord = i > 0 && isASCIIWord(chars[i - 1])
                if !prevWord, i + dLen < chars.count, chars[i + dLen] != " ", chars[i + dLen] != "\t", chars[i + dLen] != "_" {
                    var j = i + dLen
                    var found: Int?
                    while j < chars.count {
                        if matches(at: j) {
                            let after = j + dLen
                            let nextWord = after < chars.count && isASCIIWord(chars[after])
                            if j > i + dLen, chars[j - 1] != " ", chars[j - 1] != "\t", !nextWord {
                                found = j
                                break
                            }
                        }
                        j += 1
                    }
                    if let closeIdx = found {
                        out.append(contentsOf: chars[(i + dLen)..<closeIdx])
                        i = closeIdx + dLen
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func endsSentence(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return ":.!?…".contains(last)
    }

    private static func clip(_ s: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let chars = Array(s)
        guard chars.count > limit else { return s }
        var cut = limit - 1
        let minCut = cut - max(1, cut / 5)
        for i in stride(from: cut, through: minCut, by: -1) {
            if chars[i] == " " || chars[i] == "\n" {
                cut = i
                break
            }
        }
        let trailing = CharacterSet(charactersIn: " \t\n:·,(-")
        let candidate = String(chars[0..<cut]).trimmingCharacters(in: trailing)
        let prefix = candidate.isEmpty ? String(chars[0..<(limit - 1)]).trimmingCharacters(in: .whitespacesAndNewlines) : candidate
        return prefix + "…"
    }

    private static func replaceRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func matchesRegex(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }
}

/// One event on the workspace feed of the Morph Code bridge on this Mac (`GET /v1/code/events`).
public enum BridgeFeedEvent: Equatable, Sendable {
    /// The workspace changed, or the feed just opened.
    case changed
    /// A notice for the member's phones, as the bridge wrote it, for the Mac relay to pass on.
    case notice(String)
}

/// Reads the bridge's workspace feed line by line. An event's name comes on one line and its data on the next.
public struct BridgeFeedParser: Sendable {
    private var event: String?

    public init() {}

    public mutating func consume(_ line: String) -> BridgeFeedEvent? {
        if line.hasPrefix("event:") {
            let name = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
            event = name
            return name == "ready" || name == "changed" ? .changed : nil
        }
        if line.hasPrefix("data:"), event == "notify" {
            event = nil
            let data = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            return data.hasPrefix("{") ? .notice(data) : nil
        }
        if line.isEmpty {
            event = nil
        }
        return nil
    }
}

/// Sound and foreground presentation policy for local notifications delivered via `UNUserNotificationCenter`.
/// All platforms delegate sound to Notification Center (`content.sound = .default` + foreground `.sound`
/// presentation) instead of playing `NSSound` directly, so macOS Focus mode, Notification Center sound
/// settings, Alert volume, and the "Play sound effects through" output device setting are always respected.
public enum MorphLocalNotificationPolicy {
    public struct ForegroundPresentation: Equatable, Sendable {
        public let banner: Bool
        public let list: Bool
        public let sound: Bool

        public init(banner: Bool, list: Bool, sound: Bool) {
            self.banner = banner
            self.list = list
            self.sound = sound
        }
    }

    public static func usesDefaultSystemSound(soundEnabled: Bool) -> Bool {
        soundEnabled
    }

    public static func foregroundPresentation(hasNotificationSound: Bool) -> ForegroundPresentation {
        ForegroundPresentation(banner: true, list: true, sound: hasNotificationSound)
    }
}

/// Computes the app icon badge from only what the user gets notified about.
public enum AppBadgeCountPolicy {
    public static func countsCode(_ status: CodeThreadVisualStatus, preferences: PushNotificationPreferences) -> Bool {
        guard preferences.codeEnabled else { return false }
        switch status {
        case .awaitingAction: return preferences.codeAttention
        case .failed: return preferences.codeTurnFailed
        case .completedUnread: return preferences.codeTurnDone
        case .running, .idle: return false
        }
    }

    public static func total(
        codeStatuses: [CodeThreadVisualStatus],
        preferences: PushNotificationPreferences
    ) -> Int {
        codeStatuses.filter { countsCode($0, preferences: preferences) }.count
    }
}
