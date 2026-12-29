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
