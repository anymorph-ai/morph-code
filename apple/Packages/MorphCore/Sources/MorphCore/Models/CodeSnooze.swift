import Foundation

// Snooze choices and wake labels for Morph Code threads.
//
// The rules follow T3 Code's thread sidebar (MIT licensed): a short list of durations and clock times shown soonest
// first with one row per wake minute, labels that follow the real day gap, a wake so far out it never comes for
// "Indefinitely", and a compact countdown beside each snoozed thread.

/// One entry of the snooze menu before it is resolved against the clock.
public enum CodeSnoozePresetSetting: Hashable, Sendable {
    /// A duration from now.
    case after(minutes: Int)
    /// A clock time on a day.
    case at(day: Day, hour: Int, minute: Int)

    public enum Day: Hashable, Sendable {
        case today
        case tomorrow
        /// The next such weekday, never today. `Calendar` numbering: 1 is Sunday and 7 is Saturday.
        case weekday(Int)
    }

    /// In 1 hour, in 3 hours, this evening, tomorrow morning and next Monday morning.
    public static let defaults: [CodeSnoozePresetSetting] = [
        .after(minutes: 60),
        .after(minutes: 180),
        .at(day: .today, hour: 18, minute: 0),
        .at(day: .tomorrow, hour: 9, minute: 0),
        .at(day: .weekday(2), hour: 9, minute: 0),
    ]

    public var id: String {
        switch self {
        case .after(let minutes):
            return "after:\(minutes)"
        case .at(let day, let hour, let minute):
            let dayId: String
            switch day {
            case .today: dayId = "today"
            case .tomorrow: dayId = "tomorrow"
            case .weekday(let weekday): dayId = "weekday\(weekday)"
            }
            return String(format: "at:%@:%02d:%02d", dayId, hour, minute)
        }
    }
}

/// One row of the snooze menu: what it is called, when it wakes, and the wake time to send.
public struct CodeSnoozePreset: Identifiable, Hashable, Sendable {
    public let id: String
    /// "In 1 hour", "This evening", "Tomorrow", "Next week" or "Indefinitely".
    public let label: String
    /// The wake time beside the label: "6:00 PM", or "Mon 9:00 AM" when the label does not name the day.
    public let detail: String
    public let until: Date
    public let isIndefinite: Bool
    /// SF Symbol name for the row.
    public let symbol: String

    public init(id: String, label: String, detail: String, until: Date, isIndefinite: Bool = false, symbol: String = "clock") {
        self.id = id
        self.label = label
        self.detail = detail
        self.until = until
        self.isIndefinite = isIndefinite
        self.symbol = symbol
    }

    /// The `snoozedUntil` value this row sends.
    public var untilISO: String {
        isIndefinite ? CodeSnooze.indefiniteUntilISO : CodeSnooze.isoString(from: until)
    }
}

public enum CodeSnooze {
    /// A wake so far out it never comes: the thread stays snoozed until it is woken by hand or needs the member.
    public static let indefiniteUntilISO = "9999-12-31T23:59:59Z"

    public static let indefinitePresetId = "indefinite"

    private static let indefiniteThreshold: Date = {
        var components = DateComponents()
        components.year = 9999
        components.month = 1
        components.day = 1
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: components) ?? .distantFuture
    }()

    public static func isIndefinite(_ date: Date?) -> Bool {
        guard let date else { return false }
        return date >= indefiniteThreshold
    }

    public static func isIndefinite(iso: String?) -> Bool {
        guard let raw = iso?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        return isIndefinite(parse(raw))
    }

    /// The snooze menu at `now`: soonest first, one row per wake minute, with "Indefinitely" last.
    /// A clock time that has already passed today is left out.
    public static func presets(
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale? = nil,
        settings: [CodeSnoozePresetSetting] = CodeSnoozePresetSetting.defaults,
        includesIndefinite: Bool = true
    ) -> [CodeSnoozePreset] {
        let locale = locale ?? activeLocale
        let resolved = settings.enumerated().compactMap { index, setting in
            resolve(setting, now: now, calendar: calendar, locale: locale).map { (index, $0) }
        }
        // Sorted by wake minute and then by the order given, so of two rows waking in the same minute the earlier
        // setting stays.
        let sorted = resolved.sorted { lhs, rhs in
            let lm = wakeMinute(lhs.1.until)
            let rm = wakeMinute(rhs.1.until)
            return lm == rm ? lhs.0 < rhs.0 : lm < rm
        }
        var seen = Set<Int>()
        var rows = sorted.compactMap { _, preset in
            seen.insert(wakeMinute(preset.until)).inserted ? preset : nil
        }
        if includesIndefinite {
            rows.append(CodeSnoozePreset(
                id: indefinitePresetId,
                label: L("Indefinitely__snooze"),
                detail: "∞",
                until: parse(indefiniteUntilISO) ?? .distantFuture,
                isIndefinite: true,
                symbol: "infinity"
            ))
        }
        return rows
    }

    /// One setting at `now`, or nil for a clock time that has passed.
    public static func resolve(
        _ setting: CodeSnoozePresetSetting,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale? = nil
    ) -> CodeSnoozePreset? {
        let locale = locale ?? activeLocale
        let wake: Date
        var daysAhead = 0
        var labelNamesDay = false
        let label: String
        let symbol: String
        switch setting {
        case .after(let minutes):
            wake = now.addingTimeInterval(TimeInterval(minutes) * 60)
            label = durationLabel(minutes: minutes)
            symbol = "clock"
        case .at(let day, let hour, let minute):
            switch day {
            case .today:
                daysAhead = 0
            case .tomorrow:
                daysAhead = 1
            case .weekday(let weekday):
                let today = calendar.component(.weekday, from: now)
                let gap = (weekday - today + 7) % 7
                daysAhead = gap == 0 ? 7 : gap
            }
            // Advances by calendar days and not by 24 hours, so a daylight saving change keeps the local day.
            let startOfToday = calendar.startOfDay(for: now)
            guard let targetDay = calendar.date(byAdding: .day, value: daysAhead, to: startOfToday),
                  let target = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: targetDay) else {
                return nil
            }
            guard target > now else { return nil }
            wake = target
            // The label follows the real day gap, so a Monday choice on a Sunday reads "Tomorrow".
            if daysAhead == 0 {
                label = hour < 12 ? L("This morning") : (hour < 17 ? L("This afternoon") : L("This evening"))
                symbol = hour < 12 ? "sunrise" : (hour < 17 ? "sun.max" : "sunset")
                labelNamesDay = true
            } else if daysAhead == 1 {
                label = L("Tomorrow")
                symbol = "sunrise"
                labelNamesDay = true
            } else if case .weekday(2) = day {
                label = L("Next week")
                symbol = "calendar"
            } else {
                label = weekdayLabel(wake, calendar: calendar, locale: locale, style: "EEEE")
                symbol = "calendar"
                labelNamesDay = true
            }
        }
        let time = timeLabel(wake, calendar: calendar, locale: locale)
        // A duration and "Next week" do not name the wake day, so a wake on another day shows it.
        let sameDay = calendar.isDate(wake, inSameDayAs: now)
        let detail = (labelNamesDay || sameDay)
            ? time
            : "\(weekdayLabel(wake, calendar: calendar, locale: locale, style: "EEE")) \(time)"
        return CodeSnoozePreset(id: setting.id, label: label, detail: detail, until: wake, symbol: symbol)
    }

    /// The countdown beside a snoozed thread: "∞", "12m", "3h" or "2d", and "now" once the wake time has passed.
    public static func wakeLabel(until: Date?, now: Date = Date()) -> String {
        guard let until else { return L("now__snooze") }
        if isIndefinite(until) { return "∞" }
        guard until > now else { return L("now__snooze") }
        // Counts clock minutes, so 10:00:50 to 10:01:10 reads one minute.
        let minutes = max(1, wakeMinute(until) - wakeMinute(now))
        if minutes < 60 { return L("%@m__snooze", minutes) }
        if minutes < 24 * 60 { return L("%@h__snooze", Int((Double(minutes) / 60).rounded(.up))) }
        return L("%@d__snooze", Int((Double(minutes) / (24 * 60)).rounded(.up)))
    }

    public static func wakeLabel(iso: String?, now: Date = Date()) -> String {
        guard let raw = iso?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return L("now__snooze")
        }
        return wakeLabel(until: parse(raw), now: now)
    }

    /// When a snooze ends, for a toast or tooltip: "Indefinitely", "6:00 PM" today or "Mon 9:00 AM" on another day.
    public static func wakeDescription(
        until: Date?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale? = nil
    ) -> String? {
        guard let until else { return nil }
        if isIndefinite(until) { return L("Indefinitely__snooze") }
        let locale = locale ?? activeLocale
        let time = timeLabel(until, calendar: calendar, locale: locale)
        if calendar.isDate(until, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(until, inSameDayAs: tomorrow) {
            return "\(L("Tomorrow")) \(time)"
        }
        let dayGap = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: until)).day ?? 0
        if dayGap > 0 && dayGap < 7 {
            return "\(weekdayLabel(until, calendar: calendar, locale: locale, style: "EEE")) \(time)"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return "\(formatter.string(from: until)) \(time)"
    }

    public static func isoString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - Private

    private static var activeLocale: Locale {
        Locale(identifier: MorphLocalization.activeCodeUntracked == "ko" ? "ko_KR" : "en_US")
    }

    private static func parse(_ iso: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: iso) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso)
    }

    private static func wakeMinute(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 60).rounded(.down))
    }

    /// "In 3 hours", "In 90 minutes" or "In 2 days": the largest unit that divides evenly.
    private static func durationLabel(minutes: Int) -> String {
        if minutes % (24 * 60) == 0 {
            let days = minutes / (24 * 60)
            return days == 1 ? L("In 1 day") : L("In %@ days", days)
        }
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return hours == 1 ? L("In 1 hour") : L("In %@ hours", hours)
        }
        return minutes == 1 ? L("In 1 minute") : L("In %@ minutes", minutes)
    }

    private static func timeLabel(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        // Newer system locales put a narrow no-break space before AM and PM; a plain space reads the same.
        return formatter.string(from: date)
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func weekdayLabel(_ date: Date, calendar: Calendar, locale: Locale, style: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateFormat = style
        return formatter.string(from: date)
    }
}

public extension CodeThread {
    /// Whether this thread is snoozed with no wake time, until it is woken by hand or needs the member.
    var isIndefinitelySnoozed: Bool {
        !isScheduleSnoozed && CodeSnooze.isIndefinite(snoozedUntilDate)
    }
}
