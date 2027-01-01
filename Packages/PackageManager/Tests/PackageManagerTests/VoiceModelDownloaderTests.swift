import CryptoKit
import Foundation
import Testing
import os

@testable import PackageManager

private final class VoiceDownloadStubProtocol: URLProtocol, @unchecked Sendable {
    enum Response: Sendable {
        case ok(Data)
        case hold
    }

    private struct Store: @unchecked Sendable {
        var routes: [String: [String: Response]] = [:]
        var requests: [String: [URLRequest]] = [:]
        var held: [String: [(VoiceDownloadStubProtocol, URLRequest)]] = [:]
    }

    private static let store = OSAllocatedUnfairLock(initialState: Store())

    static func register(host: String, routes: [String: Response]) {
        store.withLock { $0.routes[host] = routes }
    }

    static func unregister(host: String) {
        let held = store.withLock { state -> [(VoiceDownloadStubProtocol, URLRequest)] in
            state.routes.removeValue(forKey: host)
            state.requests.removeValue(forKey: host)
            return state.held.removeValue(forKey: host) ?? []
        }
        for (proto, _) in held {
            proto.client?.urlProtocol(proto, didFailWithError: URLError(.cancelled))
        }
    }

    static func recordedRequests(host: String) -> [URLRequest] {
        store.withLock { $0.requests[host] ?? [] }
    }

    static func waitForHeld(host: String) async {
        while store.withLock({ ($0.held[host] ?? []).isEmpty }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    static func releaseHeld(host: String, with data: Data) {
        let held = store.withLock { $0.held.removeValue(forKey: host) ?? [] }
        for (proto, request) in held {
            guard let url = request.url else { continue }
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(data.count)"])!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: data)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return store.withLock { $0.routes[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let route = Self.store.withLock { state -> Response? in
            state.requests[host, default: []].append(request)
            return state.routes[host]?[url.lastPathComponent]
        }
        guard let route else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch route {
        case .ok(let data):
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(data.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .hold:
            Self.store.withLock { $0.held[host, default: []].append((self, request)) }
        }
    }

    override func stopLoading() {}
}

private final class EventCollector: Sendable {
    private struct State: Sendable {
        var progress: [VoiceDownloadProgress] = []
        var waitingForConnectivityCount = 0
        var readyCount = 0
        var failures: [Error] = []
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func record(_ event: VoiceModelDownloadCoordinator.Event) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            switch event {
            case .progress(let value):
                state.progress.append(value)
                return []
            case .waitingForConnectivity:
                state.waitingForConnectivityCount += 1
                return []
            case .readyToPromote:
                state.readyCount += 1
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            case .failed(let error):
                state.failures.append(error)
                let pending = state.waiters
                state.waiters.removeAll()
                return pending
            }
        }
        for waiter in waiters { waiter.resume() }
    }

    func waitForTerminal() async {
        await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                if state.readyCount > 0 || !state.failures.isEmpty { return true }
                state.waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    var progress: [VoiceDownloadProgress] { state.withLock { $0.progress } }
    var waitingForConnectivityCount: Int { state.withLock { $0.waitingForConnectivityCount } }
    var readyCount: Int { state.withLock { $0.readyCount } }
    var failures: [Error] { state.withLock { $0.failures } }
}

private struct ModelFixture {
    let vocab = Data("voice-vocab-data".utf8)
    let editor = Data([83, 89, 80, 84, 2, 0, 0, 0]) + Data("editor-body".utf8)
    let acoustic = Data(repeating: 0x42, count: 4096)
    let license = Data("AGPL-3.0-only".utf8)

    var smallBytes: Int64 { Int64(vocab.count + editor.count) }
    var totalBytes: Int64 { smallBytes + Int64(acoustic.count) }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    var manifest: Data {
        let json = """
            {
              "format_version": 1,
              "license": "AGPL-3.0-only",
              "files": {
                "mandarin.syad": {"bytes": \(acoustic.count), "sha256": "\(Self.sha256(acoustic))"},
                "voice.syav": {"bytes": \(vocab.count), "sha256": "\(Self.sha256(vocab))"},
                "voice.sypost": {"bytes": \(editor.count), "sha256": "\(Self.sha256(editor))"}
              }
            }
            """
        return Data(json.utf8)
    }

    func routes(
        acousticResponse: VoiceDownloadStubProtocol.Response? = nil
    ) -> [String: VoiceDownloadStubProtocol.Response] {
        [
            "manifest.json": .ok(manifest),
            "LICENSE": .ok(license),
            "voice.syav": .ok(vocab),
            "voice.sypost": .ok(editor),
            "mandarin.syad": acousticResponse ?? .ok(acoustic),
        ]
    }
}

private func makeCoordinator(
    pendingTasks: @escaping @Sendable (URLSession) async -> [URLSessionTask] = { await $0.allTasks },
    onSession: (@Sendable (URLSession) -> Void)? = nil
) -> VoiceModelDownloadCoordinator {
    VoiceModelDownloadCoordinator(
        sessionFactory: { delegate, queue in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [VoiceDownloadStubProtocol.self]
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
            onSession?(session)
            return session
        },
        metadataConfiguration: { allowExpensive in
            let config = URLSessionConfiguration.ephemeral
            config.allowsExpensiveNetworkAccess = allowExpensive
            config.protocolClasses = [VoiceDownloadStubProtocol.self]
            return config
        },
        pendingTasks: pendingTasks)
}

private func makeTempStaging() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-dl-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

struct VoiceModelDownloaderTests {
    @Test func parseManifestValidatesAndSortsFiles() throws {
        let sha = String(repeating: "a", count: 64)
        let json = """
            {
              "format_version": 1,
              "license": "AGPL-3.0-only",
              "files": {
                "mandarin.syad": {"bytes": 1024, "sha256": "\(sha)"},
                "voice.syav": {"bytes": 128, "sha256": "\(sha)"},
                "voice.sypost": {"bytes": 256, "sha256": "\(sha)"}
              }
            }
            """
        let files = try VoiceModelDownloader.parseManifest(Data(json.utf8))
        #expect(files.map(\.name) == ["voice.syav", "voice.sypost", "mandarin.syad"])
    }

    @Test func parseManifestRejectsUnexpectedOrMalformedEntries() {
        let sha = String(repeating: "b", count: 64)
        let badName = """
            {"files":{"../evil":{"bytes":10,"sha256":"\(sha)"}}}
            """
        #expect(throws: VoiceModelDownloader.Failure.self) {
            _ = try VoiceModelDownloader.parseManifest(Data(badName.utf8))
        }

        let badHash = """
            {"files":{"mandarin.syad":{"bytes":10,"sha256":"short"},"voice.syav":{"bytes":10,"sha256":"\(sha)"}}}
            """
        #expect(throws: VoiceModelDownloader.Failure.self) {
            _ = try VoiceModelDownloader.parseManifest(Data(badHash.utf8))
        }

        let missingRequired = """
            {"files":{"voice.syav":{"bytes":10,"sha256":"\(sha)"}}}
            """
        #expect(throws: VoiceModelDownloader.Failure.self) {
            _ = try VoiceModelDownloader.parseManifest(Data(missingRequired.utf8))
        }
    }

    @Test func startDownloadsSmallFilesAndBackgroundAcousticModel() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes())
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        await collector.waitForTerminal()

        #expect(collector.readyCount == 1)
        #expect(collector.failures.isEmpty)
        #expect(try Data(contentsOf: staging.appendingPathComponent("MODEL_LICENSE")) == fixture.license)
        #expect(FileManager.default.fileExists(atPath: staging.appendingPathComponent("NOTICE").path))
        #expect(try Data(contentsOf: staging.appendingPathComponent("voice.syav")) == fixture.vocab)
        #expect(try Data(contentsOf: staging.appendingPathComponent("voice.sypost")) == fixture.editor)
        #expect(try Data(contentsOf: staging.appendingPathComponent("mandarin.syad")) == fixture.acoustic)

        let syadRequest = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .first { $0.url?.lastPathComponent == "mandarin.syad" }
        #expect(syadRequest?.allowsExpensiveNetworkAccess == false)
    }

    @Test func allowsExpensiveNetworkFollowsCallerPolicy() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes())
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: true)
        await collector.waitForTerminal()

        #expect(collector.readyCount == 1)
        let syadRequest = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .first { $0.url?.lastPathComponent == "mandarin.syad" }
        #expect(syadRequest?.allowsExpensiveNetworkAccess == true)
    }

    @Test func rejectsChecksumMismatch() async throws {
        let fixture = ModelFixture()
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let badPayload = VoiceDownloadStubProtocol.Response.ok(Data(repeating: 0x99, count: fixture.acoustic.count))
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes(acousticResponse: badPayload))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        await collector.waitForTerminal()

        #expect(collector.readyCount == 0)
        #expect(collector.failures.count == 1)
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("mandarin.syad").path))
    }

    @Test func reconnectsWithNewSessionObject() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes(acousticResponse: .hold))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let sessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let firstCoordinator = makeCoordinator(onSession: { session in sessionBox.withLock { $0 = session } })
        defer { firstCoordinator.invalidate() }
        firstCoordinator.configure(stagingDirectory: staging) { _ in }

        try await firstCoordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        let firstSession = try #require(sessionBox.withLock { $0 })
        let runningTasks = await firstSession.allTasks
        #expect(runningTasks.count == 1)

        // Simulate app relaunch with a brand-new coordinator and URLSession object that inherits
        // the still-running background download task from nsurlsessiond.
        let secondSessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let secondCollector = EventCollector()
        let secondCoordinator = makeCoordinator(pendingTasks: { _ in runningTasks }) { session in
            secondSessionBox.withLock { $0 = session }
        }
        defer { secondCoordinator.invalidate() }
        secondCoordinator.configure(stagingDirectory: staging) { secondCollector.record($0) }

        await secondCoordinator.reconnect()

        let secondSession = try #require(secondSessionBox.withLock { $0 })
        #expect(firstSession !== secondSession)
        #expect(secondCollector.progress.last?.totalBytes == fixture.totalBytes)
        #expect((secondCollector.progress.last?.downloadedBytes ?? 0) >= fixture.smallBytes)
        #expect(secondCollector.readyCount == 0)
        #expect(secondCollector.failures.isEmpty)
    }

    @Test func finishReportedTwiceEmitsReadyOnlyOnce() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes())
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let sessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let collector = EventCollector()
        let coordinator = makeCoordinator(onSession: { session in sessionBox.withLock { $0 = session } })
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        await collector.waitForTerminal()
        #expect(collector.readyCount == 1)
        #expect(collector.failures.isEmpty)

        // Report a second finish via delegate callback AND via reconnect() while staging still exists.
        let session = try #require(sessionBox.withLock { $0 })
        let duplicateFile = staging.appendingPathComponent("duplicate.tmp")
        try fixture.acoustic.write(to: duplicateFile)
        let duplicateTask = session.downloadTask(with: baseURL.appendingPathComponent("mandarin.syad"))
        duplicateTask.taskDescription =
            "\(fixture.acoustic.count):\(ModelFixture.sha256(fixture.acoustic)):\(fixture.smallBytes)"
        coordinator.urlSession(session, downloadTask: duplicateTask, didFinishDownloadingTo: duplicateFile)
        await coordinator.reconnect()

        #expect(collector.readyCount == 1)
        #expect(collector.failures.isEmpty)
        #expect(try Data(contentsOf: staging.appendingPathComponent("mandarin.syad")) == fixture.acoustic)

        // Fresh coordinator after relaunch before promotion also emits .readyToPromote only once.
        let relaunchedCollector = EventCollector()
        let relaunched = makeCoordinator()
        defer { relaunched.invalidate() }
        relaunched.configure(stagingDirectory: staging) { relaunchedCollector.record($0) }
        await relaunched.reconnect()
        await relaunched.reconnect()

        #expect(relaunchedCollector.readyCount == 1)
        #expect(relaunchedCollector.failures.isEmpty)
    }

    @Test func oldTaskErrorDoesNotFailNewDownload() async throws {
        let host1 = "\(UUID().uuidString.lowercased()).test"
        let host2 = "\(UUID().uuidString.lowercased()).test"
        let baseURL1 = URL(string: "https://\(host1)/")!
        let baseURL2 = URL(string: "https://\(host2)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host1, routes: fixture.routes(acousticResponse: .hold))
        VoiceDownloadStubProtocol.register(host: host2, routes: fixture.routes(acousticResponse: .hold))
        defer {
            VoiceDownloadStubProtocol.unregister(host: host1)
            VoiceDownloadStubProtocol.unregister(host: host2)
        }

        let staging1 = try makeTempStaging()
        let staging2 = try makeTempStaging()
        defer {
            try? FileManager.default.removeItem(at: staging1)
            try? FileManager.default.removeItem(at: staging2)
        }

        let sessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let collector = EventCollector()
        let coordinator = makeCoordinator(onSession: { session in sessionBox.withLock { $0 = session } })
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging1) { collector.record($0) }

        try await coordinator.start(in: staging1, baseURL: baseURL1, allowExpensiveNetwork: false)
        let session = try #require(sessionBox.withLock { $0 })
        let oldTask = try #require(await session.allTasks.first)

        coordinator.cancel()
        try await coordinator.start(in: staging2, baseURL: baseURL2, allowExpensiveNetwork: false)

        // Deliver a late error from the cancelled old task while the new download is active.
        coordinator.urlSession(session, task: oldTask, didCompleteWithError: URLError(.networkConnectionLost))
        #expect(collector.failures.isEmpty)
        #expect(collector.readyCount == 0)

        // Completing the new download should still succeed cleanly.
        await VoiceDownloadStubProtocol.waitForHeld(host: host2)
        VoiceDownloadStubProtocol.releaseHeld(host: host2, with: fixture.acoustic)
        await collector.waitForTerminal()
        #expect(collector.readyCount == 1)
        #expect(collector.failures.isEmpty)
        #expect(try Data(contentsOf: staging2.appendingPathComponent("mandarin.syad")) == fixture.acoustic)
    }

    @Test func waitingForConnectivityEmitsEventAndResumesProgress() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes(acousticResponse: .hold))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let sessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let collector = EventCollector()
        let coordinator = makeCoordinator(onSession: { session in sessionBox.withLock { $0 = session } })
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        let session = try #require(sessionBox.withLock { $0 })
        let task = try #require(await session.allTasks.first as? URLSessionDownloadTask)

        coordinator.urlSession(session, taskIsWaitingForConnectivity: task)
        #expect(collector.waitingForConnectivityCount == 1)

        // Even a small write after waiting for connectivity should emit progress immediately.
        let countBeforeResume = collector.progress.count
        coordinator.urlSession(
            session, downloadTask: task, didWriteData: 8, totalBytesWritten: 8,
            totalBytesExpectedToWrite: Int64(fixture.acoustic.count))
        #expect(collector.progress.count == countBeforeResume + 1)
        #expect(collector.progress.last?.downloadedBytes == fixture.smallBytes + 8)
        #expect(collector.progress.last?.totalBytes == fixture.totalBytes)
    }

    @Test func cancelBeforeReconnectCancelsPendingBackgroundTasks() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes(acousticResponse: .hold))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let firstSessionBox = OSAllocatedUnfairLock<URLSession?>(initialState: nil)
        let firstCoordinator = makeCoordinator(onSession: { session in firstSessionBox.withLock { $0 = session } })
        defer { firstCoordinator.invalidate() }
        firstCoordinator.configure(stagingDirectory: staging) { _ in }

        try await firstCoordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        let firstSession = try #require(firstSessionBox.withLock { $0 })
        let runningTasks = await firstSession.allTasks
        let pendingTask = try #require(runningTasks.first as? URLSessionDownloadTask)
        #expect(pendingTask.state == .running || pendingTask.state == .suspended)

        // Hold reconnect() inside pendingTasks so cancel() arrives before reconnect finishes.
        let gate = OSAllocatedUnfairLock<(entered: Bool, continuation: CheckedContinuation<Void, Never>?)>(
            initialState: (false, nil))
        let secondCollector = EventCollector()
        let secondCoordinator = makeCoordinator(pendingTasks: { _ in
            await withCheckedContinuation { continuation in
                gate.withLock { state in
                    if state.entered {
                        continuation.resume()
                    } else {
                        state.entered = true
                        state.continuation = continuation
                    }
                }
            }
            return runningTasks
        })
        defer { secondCoordinator.invalidate() }
        secondCoordinator.configure(stagingDirectory: staging) { secondCollector.record($0) }

        let reconnectTask = Task { await secondCoordinator.reconnect() }
        while !gate.withLock({ $0.entered }) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        secondCoordinator.cancel()
        gate.withLock { state -> CheckedContinuation<Void, Never>? in
            let next = state.continuation
            state.continuation = nil
            return next
        }?.resume()
        await reconnectTask.value

        for _ in 0..<50 {
            if pendingTask.state == .canceling || pendingTask.state == .completed { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(pendingTask.state == .canceling || pendingTask.state == .completed)
        #expect(secondCollector.progress.isEmpty)
        #expect(secondCollector.readyCount == 0)
        #expect(secondCollector.failures.isEmpty)
    }
}
