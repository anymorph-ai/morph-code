import Foundation
import Observation
import os

/// User-selectable UI language preference for Morph / Morph Code.
public enum MorphAppLanguage: String, CaseIterable, Identifiable, Sendable, Codable {
    case system
    case ko
    case en

    public var id: String { rawValue }

    /// Native display label shown in Settings. Explicit languages stay in their own script
    /// so users can always switch back regardless of the active UI language.
    public var pickerLabel: String {
        switch self {
        case .system: return L("System")
        case .ko: return "한국어"
        case .en: return "English"
        }
    }
}

/// Thread-safe, `@Observable` localization engine backed by standard Apple `.lproj/Localizable.strings`
/// inside `MorphCore`'s `Bundle.module`.
///
/// Reading `L(...)` inside any SwiftUI view body registers an `Observation` dependency on `revision`,
/// so toggling the language in Settings updates every visible SwiftUI view in-place without
/// destroying view state or restarting the app.
public final class MorphLocalization: Observable, @unchecked Sendable {
    public static let shared = MorphLocalization()
    public static let userDefaultsKey = "morph.appLanguage"

    private struct State {
        var preference: MorphAppLanguage
        var resolvedCode: String
        var overrideCode: String?
        var revision: UInt64 = 0
        var appGroupSuite: String?
    }

    private let registrar = ObservationRegistrar()
    private let stateLock: OSAllocatedUnfairLock<State>
    private let enBundle: Bundle
    private let koBundle: Bundle

    private init() {
        let enPath = Bundle.module.path(forResource: "en", ofType: "lproj")
        let koPath = Bundle.module.path(forResource: "ko", ofType: "lproj")
        self.enBundle = enPath.flatMap(Bundle.init(path:)) ?? Bundle.module
        self.koBundle = koPath.flatMap(Bundle.init(path:)) ?? Bundle.module

        let envRaw = ProcessInfo.processInfo.environment["MORPH_APP_LANGUAGE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let savedRaw = UserDefaults.standard.string(forKey: Self.userDefaultsKey)
        let pref = envRaw.flatMap(MorphAppLanguage.init(rawValue:))
            ?? savedRaw.flatMap(MorphAppLanguage.init(rawValue:))
            ?? .system
        let resolved = Self.resolveCode(for: pref)
        self.stateLock = OSAllocatedUnfairLock(initialState: State(preference: pref, resolvedCode: resolved))
    }

    /// Optional shared App Group UserDefaults suite (used on iOS to share language with widgets).
    public static func registerAppGroupSuite(_ suiteName: String) {
        let shouldReload = shared.stateLock.withLock { state -> Bool in
            state.appGroupSuite = suiteName
            if UserDefaults.standard.string(forKey: userDefaultsKey) == nil,
               let sharedRaw = UserDefaults(suiteName: suiteName)?.string(forKey: userDefaultsKey),
               let pref = MorphAppLanguage(rawValue: sharedRaw) {
                state.preference = pref
                state.resolvedCode = resolveCode(for: pref)
                state.revision &+= 1
                return true
            }
            if let suite = UserDefaults(suiteName: suiteName) {
                suite.set(state.preference.rawValue, forKey: userDefaultsKey)
            }
            return false
        }
        if shouldReload {
            shared.registrar.withMutation(of: shared, keyPath: \.revision) {}
        }
    }

    /// Monotonically incremented whenever the active UI language changes.
    public var revision: UInt64 {
        registrar.access(self, keyPath: \.revision)
        return stateLock.withLock { $0.revision }
    }

    /// Currently saved language preference (`.system`, `.ko`, or `.en`).
    public static var preference: MorphAppLanguage {
        shared.registrar.access(shared, keyPath: \.revision)
        return shared.stateLock.withLock { $0.preference }
    }

    /// Effective resolved language code (`"ko"` or `"en"`).
    public static var activeCode: String {
        shared.registrar.access(shared, keyPath: \.revision)
        return shared.stateLock.withLock { $0.overrideCode ?? $0.resolvedCode }
    }

    /// Effective resolved language code without registering SwiftUI Observation tracking
    /// (useful for non-UI background workers / network headers).
    public static var activeCodeUntracked: String {
        shared.stateLock.withLock { $0.overrideCode ?? $0.resolvedCode }
    }

    public static var isKorean: Bool {
        activeCode == "ko"
    }

    public static var effectiveLocale: Locale {
        Locale(identifier: isKorean ? "ko_KR" : "en_US")
    }

    public static var acceptLanguageHeader: String {
        activeCodeUntracked == "ko" ? "ko-KR,ko;q=0.9,en;q=0.5" : "en-US,en;q=0.9"
    }

    /// Applies and persists a new UI language preference, immediately invalidating observing SwiftUI views.
    public static func setLanguage(_ language: MorphAppLanguage, persist: Bool = true) {
        let resolved = resolveCode(for: language)
        let suiteName: String? = shared.registrar.withMutation(of: shared, keyPath: \.revision) {
            shared.stateLock.withLock { state in
                state.preference = language
                state.resolvedCode = resolved
                state.revision &+= 1
                return state.appGroupSuite
            }
        }
        guard persist else { return }
        let defaults = UserDefaults.standard
        defaults.set(language.rawValue, forKey: userDefaultsKey)
        switch language {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .ko:
            defaults.set(["ko"], forKey: "AppleLanguages")
        case .en:
            defaults.set(["en"], forKey: "AppleLanguages")
        }
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            suite.set(language.rawValue, forKey: userDefaultsKey)
        }
    }

    /// Resolves the OS system language without being confused by an in-app `AppleLanguages` override.
    public static func resolveSystemLanguageCode() -> String {
        let globalLanguages = UserDefaults.standard
            .persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        let candidates = (globalLanguages?.isEmpty == false ? globalLanguages : nil) ?? Locale.preferredLanguages
        if let first = candidates.first?.lowercased(), first.hasPrefix("ko") {
            return "ko"
        }
        return "en"
    }

    private static func resolveCode(for preference: MorphAppLanguage) -> String {
        switch preference {
        case .ko: return "ko"
        case .en: return "en"
        case .system: return resolveSystemLanguageCode()
        }
    }

    private func bundle(for code: String) -> Bundle {
        code == "ko" ? koBundle : enBundle
    }

    public static func localized(_ key: String) -> String {
        shared.registrar.access(shared, keyPath: \.revision)
        let code = shared.stateLock.withLock { $0.overrideCode ?? $0.resolvedCode }
        let b = shared.bundle(for: code)
        let value = b.localizedString(forKey: key, value: "\u{0007}__MISSING__", table: nil)
        if value != "\u{0007}__MISSING__" {
            return value
        }
        let fallback = shared.enBundle.localizedString(forKey: key, value: key, table: nil)
        return fallback
    }

    public static func localized(_ key: String, args: [Any]) -> String {
        let template = localized(key)
        guard !args.isEmpty else { return template }
        let locale = Locale(identifier: activeCodeUntracked == "ko" ? "ko_KR" : "en_US")
        let nsArgs: [CVarArg] = args.map { String(describing: $0) as NSString }
        return String(format: template, locale: locale, arguments: nsArgs)
    }

    public static var resourceBundleURL: URL {
        Bundle.module.bundleURL
    }

    public static func resource(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, bundle: .atURL(Bundle.module.bundleURL))
    }

    /// Loads the full key-value dictionary for a given `.lproj` code (`"en"` or `"ko"`). Used in tests.
    public static func stringsTable(for code: String) -> [String: String]? {
        guard let path = Bundle.module.path(forResource: "Localizable", ofType: "strings", inDirectory: "\(code).lproj"),
              let dict = NSDictionary(contentsOfFile: path) as? [String: String] else {
            return nil
        }
        return dict
    }

    /// Temporarily overrides the active language for deterministic unit tests.
    public static func withLanguage<T>(_ language: MorphAppLanguage, perform body: () throws -> T) rethrows -> T {
        let code = resolveCode(for: language)
        let previous = shared.stateLock.withLock { state -> String? in
            let prev = state.overrideCode
            state.overrideCode = code
            state.revision &+= 1
            return prev
        }
        defer {
            shared.stateLock.withLock { state in
                state.overrideCode = previous
                state.revision &+= 1
            }
        }
        return try body()
    }
}

/// Looks up a localized string for the active Morph language (`en` / `ko`).
@inline(__always)
public func L(_ key: String) -> String {
    MorphLocalization.localized(key)
}

@inline(__always)
public func L(_ key: String, _ a1: Any) -> String {
    MorphLocalization.localized(key, args: [a1])
}

@inline(__always)
public func L(_ key: String, _ a1: Any, _ a2: Any) -> String {
    MorphLocalization.localized(key, args: [a1, a2])
}

@inline(__always)
public func L(_ key: String, _ a1: Any, _ a2: Any, _ a3: Any) -> String {
    MorphLocalization.localized(key, args: [a1, a2, a3])
}

@inline(__always)
public func L(_ key: String, _ a1: Any, _ a2: Any, _ a3: Any, _ a4: Any) -> String {
    MorphLocalization.localized(key, args: [a1, a2, a3, a4])
}

@inline(__always)
public func L(_ key: String, _ a1: Any, _ a2: Any, _ a3: Any, _ a4: Any, _ a5: Any) -> String {
    MorphLocalization.localized(key, args: [a1, a2, a3, a4, a5])
}

@inline(__always)
public func L(_ key: String, args: [Any]) -> String {
    MorphLocalization.localized(key, args: args)
}
