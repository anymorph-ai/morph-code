import CryptoKit
import Darwin
import Foundation

/// Bounded, persistent on-disk LRU cache for immutable Morph Code media (content-hashed artifact previews,
/// commit-SHA GitHub images, etc.). Survives app restarts so returning to a thread displays images immediately
/// with zero network round-trips.
///
/// Reads are lock-free because writes use atomic rename (`.atomic`). Writes, throttled mtime touches, and LRU
/// pruning run on a dedicated `.utility` serial queue so cache maintenance never stalls scrolling or decoding.
public final class CodeImageDiskCache: @unchecked Sendable {
    #if os(iOS)
    public static let defaultMaxBytes = 96 * 1024 * 1024
    #else
    public static let defaultMaxBytes = 256 * 1024 * 1024
    #endif
    public static let defaultMaxFiles = 800
    public static let defaultMaxEntryBytes = 12 * 1024 * 1024
    public static let defaultMtimeTouchInterval: TimeInterval = 3600

    public static let shared = CodeImageDiskCache()

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private let directory: URL
    private let maxBytes: Int
    private let maxFiles: Int
    private let maxEntryBytes: Int
    private let mtimeTouchInterval: TimeInterval
    private let ioQueue = DispatchQueue(label: "ai.anymorph.morph.CodeImageDiskCache", qos: .utility)
    private var writesSincePrune = 0

    public init(
        directory: URL? = nil,
        maxBytes: Int = CodeImageDiskCache.defaultMaxBytes,
        maxFiles: Int = CodeImageDiskCache.defaultMaxFiles,
        maxEntryBytes: Int = CodeImageDiskCache.defaultMaxEntryBytes,
        mtimeTouchInterval: TimeInterval = CodeImageDiskCache.defaultMtimeTouchInterval
    ) {
        if let directory {
            self.directory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directory = caches.appendingPathComponent("MorphImageCache", isDirectory: true)
        }
        self.maxBytes = max(1024, maxBytes)
        self.maxFiles = max(4, maxFiles)
        self.maxEntryBytes = max(1024, maxEntryBytes)
        self.mtimeTouchInterval = max(0, mtimeTouchInterval)
    }

    /// Lock-free disk read (atomic `.bin` renames guarantee concurrent reader safety).
    /// Dispatches an async mtime touch onto the `.utility` queue only when the file's mtime is older than
    /// `mtimeTouchInterval` (default 1 hour), avoiding a synchronous metadata write on every scroll read.
    public func read(forKey key: String) -> Data? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return nil
        }
        let path = url.path
        if shouldTouchMtime(atPath: path) {
            ioQueue.async {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
            }
        }
        return data
    }

    /// Atomically writes `data` on the cache's `.utility` serial queue and triggers asynchronous LRU pruning when due.
    public func write(_ data: Data, forKey key: String) {
        guard !data.isEmpty, data.count <= maxEntryBytes else { return }
        let url = fileURL(forKey: key)
        ioQueue.sync {
            self.writeOnQueue(data, to: url, asyncPrune: true)
        }
    }

    /// Fire-and-forget write queued onto the `.utility` serial queue without blocking the caller.
    public func writeAsync(_ data: Data, forKey key: String) {
        guard !data.isEmpty, data.count <= maxEntryBytes else { return }
        let url = fileURL(forKey: key)
        ioQueue.async {
            self.writeOnQueue(data, to: url, asyncPrune: false)
        }
    }

    /// Waits until all queued async writes, mtime touches, and prunes have completed.
    public func flushAsyncIO() {
        ioQueue.sync {}
    }

    public func removeAll() {
        ioQueue.sync {
            try? FileManager.default.removeItem(at: self.directory)
            self.writesSincePrune = 0
        }
    }

    /// Forces an immediate LRU prune pass (also used by unit tests).
    public func pruneNow() {
        ioQueue.sync {
            self.pruneOnQueue()
        }
    }

    private func shouldTouchMtime(atPath path: String) -> Bool {
        if mtimeTouchInterval <= 0 {
            return true
        }
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        let mtimeSeconds = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let age = Date().timeIntervalSince1970 - mtimeSeconds
        return age >= mtimeTouchInterval
    }

    private func writeOnQueue(_ data: Data, to url: URL, asyncPrune: Bool) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            writesSincePrune += 1
            if writesSincePrune >= 8 || data.count >= maxBytes / 4 {
                writesSincePrune = 0
                if asyncPrune {
                    ioQueue.async {
                        self.pruneOnQueue()
                    }
                } else {
                    pruneOnQueue()
                }
            }
        } catch {
            // Best-effort cache; ignore disk full / permission errors.
        }
    }

    private func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(68) // 64 hex chars + ".bin"
        let table = Self.hexDigits
        for b in digest {
            bytes.append(table[Int(b >> 4)])
            bytes.append(table[Int(b & 0x0F)])
        }
        bytes.append(0x2E) // '.'
        bytes.append(0x62) // 'b'
        bytes.append(0x69) // 'i'
        bytes.append(0x6E) // 'n'
        return directory.appendingPathComponent(String(decoding: bytes, as: UTF8.self), isDirectory: false)
    }

    private func pruneOnQueue() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }
        struct Entry {
            let url: URL
            let size: Int
            let mtime: Date
        }
        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes = 0
        for u in urls {
            guard let vals = try? u.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            let size = vals.fileSize ?? 0
            let mtime = vals.contentModificationDate ?? .distantPast
            entries.append(Entry(url: u, size: size, mtime: mtime))
            totalBytes += size
        }
        guard entries.count > maxFiles || totalBytes > maxBytes else { return }
        // Evict oldest modified entries first.
        entries.sort { $0.mtime < $1.mtime }
        var remainingCount = entries.count
        for entry in entries {
            if remainingCount <= maxFiles && totalBytes <= maxBytes {
                break
            }
            try? fm.removeItem(at: entry.url)
            totalBytes = max(0, totalBytes - entry.size)
            remainingCount -= 1
        }
    }
}
