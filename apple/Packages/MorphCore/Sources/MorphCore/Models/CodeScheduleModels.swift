import Foundation

/// One time a scheduled task ran or was skipped.
public struct CodeScheduleRun: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadId: String?
    /// "schedule" for a run the recurrence started, "manual" for 지금 실행.
    public let trigger: String
    /// "started", "skipped" (the thread was still busy) or "failed" (the run could not start).
    public let status: String
    public let note: String?
    public let startedAt: String

    public init(id: String, threadId: String? = nil, trigger: String, status: String, note: String? = nil, startedAt: String) {
        self.id = id
        self.threadId = threadId
        self.trigger = trigger
        self.status = status
        self.note = note
        self.startedAt = startedAt
    }
}

/// Distinguishes normal routines shown in Scheduled from one-shot snooze-wakeup tasks.
public enum CodeSchedulePurpose {
    public static let routine = ""
    public static let snoozeWakeup = "snooze_wakeup"
}

/// A scheduled task: a prompt an agent runs on a recurrence or one-shot time, the way Codex runs automations. A task
/// with a thread runs in that thread each time; one without starts a new thread in its project for every run.
public struct CodeSchedule: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let memberId: String
    public let title: String
    public let prompt: String
    public let projectId: String
    public let threadId: String?
    public let rrule: String
    public let runAt: String?
    public let oneShot: Bool?
    public let timezone: String
    public let model: String
    public let reasoningEffort: String?
    public let accessMode: String?
    public let enabled: Bool
    public let purpose: String?
    public let reviewOnRun: Bool?
    public let nextRunAt: String?
    public let lastRunAt: String?
    /// The latest runs, newest first.
    public let runs: [CodeScheduleRun]
    /// "member" for a task made in the app, "agent" for one an agent made after the member approved it.
    public let createdBy: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        memberId: String,
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        rrule: String,
        runAt: String? = nil,
        oneShot: Bool? = nil,
        timezone: String = "Asia/Seoul",
        model: String = "",
        reasoningEffort: String? = nil,
        accessMode: String? = nil,
        enabled: Bool = true,
        purpose: String? = nil,
        reviewOnRun: Bool? = nil,
        nextRunAt: String? = nil,
        lastRunAt: String? = nil,
        runs: [CodeScheduleRun] = [],
        createdBy: String? = nil,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.memberId = memberId
        self.title = title
        self.prompt = prompt
        self.projectId = projectId
        self.threadId = threadId
        self.rrule = rrule
        self.runAt = runAt
        self.oneShot = oneShot
        self.timezone = timezone
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.accessMode = accessMode
        self.enabled = enabled
        self.purpose = purpose
        self.reviewOnRun = reviewOnRun
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.runs = runs
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isOneShot: Bool {
        oneShot == true || (!(runAt?.isEmpty ?? true) && rrule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    public var isSnoozeWakeup: Bool {
        purpose == CodeSchedulePurpose.snoozeWakeup
    }

    /// Whether this schedule appears in the `Scheduled` sidebar list: all routine schedules plus active one-shot
    /// `snooze_wakeup` tasks. Completed or disabled wakeup tasks stay hidden so they do not accumulate under Off.
    public var isVisibleInScheduledList: Bool {
        !isSnoozeWakeup || (enabled && !(nextRunAt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
    }

    /// Mirrors server `EffectiveReviewOnRun()`: explicit flag wins, otherwise one-shot / snooze-wakeup and normal
    /// routines default to true while high-frequency minutely loops (< 15 min) default to false.
    public var effectiveReviewOnRun: Bool {
        if let reviewOnRun { return reviewOnRun }
        if isSnoozeWakeup || isOneShot { return true }
        return !Self.isHighFrequencyMinutelyRRule(rrule)
    }

    public static func isHighFrequencyMinutelyRRule(_ rrule: String) -> Bool {
        let parts = CodeScheduleCadence.parts(of: rrule)
        guard parts["FREQ"] == "MINUTELY" else { return false }
        let interval = max(1, Int(parts["INTERVAL"] ?? "1") ?? 1)
        return interval < 15
    }
}

/// A scheduled task to create or the fields to change. Fields left nil keep their value.
public struct CodeScheduleInput: Encodable, Sendable, Equatable {
    public var title: String?
    public var prompt: String?
    public var projectId: String?
    public var threadId: String?
    public var rrule: String?
    public var timezone: String?
    public var model: String?
    public var reasoningEffort: CodeReasoningEffort?
    public var accessMode: CodeAccessMode?
    public var enabled: Bool?
    public var purpose: String?
    public var reviewOnRun: Bool?
    public var snoozeThread: Bool?
    /// ISO-8601 timestamp for a one-shot scheduled run.
    public var runAt: String?
    /// Relative delay in seconds for a one-shot scheduled run.
    public var afterSeconds: Int?

    public init(
        title: String? = nil,
        prompt: String? = nil,
        projectId: String? = nil,
        threadId: String? = nil,
        rrule: String? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        enabled: Bool? = nil,
        purpose: String? = nil,
        reviewOnRun: Bool? = nil,
        snoozeThread: Bool? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil
    ) {
        self.title = title
        self.prompt = prompt
        self.projectId = projectId
        self.threadId = threadId
        self.rrule = rrule
        self.timezone = timezone
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.accessMode = accessMode
        self.enabled = enabled
        self.purpose = purpose
        self.reviewOnRun = reviewOnRun
        self.snoozeThread = snoozeThread
        self.runAt = runAt
        self.afterSeconds = afterSeconds
    }
}

/// Request payload for `POST /v1/code/threads/{id}/snooze` (time snooze, link to bound schedule, or smart snooze with prompt).
public struct CodeThreadSnoozeInput: Encodable, Sendable, Equatable {
    public var until: String?
    public var afterSeconds: Int?
    public var scheduleId: String?
    public var prompt: String?
    public var title: String?
    public var timezone: String?
    public var model: String?
    public var reasoningEffort: CodeReasoningEffort?
    public var accessMode: CodeAccessMode?
    public var reviewOnRun: Bool?

    public init(
        until: String? = nil,
        afterSeconds: Int? = nil,
        scheduleId: String? = nil,
        prompt: String? = nil,
        title: String? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        reviewOnRun: Bool? = nil
    ) {
        self.until = until
        self.afterSeconds = afterSeconds
        self.scheduleId = scheduleId
        self.prompt = prompt
        self.title = title
        self.timezone = timezone
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.accessMode = accessMode
        self.reviewOnRun = reviewOnRun
    }
}

public struct CodeThreadSnoozeResponse: Decodable, Sendable, Equatable {
    public let thread: CodeThread
    public let schedule: CodeSchedule?
}

public struct CodeScheduleRunResponse: Decodable, Sendable, Equatable {
    public let schedule: CodeSchedule
    public let run: CodeScheduleRun
}

/// A scheduled task's recurrence as the editor shows it: a preset with its time, or a rule typed by hand. It reads and
/// writes the RFC 5545 RRULE subset morphcode runs (morphcode/internal/schedule).
public struct CodeScheduleCadence: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Identifiable, Sendable {
        case once, everyMinutes, hourly, daily, weekdays, weekly, monthly, custom

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .once: return L("Once")
            case .everyMinutes: return L("Every N minutes")
            case .hourly: return L("Hourly")
            case .daily: return L("Daily")
            case .weekdays: return L("Weekdays")
            case .weekly: return L("Weekly")
            case .monthly: return L("Monthly")
            case .custom: return L("Custom")
            }
        }
    }

    public var kind: Kind
    public var oneShotDate: Date
    public var hour: Int
    public var minute: Int
    /// ISO weekdays, 1 for Monday through 7 for Sunday.
    public var weekdays: Set<Int>
    public var monthDay: Int
    public var minuteInterval: Int
    public var customRule: String

    /// The shortest minute loop morphcode runs (supports `/loop 1m ...`).
    public static let minMinuteInterval = 1

    static let dayCodes = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]
    /// Weekday names for ISO weekdays 1 (Monday) through 7, at index weekday - 1.
    public static var dayNames: [String] {
        MorphLocalization.isKorean
            ? ["월", "화", "수", "목", "금", "토", "일"]
            : ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    }

    public init(
        kind: Kind = .daily,
        oneShotDate: Date = Date().addingTimeInterval(3600),
        hour: Int = 9,
        minute: Int = 0,
        weekdays: Set<Int> = [1],
        monthDay: Int = 1,
        minuteInterval: Int = 30,
        customRule: String = ""
    ) {
        self.kind = kind
        self.oneShotDate = oneShotDate
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
        self.monthDay = monthDay
        self.minuteInterval = minuteInterval
        self.customRule = customRule
    }

    /// Reads an existing schedule (either one-shot or recurring) back into the editor model.
    public init(schedule: CodeSchedule) {
        if schedule.isOneShot {
            let parsed = (schedule.runAt ?? schedule.nextRunAt).flatMap(Self.parseISO) ?? Date().addingTimeInterval(3600)
            self.init(kind: .once, oneShotDate: parsed)
        } else {
            self.init(rrule: schedule.rrule)
        }
    }

    private static func parseISO(_ raw: String) -> Date? {
        let wf = ISO8601DateFormatter()
        wf.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = wf.date(from: raw) { return d }
        let st = ISO8601DateFormatter()
        st.formatOptions = [.withInternetDateTime]
        return st.date(from: raw)
    }

    public var oneShotISO: String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: oneShotDate)
    }

    public static func == (lhs: CodeScheduleCadence, rhs: CodeScheduleCadence) -> Bool {
        guard lhs.kind == rhs.kind else { return false }
        if lhs.kind == .once {
            return Int(lhs.oneShotDate.timeIntervalSince1970) == Int(rhs.oneShotDate.timeIntervalSince1970)
        }
        return lhs.hour == rhs.hour
            && lhs.minute == rhs.minute
            && lhs.weekdays == rhs.weekdays
            && lhs.monthDay == rhs.monthDay
            && lhs.minuteInterval == rhs.minuteInterval
            && lhs.customRule == rhs.customRule
    }

    /// Reads a stored rule back into the preset it came from, or into a rule typed by hand.
    public init(rrule: String) {
        self.init()
        let parts = Self.parts(of: rrule)
        let interval = Int(parts["INTERVAL"] ?? "1") ?? 1
        let hours = Self.numbers(parts["BYHOUR"])
        let minutes = Self.numbers(parts["BYMINUTE"])
        let days = (parts["BYDAY"]?.split(separator: ",") ?? []).compactMap { Self.dayCodes.firstIndex(of: String($0)).map { $0 + 1 } }
        let monthDays = Self.numbers(parts["BYMONTHDAY"])
        let oneTime = hours.count <= 1 && minutes.count <= 1
        hour = hours.first ?? 9
        minute = minutes.first ?? 0
        customRule = Self.stripPrefix(rrule)
        switch parts["FREQ"] {
        case "MINUTELY" where hours.isEmpty && minutes.isEmpty && days.isEmpty:
            kind = .everyMinutes
            minuteInterval = interval
        case "HOURLY" where interval == 1 && hours.isEmpty && minutes.count <= 1 && days.isEmpty:
            kind = .hourly
        case "DAILY" where interval == 1 && oneTime && days.isEmpty:
            kind = .daily
        case "WEEKLY" where interval == 1 && oneTime && Set(days) == [1, 2, 3, 4, 5]:
            kind = .weekdays
        case "WEEKLY" where interval == 1 && oneTime && !days.isEmpty:
            kind = .weekly
            weekdays = Set(days)
        case "MONTHLY" where interval == 1 && oneTime && monthDays.count <= 1:
            kind = .monthly
            monthDay = monthDays.first ?? 1
        default:
            kind = .custom
        }
    }

    public var rrule: String {
        let time = "BYHOUR=\(hour);BYMINUTE=\(minute)"
        switch kind {
        case .once:
            return ""
        case .everyMinutes:
            return "FREQ=MINUTELY;INTERVAL=\(max(Self.minMinuteInterval, minuteInterval))"
        case .hourly:
            return "FREQ=HOURLY;BYMINUTE=\(minute)"
        case .daily:
            return "FREQ=DAILY;\(time)"
        case .weekdays:
            return "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;\(time)"
        case .weekly:
            let days = (1...7).filter { weekdays.contains($0) }.map { Self.dayCodes[$0 - 1] }
            return "FREQ=WEEKLY;BYDAY=\((days.isEmpty ? ["MO"] : days).joined(separator: ","));\(time)"
        case .monthly:
            return "FREQ=MONTHLY;BYMONTHDAY=\(monthDay);\(time)"
        case .custom:
            return Self.stripPrefix(customRule)
        }
    }

    /// A rule in the member's words, such as "평일 09:00" or "매월 1일 18:00", worded like the approval cards an agent's
    /// request shows (server/src/plugins/morph-workspace.ts). A rule outside the subset stays as written.
    public static func label(for rrule: String, timezone: String? = nil) -> String {
        let parts = Self.parts(of: rrule)
        let interval = max(1, Int(parts["INTERVAL"] ?? "1") ?? 1)
        let hours = numbers(parts["BYHOUR"])
        let minutes = numbers(parts["BYMINUTE"])
        let times = (hours.isEmpty ? [9] : hours)
            .flatMap { h in (minutes.isEmpty ? [0] : minutes).map { m in String(format: "%02d:%02d", h, m) } }
            .joined(separator: ", ")
        let rawDayCodes = (parts["BYDAY"]?.split(separator: ",") ?? []).map(String.init)
        let localizedDays = dayNames
        let days = rawDayCodes.map { code in
            dayCodes.firstIndex(of: code).map { localizedDays[$0] } ?? code
        }
        let isWeekdays = Set(rawDayCodes) == Set(["MO", "TU", "WE", "TH", "FR"]) && rawDayCodes.count == 5
        let zone = timezone.map { $0.isEmpty || $0 == "Asia/Seoul" ? "" : " (\($0))" } ?? ""
        let words: String
        switch parts["FREQ"] {
        case "MINUTELY":
            words = interval == 1 ? L("Every minute") : L("Every %@ minutes", interval)
        case "HOURLY":
            let at = minutes.isEmpty ? "0" : minutes.map(String.init).joined(separator: ", ")
            if MorphLocalization.isKorean {
                words = interval == 1 ? "매시간 \(at)분" : "\(interval)시간마다 \(at)분"
            } else {
                let padded = minutes.isEmpty ? ":00" : minutes.map { String(format: ":%02d", $0) }.joined(separator: ", ")
                words = interval == 1 ? "Hourly at \(padded)" : "Every \(interval) hours at \(padded)"
            }
        case "DAILY":
            words = interval == 1 ? L("Daily %@", times) : L("Every %1$@ days at %2$@", interval, times)
        case "WEEKLY":
            let sep = MorphLocalization.isKorean ? "·" : ", "
            let named = days.isEmpty ? localizedDays[0] : days.joined(separator: sep)
            if isWeekdays && interval == 1 {
                words = L("Weekdays %@", times)
            } else if interval == 1 {
                words = L("Weekly on %1$@ at %2$@", named, times)
            } else {
                words = L("Every %1$@ weeks on %2$@ at %3$@", interval, named, times)
            }
        case "MONTHLY":
            let monthDays = numbers(parts["BYMONTHDAY"])
            let on = (monthDays.isEmpty ? [1] : monthDays).map(String.init).joined(separator: ", ")
            if interval == 1 {
                words = L("Monthly on day %1$@ at %2$@", on, times)
            } else {
                words = L("Every %1$@ months on day %2$@ at %3$@", interval, on, times)
            }
        default:
            return rrule
        }
        return words + zone
    }

    /// How often a schedule runs, supporting both one-shot and recurring tasks.
    public static func label(for schedule: CodeSchedule) -> String {
        if schedule.isOneShot {
            return L("Once")
        }
        return label(for: schedule.rrule, timezone: schedule.timezone)
    }

    /// Short cadence label for a schedule row, supporting both one-shot and recurring tasks.
    public static func shortLabel(for schedule: CodeSchedule) -> String {
        if schedule.isOneShot {
            return L("Once")
        }
        return shortLabel(for: schedule.rrule)
    }

    /// How often a rule runs in a word or two, such as "매일"/"Daily", "평일"/"Weekdays" or "30분마다"/"Every 30 min".
    public static func shortLabel(for rrule: String) -> String {
        let cadence = CodeScheduleCadence(rrule: rrule)
        switch cadence.kind {
        case .once:
            return L("Once")
        case .everyMinutes:
            return cadence.minuteInterval == 1 ? L("Every minute") : L("Every %@ min", cadence.minuteInterval)
        case .custom:
            return L("Custom schedule")
        default:
            return cadence.kind.label
        }
    }

    static func stripPrefix(_ rule: String) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.uppercased().hasPrefix("RRULE:") ? String(trimmed.dropFirst(6)) : trimmed
    }

    static func parts(of rule: String) -> [String: String] {
        var parts: [String: String] = [:]
        for part in stripPrefix(rule).split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
            if pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty {
                parts[pair[0]] = pair[1]
            }
        }
        return parts
    }

    static func numbers(_ list: String?) -> [Int] {
        (list?.split(separator: ",") ?? []).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Parsed `/loop` composer command backed by morphcode's unified scheduler (`FREQ=MINUTELY|HOURLY|DAILY`).
/// Supports `/loop 5m <prompt>`, `/loop 2h <prompt>`, `/loop <prompt>` (defaults to 10m like Claude Code),
/// and `/loop stop` to pause active loops on the current thread.
public enum CodeLoopCommand: Equatable, Sendable {
    case start(rrule: String, intervalLabel: String, prompt: String)
    case stop
    case help(String)

    public static var usageHelp: String {
        L("Usage: /loop 5m Check CI status (default 10m · stop: /loop stop)")
    }

    public static func parse(_ raw: String) -> CodeLoopCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower == "/loop" || lower.hasPrefix("/loop ") || lower.hasPrefix("/loop\n") || lower.hasPrefix("/loop\t") else {
            return nil
        }
        let rest = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty {
            return .help(usageHelp)
        }
        let restLower = rest.lowercased()
        if ["stop", "off", "cancel", "clear", L("Stop"), L("Cancel"), L("Turn Off")].contains(restLower) {
            return .stop
        }

        // Check whether the first token is an interval like `5m`, `1m`, `2h`, `1d`, `10분`, `1시간`.
        let firstSplit = rest.firstIndex(where: \.isWhitespace)
        let firstToken = firstSplit.map { String(rest[..<$0]) } ?? rest
        let remainder = firstSplit.map { String(rest[$0...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        if let parsed = parseInterval(firstToken) {
            guard !remainder.isEmpty else {
                return .help(L("Enter a prompt to repeat. Example: /loop %@ Check CI status", firstToken))
            }
            return .start(rrule: parsed.rrule, intervalLabel: parsed.label, prompt: remainder)
        }

        // No explicit interval token: default to 10 minutes (matching Claude Code's `/loop` default).
        return .start(rrule: "FREQ=MINUTELY;INTERVAL=10", intervalLabel: L("Every %@ min", 10), prompt: rest)
    }

    static func isValidIntervalToken(_ token: String) -> Bool {
        parseInterval(token) != nil
    }

    private static func parseInterval(_ token: String) -> (rrule: String, label: String)? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffixes: [(suffix: String, freq: String, maxVal: Int)] = [
            ("min", "MINUTELY", 1440),
            ("mins", "MINUTELY", 1440),
            ("m", "MINUTELY", 1440),
            (L("Minute"), "MINUTELY", 1440),
            ("hr", "HOURLY", 168),
            ("hrs", "HOURLY", 168),
            ("h", "HOURLY", 168),
            ("시간", "HOURLY", 168),
            ("d", "DAILY", 365),
            ("일", "DAILY", 365),
        ]
        for spec in suffixes {
            guard t.hasSuffix(spec.suffix) else { continue }
            let numStr = String(t.dropLast(spec.suffix.count))
            guard !numStr.isEmpty, numStr.allSatisfy(\.isNumber), let n = Int(numStr), n >= 1, n <= spec.maxVal else {
                continue
            }
            let rrule = n == 1 && spec.freq != "MINUTELY"
                ? "FREQ=\(spec.freq)"
                : "FREQ=\(spec.freq);INTERVAL=\(n)"
            let label: String
            switch spec.freq {
            case "MINUTELY":
                label = n == 1 ? L("Every minute") : L("Every %@ min", n)
            case "HOURLY":
                label = n == 1 ? L("Hourly") : L("Every %@ hours", n)
            case "DAILY":
                label = n == 1 ? L("Daily") : L("Every %@ days", n)
            default:
                label = "\(n)"
            }
            return (rrule, label)
        }
        return nil
    }
}
