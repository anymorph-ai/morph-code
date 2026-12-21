import Foundation

/// Bounded browser-style Back/Forward navigation stack and MRU recent item tracker,
/// reusable across Team rooms, Staff panels/chat, Code threads, and Space documents.
public struct MorphNavigationHistory<ID: Hashable & Sendable>: Equatable, Sendable {
    public static var defaultMaxEntries: Int { 100 }
    public static var defaultMaxRecentCount: Int { 30 }

    private let maxEntries: Int
    private let maxRecentCount: Int
    private var backStack: [ID] = []
    private var forwardStack: [ID] = []

    /// Most-recently-used unique IDs, most recent first, capped at `maxRecentCount` (default 30).
    public private(set) var recentIds: [ID] = []

    public init(maxEntries: Int = 100, maxRecentCount: Int = 30) {
        self.maxEntries = max(1, maxEntries)
        self.maxRecentCount = max(1, maxRecentCount)
    }

    /// Records navigating from `previous` to `next`.
    /// When `previous` is non-nil and differs from `next`, pushes `previous` onto the back stack
    /// and clears the forward stack. Always moves `next` to the front of `recentIds`.
    public mutating func recordVisit(from previous: ID?, to next: ID) {
        if let previous, previous != next {
            backStack.append(previous)
            if backStack.count > maxEntries {
                backStack.removeFirst(backStack.count - maxEntries)
            }
            forwardStack.removeAll(keepingCapacity: true)
        }
        touchRecent(next)
    }

    public func canGoBack(isAvailable: (ID) -> Bool = { _ in true }) -> Bool {
        for id in backStack.reversed() {
            if isAvailable(id) {
                return true
            }
        }
        return false
    }

    public func canGoForward(isAvailable: (ID) -> Bool = { _ in true }) -> Bool {
        for id in forwardStack.reversed() {
            if isAvailable(id) {
                return true
            }
        }
        return false
    }

    public mutating func goBack(from current: ID?, isAvailable: (ID) -> Bool = { _ in true }) -> ID? {
        while let candidate = backStack.popLast() {
            guard candidate != current, isAvailable(candidate) else { continue }
            if let current {
                forwardStack.append(current)
                if forwardStack.count > maxEntries {
                    forwardStack.removeFirst(forwardStack.count - maxEntries)
                }
            }
            touchRecent(candidate)
            return candidate
        }
        return nil
    }

    public mutating func goForward(from current: ID?, isAvailable: (ID) -> Bool = { _ in true }) -> ID? {
        while let candidate = forwardStack.popLast() {
            guard candidate != current, isAvailable(candidate) else { continue }
            if let current {
                backStack.append(current)
                if backStack.count > maxEntries {
                    backStack.removeFirst(backStack.count - maxEntries)
                }
            }
            touchRecent(candidate)
            return candidate
        }
        return nil
    }

    public mutating func clear() {
        backStack.removeAll()
        forwardStack.removeAll()
        recentIds.removeAll()
    }

    private mutating func touchRecent(_ id: ID) {
        if let existingIdx = recentIds.firstIndex(of: id) {
            if existingIdx == 0 { return }
            recentIds.remove(at: existingIdx)
        }
        recentIds.insert(id, at: 0)
        if recentIds.count > maxRecentCount {
            recentIds.removeLast(recentIds.count - maxRecentCount)
        }
    }
}

/// Bounded Back/Forward + MRU thread navigation history for Morph Code (`ID == String`).
public typealias CodeNavigationHistory = MorphNavigationHistory<String>
