import CryptoKit
import Foundation
import XCTest
import os

@testable import PackageManager

/// Offline tests for bounded concurrent acquisition, shared batch transport reuse,
/// deterministic ordering, wall-clock speedup, and validation/cancellation parity.
final class ConcurrentAcquisitionTests: XCTestCase {
    override func tearDown() {
        ConcurrentFixtureProtocol.reset()
        super.tearDown()
    }

    func testBatchSharesOneTransportAcrossExpandExplicitFetchAndDependencies() async throws {
        let revMain = String(repeating: "1", count: 40)
        let revExtra = String(repeating: "2", count: 40)
        let demoSchema = Data("schema:\n  schema_id: demo\n  name: Demo\ntranslator:\n  dictionary: demo\n".utf8)
        let demoDict = Data("name: demo\nimport_tables:\n  - dep_a\n  - dep_b\n  - dep_c\n".utf8)
        let extraDict = Data("name: extra\n".utf8)

        var responses: [ConcurrentFixtureProtocol.Response] = [
            .init(
                path: "/rime/plum/\(RimeSourceOrder.plumRevision)/test-packages.conf",
                body: Data("package_list=(\n  owner/main\n  owner/extra\n)\n".utf8),
                delay: 0.01),
            .init(
                path: "/rime/plum/\(RimeSourceOrder.plumRevision)/preset-packages.conf",
                body: Data("package_list=(\n  dep-a\n  dep-b\n  dep-c\n  dep-d\n  dep-e\n  dep-f\n)\n".utf8),
                delay: 0.01),
        ]
        responses += Self.repoResponses(
            repository: "owner/main", revision: revMain,
            files: ["demo.schema.yaml": demoSchema, "demo.dict.yaml": demoDict],
            delay: 0.03)
        responses += Self.repoResponses(
            repository: "owner/extra", revision: revExtra,
            files: ["extra.dict.yaml": extraDict],
            delay: 0.03)

        for (index, letter) in ["a", "b", "c", "d", "e", "f"].enumerated() {
            let repo = "rime/rime-dep-\(letter)"
            let rev = String(repeating: String(index + 3), count: 40)
            let fileName = "dep_\(letter).dict.yaml"
            let content = Data("name: dep_\(letter)\n".utf8)
            responses.append(
                .init(
                    path: "/repos/\(repo)/git/trees/HEAD",
                    body: Self.treeJSON([(fileName, content.count)]),
                    delay: 0.04))
            responses += Self.repoResponses(
                repository: repo, revision: rev,
                files: [fileName: content],
                delay: 0.04)
        }

        ConcurrentFixtureProtocol.plan = responses
        let marker = "batch-\(UUID().uuidString)"
        let batch = RimeSourceAcquisitionBatch(
            configuration: ConcurrentFixtureProtocol.configuration(marker: marker),
            maxConcurrentTransfers: 4)
        defer { batch.invalidate() }

        let orders = try await batch.expand(":test")
        XCTAssertEqual(orders.map(\.repository), ["owner/main", "owner/extra"])

        let explicit = try await batch.fetch(orders)
        XCTAssertEqual(explicit.map(\.order.repository), ["owner/main", "owner/extra"])

        let resolved = try await batch.acquireDependencies(for: explicit)
        XCTAssertEqual(
            resolved.map(\.order.repository),
            ["rime/rime-dep-a", "rime/rime-dep-b", "rime/rime-dep-c", "owner/main", "owner/extra"])
        XCTAssertEqual(resolved.prefix(3).map(\.isDependency), [true, true, true])
        XCTAssertEqual(resolved.suffix(2).map(\.isDependency), [false, false])

        XCTAssertFalse(ConcurrentFixtureProtocol.transportMarkers.isEmpty)
        XCTAssertTrue(
            ConcurrentFixtureProtocol.transportMarkers.allSatisfy { $0 == marker },
            "expand, explicit fetch, and dependency resolution must share one transport")
        XCTAssertGreaterThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, 2,
            "batch transfers must overlap concurrently")
        XCTAssertLessThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, 4,
            "batch transfers must never exceed configured concurrency bound")
    }

    func testMultiOrderFetchPreservesCallerOrderDespiteOutOfOrderCompletion() async throws {
        let specs: [(repo: String, delay: TimeInterval)] = [
            ("owner/first", 0.10),
            ("owner/second", 0.06),
            ("owner/third", 0.03),
            ("owner/fourth", 0.005),
        ]
        var responses: [ConcurrentFixtureProtocol.Response] = []
        for (index, spec) in specs.enumerated() {
            let rev = String(repeating: String(index + 1), count: 40)
            responses += Self.repoResponses(
                repository: spec.repo, revision: rev,
                files: ["item\(index).dict.yaml": Data("name: item\(index)\n".utf8)],
                delay: spec.delay)
        }
        ConcurrentFixtureProtocol.plan = responses
        let batch = RimeSourceAcquisitionBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 6)
        defer { batch.invalidate() }

        let orders = try specs.map { try RimeSourceOrder($0.repo) }
        let acquired = try await batch.fetch(orders)
        XCTAssertEqual(acquired.map(\.order.repository), specs.map(\.repo))
        XCTAssertGreaterThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 2)
        XCTAssertLessThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 6)
    }

    func testAcquiredRimeSourceFetchWallClockSpeedupAndConcurrencyBound() async throws {
        let revision = String(repeating: "a", count: 40)
        var files: [String: Data] = [:]
        for index in 0..<12 {
            files["dict_\(String(format: "%02d", index)).dict.yaml"] = Data("name: d\(index)\n".utf8)
        }
        let responses = Self.repoResponses(
            repository: "owner/multi", revision: revision, files: files, delay: 0.05)

        ConcurrentFixtureProtocol.plan = responses
        let sequentialTransport = HTTPSResourceTransport(
            configuration: ConcurrentFixtureProtocol.configuration(), maxConcurrentTransfers: 1)
        defer { sequentialTransport.invalidate() }
        let seqStart = ContinuousClock.now
        let seqSource = try await AcquiredRimeSource.fetch(
            try RimeSourceOrder("owner/multi"),
            sourceBudget: RecipeResourceBudget.sourceTotal,
            modelBudget: RecipeResourceBudget.modelTotal,
            progress: { _ in },
            transport: sequentialTransport)
        let seqElapsed = seqStart.duration(to: .now)
        XCTAssertEqual(ConcurrentFixtureProtocol.peakInFlight, 1)

        ConcurrentFixtureProtocol.reset()
        ConcurrentFixtureProtocol.plan = responses
        let concurrentTransport = HTTPSResourceTransport(
            configuration: ConcurrentFixtureProtocol.configuration(), maxConcurrentTransfers: 6)
        defer { concurrentTransport.invalidate() }
        let parStart = ContinuousClock.now
        let parSource = try await AcquiredRimeSource.fetch(
            try RimeSourceOrder("owner/multi"),
            sourceBudget: RecipeResourceBudget.sourceTotal,
            modelBudget: RecipeResourceBudget.modelTotal,
            progress: { _ in },
            transport: concurrentTransport)
        let parElapsed = parStart.duration(to: .now)

        XCTAssertEqual(parSource.files, seqSource.files)
        XCTAssertGreaterThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, 2,
            "file downloads must overlap concurrently")
        XCTAssertLessThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, 6,
            "file downloads must stay within concurrency bound")
        XCTAssertLessThan(
            Self.seconds(parElapsed), Self.seconds(seqElapsed) * 0.55,
            "bounded concurrent fetch (\(parElapsed)) should be significantly faster than sequential (\(seqElapsed))")
    }

    func testRecipePackageManagerPrefetchConcurrentOverlapAndValidation() async throws {
        let revision = String(repeating: "b", count: 40)
        var files: [String: Data] = [
            "a.schema.yaml": Data("schema: {schema_id: a}\n".utf8),
            "LICENSE": Data("license".utf8),
            "recipe.yaml": Data("recipe: {}\n".utf8),
        ]
        for index in 0..<9 {
            files["d\(index).dict.yaml"] = Data("name: d\(index)\n".utf8)
        }
        let manifest = RecipeManifest(
            id: "test", repository: "user/test", revision: revision,
            recipePath: "recipe.yaml", license: "LICENSE", schemaID: "a", requiredComponents: [],
            files: files.keys.sorted().map { path in
                let body = files[path]!
                return .init(path: path, sha256: sha256Hex(body), size: body.count)
            }, origin: nil)
        let responses = files.map { path, body in
            ConcurrentFixtureProtocol.Response(
                path: "/user/test/\(revision)/\(path)", body: body, delay: 0.05)
        }

        ConcurrentFixtureProtocol.plan = responses
        let seqManager = RecipePackageManager(
            rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("seq-" + UUID().uuidString),
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 1)
        let seqStart = ContinuousClock.now
        let seqPrepared = try await seqManager.prefetch(manifest)
        let seqElapsed = seqStart.duration(to: .now)
        XCTAssertEqual(ConcurrentFixtureProtocol.peakInFlight, 1)

        ConcurrentFixtureProtocol.reset()
        ConcurrentFixtureProtocol.plan = responses
        let parManager = RecipePackageManager(
            rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("par-" + UUID().uuidString),
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 6)
        let parStart = ContinuousClock.now
        let parPrepared = try await parManager.prefetch(manifest)
        let parElapsed = parStart.duration(to: .now)

        XCTAssertEqual(parPrepared.bytes, seqPrepared.bytes)
        XCTAssertGreaterThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 2)
        XCTAssertLessThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 6)
        XCTAssertLessThan(Self.seconds(parElapsed), Self.seconds(seqElapsed) * 0.55)

        // Injectable fetch closure also runs concurrently within the bound and preserves SHA-256 checks.
        let fixtures = files
        let tracker = ConcurrencyTracker()
        let injectedManager = RecipePackageManager(
            rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("inj-" + UUID().uuidString),
            fetch: { url in
                tracker.enter()
                defer { tracker.leave() }
                try await Task.sleep(for: .milliseconds(40))
                return fixtures[url.lastPathComponent]!
            })
        let injectedPrepared = try await injectedManager.prefetch(manifest)
        XCTAssertEqual(injectedPrepared.bytes, files)
        XCTAssertGreaterThanOrEqual(tracker.peak, 2)
        XCTAssertLessThanOrEqual(tracker.peak, HTTPSResourceTransport.defaultMaxConcurrentTransfers)

        let corruptManager = RecipePackageManager(
            rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("bad-" + UUID().uuidString),
            fetch: { url in
                if url.lastPathComponent == "d3.dict.yaml" {
                    return Data("name: tampered\n".utf8)
                }
                return fixtures[url.lastPathComponent]!
            })
        do {
            _ = try await corruptManager.prefetch(manifest)
            XCTFail("Corrupted SHA-256 was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource(let path) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(path, "d3.dict.yaml")
        }
    }

    func testCombinedBudgetValidationAcrossConcurrentOrders() async throws {
        let payload = Data(repeating: 0x61, count: 60)
        ConcurrentFixtureProtocol.plan =
            Self.repoResponses(
                repository: "owner/one", revision: String(repeating: "1", count: 40),
                files: ["one.dict.yaml": payload], delay: 0.02)
            + Self.repoResponses(
                repository: "owner/two", revision: String(repeating: "2", count: 40),
                files: ["two.dict.yaml": payload], delay: 0.02)

        let batch = RimeSourceAcquisitionBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 4)
        defer { batch.invalidate() }
        let orders = try [RimeSourceOrder("owner/one"), RimeSourceOrder("owner/two")]
        do {
            _ = try await batch.fetch(orders, sourceBudget: 100)
            XCTFail("Combined source budget overrun was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }
    }

    func testModelStaysDiskBackedAndGitLFSPointerFailsConcurrentFetch() async throws {
        let modelBytes = Data("grammar-model-bytes".utf8)
        let dictBytes = Data("name: ok\n".utf8)
        let rev = String(repeating: "c", count: 40)
        ConcurrentFixtureProtocol.plan = Self.repoResponses(
            repository: "owner/with-model", revision: rev,
            files: ["model.gram": modelBytes, "ok.dict.yaml": dictBytes],
            delay: 0.02)

        let batch = RimeSourceAcquisitionBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 4)
        defer { batch.invalidate() }
        let acquired = try await batch.fetch(try RimeSourceOrder("owner/with-model"))
        XCTAssertNil(acquired.files["model.gram"], "model payloads must stay disk-backed, not buffered in files")
        let model = try XCTUnwrap(acquired.models["model.gram"])
        XCTAssertEqual(try Data(contentsOf: model.url), modelBytes)
        XCTAssertEqual(acquired.files["ok.dict.yaml"], dictBytes)

        ConcurrentFixtureProtocol.reset()
        let lfsPointer = Data("version https://git-lfs.github.com/spec/v1\noid sha256:0000\nsize 123\n".utf8)
        ConcurrentFixtureProtocol.plan = Self.repoResponses(
            repository: "owner/with-lfs", revision: rev,
            files: ["model.gram": modelBytes, "lfs.dict.yaml": lfsPointer],
            delay: 0.02)
        do {
            _ = try await batch.fetch(try RimeSourceOrder("owner/with-lfs"))
            XCTFail("Git LFS pointer was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }
    }

    func testCancellationStopsBatchFetchPromptly() async throws {
        let rev = String(repeating: "d", count: 40)
        var files: [String: Data] = [:]
        for index in 0..<8 {
            files["slow_\(index).dict.yaml"] = Data("name: slow\(index)\n".utf8)
        }
        ConcurrentFixtureProtocol.plan = Self.repoResponses(
            repository: "owner/slow", revision: rev, files: files, delay: 0.5)

        let batch = RimeSourceAcquisitionBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 4)
        defer { batch.invalidate() }
        let order = try RimeSourceOrder("owner/slow")
        let start = ContinuousClock.now
        let task = Task { try await batch.fetch([order]) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled batch fetch returned sources")
        } catch is CancellationError {}
        XCTAssertLessThan(Self.seconds(start.duration(to: .now)), 0.4)
    }

    func testHTTPSResourceBatchSharesTransportAcrossMixedDownloadsAndPreservesOrder() async throws {
        let firstBytes = Data("ordinary-first".utf8)
        let secondBytes = Data("ordinary-second".utf8)
        let dupEarlierBytes = Data("duplicate-earlier".utf8)
        let dupLaterBytes = Data("duplicate-later".utf8)
        let modelABytes = Data("model-alpha-payload".utf8)
        let modelBBytes = Data("model-beta-payload".utf8)

        ConcurrentFixtureProtocol.plan = [
            .init(path: "/mixed/first.yaml", body: firstBytes, delay: 0.06),
            .init(path: "/mixed/second.yaml", body: secondBytes, delay: 0.04),
            .init(path: "/mixed/dup-old.yaml", body: dupEarlierBytes, delay: 0.08),
            .init(path: "/mixed/dup-new.yaml", body: dupLaterBytes, delay: 0.01),
            .init(path: "/mixed/alpha.gram", body: modelABytes, delay: 0.05),
            .init(path: "/mixed/beta.gram", body: modelBBytes, delay: 0.03),
        ]

        let marker = "mixed-batch-\(UUID().uuidString)"
        let batch = HTTPSResourceBatch(
            configuration: ConcurrentFixtureProtocol.configuration(marker: marker),
            maxConcurrentTransfers: 3)
        defer { batch.invalidate() }

        let ordinaryResources = [
            RecipeExternalResource(path: "first.yaml", url: URL(string: "https://example.com/mixed/first.yaml")!),
            RecipeExternalResource(path: "dup.yaml", url: URL(string: "https://example.com/mixed/dup-old.yaml")!),
            RecipeExternalResource(path: "second.yaml", url: URL(string: "https://example.com/mixed/second.yaml")!),
            RecipeExternalResource(path: "dup.yaml", url: URL(string: "https://example.com/mixed/dup-new.yaml")!),
        ]
        let modelRequests = [
            HTTPSResourceBatch.FileDownloadRequest(
                path: "alpha.gram", url: URL(string: "https://example.com/mixed/alpha.gram")!),
            HTTPSResourceBatch.FileDownloadRequest(
                path: "beta.gram", url: URL(string: "https://example.com/mixed/beta.gram")!),
        ]
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batch-mixed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        async let ordinaryTask = batch.fetchOrdinaryResources(ordinaryResources)
        async let modelsTask = batch.downloadFiles(modelRequests, directory: stagingDir)
        let (ordinary, models) = try await (ordinaryTask, modelsTask)

        XCTAssertEqual(ordinary["first.yaml"]?.data, firstBytes)
        XCTAssertEqual(ordinary["first.yaml"]?.sha256, sha256Hex(firstBytes))
        XCTAssertEqual(ordinary["second.yaml"]?.data, secondBytes)
        XCTAssertEqual(
            ordinary["dup.yaml"]?.data, dupLaterBytes,
            "duplicate path must keep last-writer-wins order despite out-of-order completion")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(models["alpha.gram"]).url), modelABytes)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(models["beta.gram"]).url), modelBBytes)

        XCTAssertEqual(ConcurrentFixtureProtocol.transportMarkers.count, 6)
        XCTAssertTrue(
            ConcurrentFixtureProtocol.transportMarkers.allSatisfy { $0 == marker },
            "mixed ordinary and model downloads must share one transport marker")
        XCTAssertGreaterThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 2)
        XCTAssertLessThanOrEqual(ConcurrentFixtureProtocol.peakInFlight, 3)
    }

    func testHTTPSResourceBatchEnforcesResourceBudgets() async throws {
        let payload = Data(repeating: 0x62, count: 60)
        ConcurrentFixtureProtocol.plan = [
            .init(path: "/budget/a.yaml", body: payload, delay: 0.01),
            .init(path: "/budget/b.yaml", body: payload, delay: 0.01),
            .init(path: "/budget/m1.gram", body: payload, delay: 0.01),
            .init(path: "/budget/m2.gram", body: payload, delay: 0.01),
        ]

        let batch = HTTPSResourceBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 4)
        defer { batch.invalidate() }

        let resources = [
            RecipeExternalResource(path: "a.yaml", url: URL(string: "https://example.com/budget/a.yaml")!),
            RecipeExternalResource(path: "b.yaml", url: URL(string: "https://example.com/budget/b.yaml")!),
        ]

        // Per-file maximumBytes check.
        do {
            _ = try await batch.fetchBytes(resources, maximumBytes: 40)
            XCTFail("Per-file maximumBytes overrun was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }

        // Combined sourceBudget check.
        do {
            _ = try await batch.fetchOrdinaryResources(resources, maximumBytes: 80, sourceBudget: 100)
            XCTFail("Combined sourceBudget overrun was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }

        // Combined modelBudget check.
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batch-budget-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        let modelRequests = [
            HTTPSResourceBatch.FileDownloadRequest(
                path: "m1.gram", url: URL(string: "https://example.com/budget/m1.gram")!, maximumBytes: 80),
            HTTPSResourceBatch.FileDownloadRequest(
                path: "m2.gram", url: URL(string: "https://example.com/budget/m2.gram")!, maximumBytes: 80),
        ]
        do {
            _ = try await batch.downloadFiles(modelRequests, directory: stagingDir, modelBudget: 100)
            XCTFail("Combined modelBudget overrun was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }
    }

    func testHTTPSResourceBatchCancelsSiblingTransfersOnFirstError() async throws {
        var responses: [ConcurrentFixtureProtocol.Response] = [
            .init(path: "/fail/fast-error.yaml", status: 404, body: Data(), delay: 0.01)
        ]
        var resources: [RecipeExternalResource] = [
            RecipeExternalResource(
                path: "fast-error.yaml", url: URL(string: "https://example.com/fail/fast-error.yaml")!)
        ]
        for index in 0..<5 {
            responses.append(
                .init(
                    path: "/fail/slow-\(index).yaml",
                    body: Data("slow-\(index)".utf8),
                    delay: 0.5))
            resources.append(
                RecipeExternalResource(
                    path: "slow-\(index).yaml",
                    url: URL(string: "https://example.com/fail/slow-\(index).yaml")!))
        }
        ConcurrentFixtureProtocol.plan = responses
        let batch = HTTPSResourceBatch(
            configuration: ConcurrentFixtureProtocol.configuration(),
            maxConcurrentTransfers: 6)
        defer { batch.invalidate() }

        let start = ContinuousClock.now
        do {
            _ = try await batch.fetchBytes(resources)
            XCTFail("Batch with failing resource succeeded")
        } catch let error as RecipeInstallError {
            guard case .http(404) = error else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(
            Self.seconds(start.duration(to: .now)), 0.35,
            "first error must cancel slow sibling transfers promptly")
    }

    func testHTTPSResourceBatchBenchmark12Resources() async throws {
        var responses: [ConcurrentFixtureProtocol.Response] = []
        var externalResources: [RecipeExternalResource] = []
        var recipeResources: [RecipeExternalResource] = []
        var modelRequests: [HTTPSResourceBatch.FileDownloadRequest] = []
        var expectedExternal: [String: Data] = [:]
        var expectedRecipe: [String: Data] = [:]
        var expectedModels: [String: Data] = [:]

        for index in 0..<4 {
            let extBody = Data("external-resource-\(index)".utf8)
            let extPath = "ext_\(index).yaml"
            expectedExternal[extPath] = extBody
            responses.append(.init(path: "/bench/\(extPath)", body: extBody, delay: 0.05))
            externalResources.append(
                RecipeExternalResource(path: extPath, url: URL(string: "https://example.com/bench/\(extPath)")!))

            let recBody = Data("recipe-download-\(index)".utf8)
            let recPath = "recipe_\(index).yaml"
            expectedRecipe[recPath] = recBody
            responses.append(.init(path: "/bench/\(recPath)", body: recBody, delay: 0.05))
            recipeResources.append(
                RecipeExternalResource(path: recPath, url: URL(string: "https://example.com/bench/\(recPath)")!))

            let modBody = Data("model-payload-\(index)".utf8)
            let modPath = "model_\(index).gram"
            expectedModels[modPath] = modBody
            responses.append(.init(path: "/bench/\(modPath)", body: modBody, delay: 0.05))
            modelRequests.append(
                HTTPSResourceBatch.FileDownloadRequest(
                    path: modPath, url: URL(string: "https://example.com/bench/\(modPath)")!))
        }

        let seqDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bench-seq-\(UUID().uuidString)", isDirectory: true)
        let parDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bench-par-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: seqDir)
            try? FileManager.default.removeItem(at: parDir)
        }

        // Sequential one-shot baseline: 12 fresh sessions (12 unique markers), awaited one at a time.
        ConcurrentFixtureProtocol.plan = responses
        let seqStart = ContinuousClock.now
        var markerIndex = 0
        for resource in externalResources {
            let oneShot = HTTPSResourceBatch(
                configuration: ConcurrentFixtureProtocol.configuration(marker: "oneshot-\(markerIndex)"),
                maxConcurrentTransfers: 1)
            markerIndex += 1
            defer { oneShot.invalidate() }
            let fetched = try await oneShot.fetchOrdinaryResource(resource.url)
            XCTAssertEqual(fetched.data, expectedExternal[resource.path])
        }
        for resource in recipeResources {
            let oneShot = HTTPSResourceBatch(
                configuration: ConcurrentFixtureProtocol.configuration(marker: "oneshot-\(markerIndex)"),
                maxConcurrentTransfers: 1)
            markerIndex += 1
            defer { oneShot.invalidate() }
            let data = try await oneShot.fetchBytes(resource.url)
            XCTAssertEqual(data, expectedRecipe[resource.path])
        }
        for request in modelRequests {
            let oneShot = HTTPSResourceBatch(
                configuration: ConcurrentFixtureProtocol.configuration(marker: "oneshot-\(markerIndex)"),
                maxConcurrentTransfers: 1)
            markerIndex += 1
            defer { oneShot.invalidate() }
            let file = try await oneShot.downloadFile(from: request.url, directory: seqDir)
            XCTAssertEqual(try Data(contentsOf: file.url), expectedModels[request.path])
        }
        let seqElapsed = seqStart.duration(to: .now)
        XCTAssertEqual(ConcurrentFixtureProtocol.peakInFlight, 1)
        XCTAssertEqual(Set(ConcurrentFixtureProtocol.transportMarkers).count, 12)

        // Post-fix shared HTTPSResourceBatch at defaultMaxConcurrentTransfers (6): 1 shared marker.
        ConcurrentFixtureProtocol.reset()
        ConcurrentFixtureProtocol.plan = responses
        let sharedMarker = "restore-batch-\(UUID().uuidString)"
        let batch = HTTPSResourceBatch(
            configuration: ConcurrentFixtureProtocol.configuration(marker: sharedMarker),
            maxConcurrentTransfers: HTTPSResourceBatch.defaultMaxConcurrentTransfers)
        defer { batch.invalidate() }

        let parStart = ContinuousClock.now
        async let parExternalTask = batch.fetchOrdinaryResources(externalResources)
        async let parRecipeTask = batch.fetchBytes(recipeResources)
        async let parModelsTask = batch.downloadFiles(modelRequests, directory: parDir)
        let (parExternal, parRecipe, parModels) = try await (parExternalTask, parRecipeTask, parModelsTask)
        let parElapsed = parStart.duration(to: .now)

        XCTAssertEqual(parExternal.mapValues(\.data), expectedExternal)
        XCTAssertEqual(parRecipe, expectedRecipe)
        XCTAssertEqual(parModels.count, expectedModels.count)
        for (path, expected) in expectedModels {
            let file = try XCTUnwrap(parModels[path])
            XCTAssertEqual(try Data(contentsOf: file.url), expected)
            XCTAssertEqual(file.sha256, sha256Hex(expected))
        }

        XCTAssertEqual(ConcurrentFixtureProtocol.transportMarkers.count, 12)
        XCTAssertEqual(
            Set(ConcurrentFixtureProtocol.transportMarkers), [sharedMarker],
            "all 12 transfers must share a single transport marker")
        XCTAssertGreaterThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, 2,
            "batch transfers must execute concurrently")
        XCTAssertLessThanOrEqual(
            ConcurrentFixtureProtocol.peakInFlight, HTTPSResourceBatch.defaultMaxConcurrentTransfers,
            "peak concurrent transfers must respect defaultMaxConcurrentTransfers (6)")
        XCTAssertLessThan(
            Self.seconds(parElapsed) * 3.0, Self.seconds(seqElapsed),
            "12-resource batch (\(parElapsed)) must be at least 3x faster than sequential baseline (\(seqElapsed))")
    }

    // MARK: - Helpers

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func treeJSON(_ entries: [(String, Int)]) -> Data {
        let items = entries.map { path, size in
            "{\"path\":\"\(path)\",\"mode\":\"100644\",\"type\":\"blob\",\"size\":\(size)}"
        }.joined(separator: ",")
        return Data("{\"truncated\":false,\"tree\":[\(items)]}".utf8)
    }

    private static func repoResponses(
        repository: String, revision: String, files: [String: Data], delay: TimeInterval
    ) -> [ConcurrentFixtureProtocol.Response] {
        var result: [ConcurrentFixtureProtocol.Response] = [
            .init(
                path: "/repos/\(repository)/commits/HEAD",
                body: Data("{\"sha\":\"\(revision)\"}".utf8),
                delay: 0.005),
            .init(
                path: "/repos/\(repository)/git/trees/\(revision)",
                body: treeJSON(files.keys.sorted().map { ($0, files[$0]!.count) }),
                delay: 0.005),
        ]
        for (path, body) in files {
            result.append(
                .init(
                    path: "/\(repository)/\(revision)/\(path)",
                    body: body,
                    delay: delay))
        }
        return result
    }
}

private final class ConcurrencyTracker: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0))

    var peak: Int { state.withLock { $0.peak } }

    func enter() {
        state.withLock { state in
            state.active += 1
            if state.active > state.peak { state.peak = state.active }
        }
    }

    func leave() {
        state.withLock { state in
            state.active -= 1
        }
    }
}

// @unchecked: URLProtocol is not Sendable; all mutable state is guarded by OSAllocatedUnfairLock.
private final class ConcurrentFixtureProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var path: String
        var status: Int = 200
        var body: Data
        var delay: TimeInterval = 0
    }

    static let markerHeader = "X-Concurrent-Fixture"
    private struct Shared {
        var plan: [Response] = []
        var inFlight = 0
        var peakInFlight = 0
        var requestedPaths: [String] = []
        var markers: [String] = []
    }

    private static let shared = OSAllocatedUnfairLock(initialState: Shared())
    private let instanceState = OSAllocatedUnfairLock(initialState: (stopped: false, counted: false))

    static var plan: [Response] {
        get { shared.withLock { $0.plan } }
        set { shared.withLock { $0.plan = newValue } }
    }
    static var peakInFlight: Int { shared.withLock { $0.peakInFlight } }
    static var transportMarkers: [String] { shared.withLock { $0.markers } }

    static func reset() {
        shared.withLock { $0 = Shared() }
    }

    static func configuration(marker: String = "concurrent-fixture") -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConcurrentFixtureProtocol.self]
        configuration.httpAdditionalHeaders = [markerHeader: marker]
        configuration.httpMaximumConnectionsPerHost = 16
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let marker = request.value(forHTTPHeaderField: Self.markerHeader)
        let plan = Self.shared.withLock { state -> Response? in
            state.requestedPaths.append(path)
            if let marker { state.markers.append(marker) }
            state.inFlight += 1
            if state.inFlight > state.peakInFlight { state.peakInFlight = state.inFlight }
            return state.plan.first { $0.path == path }
        }
        instanceState.withLock { state in
            state.stopped = false
            state.counted = true
        }
        guard let plan else {
            finishCounting()
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let stopped = self.instanceState.withLock { $0.stopped }
            guard !stopped else { return }
            let response = HTTPURLResponse(
                url: self.request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(plan.body.count)])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !plan.body.isEmpty {
                self.client?.urlProtocol(self, didLoad: plan.body)
            }
            self.finishCounting()
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if plan.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + plan.delay, execute: deliver)
        } else {
            DispatchQueue.global().async(execute: deliver)
        }
    }

    override func stopLoading() {
        instanceState.withLock { $0.stopped = true }
        finishCounting()
    }

    private func finishCounting() {
        let shouldDecrement = instanceState.withLock { state -> Bool in
            guard state.counted else { return false }
            state.counted = false
            return true
        }
        if shouldDecrement {
            Self.shared.withLock { $0.inFlight -= 1 }
        }
    }
}
