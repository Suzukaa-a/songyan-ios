import CandidateKit
import Foundation
import SkinKit
import XCTest

@testable import AppearanceKit

final class AppearanceStoreCacheTests: XCTestCase {
    private func temporaryDirectory(_ tag: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("appearance-cache-\(tag)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDocument(
        id: String, name: String, accent: String = "#145ACC", collapsedHeight: Double = 46
    ) -> AppearanceDocument {
        var skin = SkinDefinition.systemDefault
        var light = skin.variants.light ?? .init()
        light.colors = (light.colors ?? [:]).merging(["accent": accent]) { _, new in new }
        skin.variants.light = light
        var bar = CandidateBarDefinition.systemDefault
        bar.collapsed.height = collapsedHeight
        return AppearanceDocument(id: id, name: name, skin: skin, candidateBar: bar).normalized()
    }

    private func makeLargeImageSnapshotData(targetPayloadBytes: Int = 1_800_000) throws -> Data {
        var skin = SkinDefinition.systemDefault
        skin.id = "large-image"
        skin.name = "Large Image"
        var light = skin.variants.light ?? .init()
        var background = SkinDefinition.Background()
        background.type = "image"
        background.align = "center"
        // Valid data-URL shape for `verifyImage: false` snapshot reads (~1.8 MB base64 payload).
        let repeated = String(repeating: "A", count: (targetPayloadBytes / 4) * 4)
        background.image = "data:image/png;base64," + repeated
        light.background = background
        skin.variants.light = light
        let document = AppearanceDocument(id: "large-image", name: "Large Image", skin: skin).normalized()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(AppearanceSnapshot(document: document))
    }

    func testRepeatedReadsShareMetadataCacheAcrossStoreInstances() throws {
        let directory = temporaryDirectory("cache-hit")
        defer { try? FileManager.default.removeItem(at: directory) }
        AppearanceStore.clearSnapshotCache()

        let writer = AppearanceStore(directory: directory)
        let document = makeDocument(id: "cached-look", name: "Cached")
        try writer.apply(document)

        // New AppearanceStore instances (as created by RimePaths.sharedAppearanceReadStore()) share the cache.
        let first = AppearanceStore(directory: directory).read()
        XCTAssertEqual(first.source, .applied)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.snapshot.document, document)

        let second = AppearanceStore(directory: directory).read()
        XCTAssertEqual(second, first)

        let third = try AppearanceStore(directory: directory).readSnapshot()
        XCTAssertEqual(third, first.snapshot)

        let metrics = AppearanceStore.snapshotCacheMetrics(for: directory)
        XCTAssertEqual(metrics.misses, 1)
        XCTAssertEqual(metrics.hits, 2)
        XCTAssertEqual(metrics.diskReads, 1)
        XCTAssertEqual(metrics.decodes, 1)
    }

    func testAtomicReplaceInvalidatesCacheViaApplyAndExternalWrite() throws {
        let directory = temporaryDirectory("atomic-invalidate")
        defer { try? FileManager.default.removeItem(at: directory) }
        AppearanceStore.clearSnapshotCache()

        let firstDoc = makeDocument(id: "look-one", name: "One", accent: "#145ACC", collapsedHeight: 44)
        let secondDoc = makeDocument(id: "look-two", name: "Two", accent: "#CC3311", collapsedHeight: 50)
        let thirdDoc = makeDocument(id: "look-three", name: "Three", accent: "#228833", collapsedHeight: 54)

        let store = AppearanceStore(directory: directory)
        try store.apply(firstDoc)
        XCTAssertEqual(store.read().snapshot.document, firstDoc)
        XCTAssertEqual(store.read().snapshot.document, firstDoc)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).diskReads, 1)

        // Replacing via apply(_:) invalidates the cache.
        try store.apply(secondDoc)
        let afterApply = AppearanceStore(directory: directory).read()
        XCTAssertEqual(afterApply.source, .applied)
        XCTAssertEqual(afterApply.snapshot.document, secondDoc)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).diskReads, 2)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).decodes, 2)

        // Simulating a cross-process atomic write (new inode) without calling apply(_:).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let rawSnapshot = try encoder.encode(AppearanceSnapshot(document: thirdDoc))
        try rawSnapshot.write(to: directory.appendingPathComponent("active.json"), options: .atomic)

        let afterExternalReplace = AppearanceStore(directory: directory).read()
        XCTAssertEqual(afterExternalReplace.source, .applied)
        XCTAssertEqual(afterExternalReplace.snapshot.document, thirdDoc)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).diskReads, 3)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).decodes, 3)
    }

    func testDeletingOrCorruptingActiveSnapshotClearsCache() throws {
        let directory = temporaryDirectory("delete-corrupt")
        defer { try? FileManager.default.removeItem(at: directory) }
        AppearanceStore.clearSnapshotCache()

        let store = AppearanceStore(directory: directory)
        let document = makeDocument(id: "valid-look", name: "Valid")
        try store.apply(document)
        XCTAssertEqual(store.read().source, .applied)
        XCTAssertEqual(store.read().source, .applied)
        XCTAssertEqual(AppearanceStore.snapshotCacheMetrics(for: directory).hits, 1)

        // Deleting active.json clears the cache and falls back to system default without error.
        let active = directory.appendingPathComponent("active.json")
        try FileManager.default.removeItem(at: active)
        let afterDelete = store.read()
        XCTAssertEqual(afterDelete.source, .systemDefault)
        XCTAssertNil(afterDelete.error)
        XCTAssertEqual(afterDelete.snapshot.selectedID, AppearanceDocument.systemDefaultID)

        // Re-applying populates cache again; corrupting active.json invalidates cache and reports an error.
        try store.apply(document)
        XCTAssertEqual(store.read().source, .applied)
        try Data("{corrupt".utf8).write(to: active, options: .atomic)
        let afterCorrupt = store.read()
        XCTAssertEqual(afterCorrupt.source, .systemDefault)
        XCTAssertNotNil(afterCorrupt.error)
        XCTAssertThrowsError(try store.readSnapshot())
    }

    func testSinglePassDecodingRejectsUnknownFieldsAtEveryNestingLevel() throws {
        let baseDocument = makeDocument(id: "strict-id", name: "Strict")
        let baseObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: baseDocument.encoded()) as? [String: Any])

        func encode(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object)
        }

        // Snapshot top-level unknown field.
        let snapshotWithExtra: [String: Any] = [
            "selectedID": baseDocument.id,
            "document": baseObject,
            "extra": true,
        ]
        let directory = temporaryDirectory("strict-snapshot")
        defer { try? FileManager.default.removeItem(at: directory) }
        try encode(snapshotWithExtra).write(to: directory.appendingPathComponent("active.json"), options: .atomic)
        let store = AppearanceStore(directory: directory)
        XCTAssertThrowsError(try store.readSnapshot())
        XCTAssertNotNil(store.read().error)

        // Nested SkinDefinition unknown fields.
        let skinMutations: [(String, (inout [String: Any]) -> Void)] = [
            ("skin root", { $0["unexpected"] = 1 }),
            ("variants", { $0["variants"] = ["light": [:], "sepia": [:]] }),
            ("variant", { $0["variants"] = ["light": ["extra": true]] }),
            ("colors", { $0["variants"] = ["light": ["colors": ["neon": "#FFFFFF"]]] }),
            ("typography", { $0["typography"] = ["letterSpacing": 2] }),
            ("keycap", { $0["keycap"] = ["elevation": 4] }),
            ("spacing", { $0["spacing"] = ["margin": 3] }),
        ]
        for (label, mutate) in skinMutations {
            var doc = baseObject
            var skin = try XCTUnwrap(doc["skin"] as? [String: Any])
            mutate(&skin)
            doc["skin"] = skin
            XCTAssertThrowsError(try AppearanceDocument.decode(encode(doc)), label)
        }

        // Nested CandidateBarDefinition unknown fields.
        let barMutations: [(String, (inout [String: Any]) -> Void)] = [
            ("bar root", { $0["unexpected"] = 1 }),
            ("compositionRow", { $0["compositionRow"] = ["height": 20] }),
            ("collapsed", { $0["collapsed"] = ["width": 100] }),
            ("expanded", { $0["expanded"] = ["rows": 5] }),
            ("controls", { $0["controls"] = ["alignment": "center"] }),
        ]
        for (label, mutate) in barMutations {
            var doc = baseObject
            var bar = try XCTUnwrap(doc["candidateBar"] as? [String: Any])
            mutate(&bar)
            doc["candidateBar"] = bar
            XCTAssertThrowsError(try AppearanceDocument.decode(encode(doc)), label)
        }
    }

    func testTwoMegabyteImageSnapshotCacheHitLatencyIsLowerThanColdDecode() throws {
        let directory = temporaryDirectory("benchmark-2mb")
        defer { try? FileManager.default.removeItem(at: directory) }
        AppearanceStore.clearSnapshotCache()

        let snapshotData = try makeLargeImageSnapshotData(targetPayloadBytes: 1_900_000)
        XCTAssertGreaterThan(snapshotData.count, 1_800_000)
        XCTAssertLessThanOrEqual(snapshotData.count, AppearanceDocument.maximumBytesWithImage + 64 * 1024)
        let active = directory.appendingPathComponent("active.json")
        try snapshotData.write(to: active, options: .atomic)

        let store = AppearanceStore(directory: directory)
        let clock = ContinuousClock()

        let coldDuration = clock.measure {
            let result = store.read()
            XCTAssertEqual(result.source, .applied)
            XCTAssertNil(result.error)
        }

        let warmIterations = 20
        let warmTotal = clock.measure {
            for _ in 0..<warmIterations {
                let result = AppearanceStore(directory: directory).read()
                XCTAssertEqual(result.source, .applied)
                XCTAssertNil(result.error)
            }
        }
        let warmAverage = warmTotal / warmIterations

        let metrics = AppearanceStore.snapshotCacheMetrics(for: directory)
        XCTAssertEqual(metrics.misses, 1)
        XCTAssertEqual(metrics.hits, warmIterations)
        XCTAssertEqual(metrics.diskReads, 1)
        XCTAssertEqual(metrics.decodes, 1)
        XCTAssertLessThan(warmAverage, coldDuration)
    }
}
