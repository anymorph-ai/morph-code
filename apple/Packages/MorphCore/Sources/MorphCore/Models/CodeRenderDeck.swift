import Foundation

/// Tracks which layers in a multi-tab or multi-destination container have been visited so heavy view trees
/// (`WKWebView`, terminal, lists, scroll views, `NSTextView` composers) mount lazily on first visit and stay
/// warm across subsequent switches without teardown/recreation jank.
public struct MorphKeepAliveDeck<Key: Hashable & Sendable>: Equatable, Sendable {
    public private(set) var mountedKeys: Set<Key>

    public init(initialKey: Key) {
        self.mountedKeys = [initialKey]
    }

    /// Marks `key` as mounted so its layer remains alive after the first visit.
    public mutating func recordVisit(_ key: Key) {
        mountedKeys.insert(key)
    }

    /// Whether `key`'s layer should currently be mounted in the keep-alive container.
    public func isMounted(_ key: Key, active: Key) -> Bool {
        key == active || mountedKeys.contains(key)
    }

    /// Whether `key`'s layer is the currently visible, interactive top layer.
    public func isActive(_ key: Key, active: Key) -> Bool {
        key == active
    }
}

/// Bounded LRU keep-alive deck for dynamic keys such as Morph Code thread conversations.
/// Keeps up to `capacity` recently visited layers mounted in stable insertion order so switching back to a
/// recent thread swaps opacity/hit-testing in 0ms without permuting `ForEach` identity order or leaking memory.
public struct MorphBoundedKeepAliveDeck<Key: Hashable & Sendable>: Equatable, Sendable {
    public let capacity: Int
    /// Keys currently kept warm, in stable insertion order (never permuted on cache hits).
    public private(set) var mountedKeys: [Key]
    /// Keys ordered oldest-to-newest for LRU eviction.
    private var recencyOrder: [Key]

    public init(capacity: Int, initialKey: Key? = nil) {
        self.capacity = max(1, capacity)
        if let initialKey {
            self.mountedKeys = [initialKey]
            self.recencyOrder = [initialKey]
        } else {
            self.mountedKeys = []
            self.recencyOrder = []
        }
    }

    public mutating func recordVisit(_ key: Key) {
        if let idx = recencyOrder.firstIndex(of: key) {
            recencyOrder.remove(at: idx)
        }
        recencyOrder.append(key)
        if !mountedKeys.contains(key) {
            mountedKeys.append(key)
        }
        while mountedKeys.count > capacity {
            guard let evictIdx = recencyOrder.firstIndex(where: { $0 != key }) else { break }
            let evicted = recencyOrder.remove(at: evictIdx)
            mountedKeys.removeAll { $0 == evicted }
        }
    }

    public mutating func remove(_ key: Key) {
        mountedKeys.removeAll { $0 == key }
        recencyOrder.removeAll { $0 == key }
    }

    public mutating func prune(keeping validKeys: Set<Key>, active: Key? = nil) {
        mountedKeys.removeAll { $0 != active && !validKeys.contains($0) }
        recencyOrder.removeAll { $0 != active && !validKeys.contains($0) }
    }

    /// Mounted keys plus `active` (if not yet recorded via `onChange`), in stable order.
    public func effectiveMountedKeys(active: Key?) -> [Key] {
        guard let active, !mountedKeys.contains(active) else {
            return mountedKeys
        }
        return mountedKeys + [active]
    }

    public func isActive(_ key: Key, active: Key?) -> Bool {
        key == active
    }
}

/// Tail-first render window for eager conversation `VStack`s so opening a cold 80-message thread renders only the
/// recent viewport-filling tail on frame 0 and reveals earlier in-memory messages on demand (or for `⌘F` find).
public enum CodeMessageRenderWindow {
    /// Caps cold thread opens to the most recent 12 messages (~6 full Q&A turns, 4-6 viewports) so initial
    /// Markdown/Grid construction stays snappy while keeping earlier in-memory messages one tap away.
    public static let defaultInitialLimit = 12
    public static let revealStep = 30

    public static func visibleSlice<T>(from messages: [T], limit: Int) -> (visible: ArraySlice<T>, hiddenCount: Int) {
        let clampedLimit = max(1, limit)
        guard messages.count > clampedLimit else {
            return (messages[...], 0)
        }
        let startIndex = messages.count - clampedLimit
        return (messages[startIndex...], startIndex)
    }

    public static func nextLimit(currentLimit: Int, totalCount: Int, step: Int = revealStep) -> Int {
        min(totalCount, max(1, currentLimit) + max(1, step))
    }

    public static func limitToInclude(index: Int, totalCount: Int, currentLimit: Int) -> Int {
        guard index >= 0, index < totalCount else { return currentLimit }
        let needed = totalCount - index
        return max(currentLimit, needed)
    }
}
