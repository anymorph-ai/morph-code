import Foundation

public enum CodeDateParser {
    public static func parse(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }
}

public extension CodeAccountView {
    /// Whether the account has 5-hour and 7-day usage windows to read.
    var hasQuotaWindows: Bool {
        provider != "deepseek"
    }

    /// Whether the account carries an active temporary cooldown timestamp (`cooldownUntil`).
    private var hasActiveCooldownTimer: Bool {
        !(cooldownUntil ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasLastError: Bool {
        !(lastError ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the account is waiting out a temporary cooldown timer or failed its health check.
    var isCoolingDown: Bool {
        !healthy || hasActiveCooldownTimer
    }

    /// Whether the provider holds the account until its owner passes an identity check, such as Google's
    /// "Verify your account" for Antigravity.
    var awaitsVerification: Bool {
        needsVerification == true
    }

    /// The page that lifts the identity check. Only a page on Google's sign-in host opens.
    var verificationPage: URL? {
        guard awaitsVerification,
              let raw = verificationUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("https://accounts.google.com/")
        else { return nil }
        return URL(string: raw)
    }

    /// Whether routing skips the account right now.
    var isOutOfRouting: Bool {
        paused || !healthy || awaitsVerification
    }

    /// The plan the way its provider writes it: "max_20x" reads "Max 20x" and "api" reads "API".
    var planLabel: String {
        let lowered = plan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var spaced = ""
        var previous: Character?
        for character in lowered {
            if character == "_" || character == "-" {
                spaced.append(" ")
            } else {
                if let previous, previous.isLetter, character.isNumber {
                    spaced.append(" ")
                }
                spaced.append(character)
            }
            previous = character
        }
        return spaced.split(separator: " ").map { word in
            if word == "api" { return "API" }
            guard let first = word.first, first.isLetter else { return String(word) }
            return first.uppercased() + word.dropFirst()
        }
        .joined(separator: " ")
    }

    /// When the account's usage windows were last read; nil when unavailable.
    var quotaMeasuredAt: Date? {
        quotaUpdatedAt.flatMap(CodeDateParser.parse)
    }

    /// Compact remaining time until a quota window resets (e.g. "2h 15m", "42m", "3d 4h", "Resetting soon").
    static func compactResetLabel(for raw: String?, now: Date = Date()) -> String? {
        guard let raw, !raw.isEmpty, let date = CodeDateParser.parse(raw) else { return nil }
        let seconds = Int(date.timeIntervalSince(now))
        if seconds <= 60 { return L("Resetting soon") }
        let totalMinutes = seconds / 60
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let totalHours = totalMinutes / 60
        let mins = totalMinutes % 60
        if totalHours < 24 {
            return mins > 0 ? L("%1$@h %2$@m", totalHours, mins) : "\(totalHours)h"
        }
        let days = totalHours / 24
        let hours = totalHours % 24
        return hours > 0 ? L("%1$@d %2$@h", days, hours) : "\(days)d"
    }

    /// Remaining time until the 5-hour window resets.
    func reset5hCountdown(now: Date = Date()) -> String? {
        Self.compactResetLabel(for: reset5hAt, now: now)
    }

    /// Remaining time until the 7-day window resets.
    func reset7dCountdown(now: Date = Date()) -> String? {
        Self.compactResetLabel(for: reset7dAt, now: now)
    }
}

public enum CodeQuotaReading: Equatable, Sendable {
    case current
    case stale(Date)
    case missing
    case notApplicable

    public static let staleAfter: TimeInterval = 10 * 60

    public static func newest(in accounts: [CodeAccountView]) -> Date? {
        accounts.lazy.filter(\.hasQuotaWindows).compactMap(\.quotaMeasuredAt).max()
    }

    public static func of(_ account: CodeAccountView, newest: Date?) -> CodeQuotaReading {
        guard account.hasQuotaWindows else { return .notApplicable }
        guard let measured = account.quotaMeasuredAt else { return .missing }
        if let newest, newest.timeIntervalSince(measured) >= staleAfter {
            return .stale(measured)
        }
        return .current
    }
}
