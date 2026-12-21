import XCTest
@testable import MorphCore

final class CodeImageDiskCacheTests: XCTestCase {
    func testWriteReadAndLRUEviction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("morph-img-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = CodeImageDiskCache(
            directory: dir,
            maxBytes: 2500,
            maxFiles: 4,
            maxEntryBytes: 2000,
            mtimeTouchInterval: 0
        )

        let payloadA = Data(repeating: 0xAA, count: 1000)
        let payloadB = Data(repeating: 0xBB, count: 1000)
        let payloadC = Data(repeating: 0xCC, count: 1000)

        cache.write(payloadA, forKey: "key-a")
        XCTAssertEqual(cache.read(forKey: "key-a"), payloadA)

        // Advance timestamps slightly so LRU ordering is deterministic.
        Thread.sleep(forTimeInterval: 0.02)
        cache.write(payloadB, forKey: "key-b")
        Thread.sleep(forTimeInterval: 0.02)
        // Touch key-a so key-b becomes the oldest entry.
        XCTAssertEqual(cache.read(forKey: "key-a"), payloadA)
        Thread.sleep(forTimeInterval: 0.02)
        cache.write(payloadC, forKey: "key-c")
        cache.pruneNow()

        // Total would be 3000 > maxBytes (2500), so oldest untouched (key-b) is evicted.
        XCTAssertNil(cache.read(forKey: "key-b"))
        XCTAssertEqual(cache.read(forKey: "key-a"), payloadA)
        XCTAssertEqual(cache.read(forKey: "key-c"), payloadC)

        // Entry larger than maxEntryBytes is skipped without crashing.
        cache.write(Data(repeating: 0xDD, count: 2500), forKey: "too-big")
        XCTAssertNil(cache.read(forKey: "too-big"))

        cache.removeAll()
        XCTAssertNil(cache.read(forKey: "key-a"))
    }
}
