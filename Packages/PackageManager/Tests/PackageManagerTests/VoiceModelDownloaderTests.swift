import CryptoKit
import Foundation
import Testing
import os

@testable import PackageManager

private final class VoiceDownloadStubProtocol: URLProtocol, @unchecked Sendable {
    enum Response: Sendable {
        case ok(Data)
        case delayed(Data, Duration)
        case hold
    }

    private struct HeldEntry: @unchecked Sendable {
        let proto: VoiceDownloadStubProtocol
        let request: URLRequest
        var responseSent = false
    }

    private struct Store: @unchecked Sendable {
        var routes: [String: [String: Response]] = [:]
        var requests: [String: [URLRequest]] = [:]
        var held: [String: [HeldEntry]] = [:]
        var cancelled: [String: Set<String>] = [:]
        var inFlight: [String: Int] = [:]
        var peakInFlight: [String: Int] = [:]
        var delayedTasks: [String: [ObjectIdentifier: Task<Void, Never>]] = [:]
        var activeDelayedIDs: Set<ObjectIdentifier> = []
    }

    private static let store = OSAllocatedUnfairLock(initialState: Store())

    static func register(host: String, routes: [String: Response]) {
        store.withLock { $0.routes[host] = routes }
    }

    static func unregister(host: String) {
        let (held, tasks) = store.withLock { state -> ([HeldEntry], [Task<Void, Never>]) in
            state.routes.removeValue(forKey: host)
            state.requests.removeValue(forKey: host)
            state.cancelled.removeValue(forKey: host)
            state.inFlight.removeValue(forKey: host)
            state.peakInFlight.removeValue(forKey: host)
            let held = state.held.removeValue(forKey: host) ?? []
            let delayed = state.delayedTasks.removeValue(forKey: host) ?? [:]
            for id in delayed.keys { state.activeDelayedIDs.remove(id) }
            return (held, Array(delayed.values))
        }
        for task in tasks { task.cancel() }
        for entry in held {
            entry.proto.client?.urlProtocol(entry.proto, didFailWithError: URLError(.cancelled))
        }
    }

    static func recordedRequests(host: String) -> [URLRequest] {
        store.withLock { $0.requests[host] ?? [] }
    }

    static func heldNames(host: String) -> Set<String> {
        store.withLock { Set(($0.held[host] ?? []).compactMap { $0.request.url?.lastPathComponent }) }
    }

    static func cancelledNames(host: String) -> Set<String> {
        store.withLock { $0.cancelled[host] ?? [] }
    }

    static func peakInFlight(host: String) -> Int {
        store.withLock { $0.peakInFlight[host] ?? 0 }
    }

    @discardableResult
    static func waitForHeld(host: String, count: Int = 1, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while store.withLock({ ($0.held[host] ?? []).count < count }) {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @discardableResult
    static func waitForNoHeld(host: String, timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while store.withLock({ !($0.held[host] ?? []).isEmpty }) {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    static func releaseHeld(host: String, with data: Data) {
        let held = store.withLock { $0.held.removeValue(forKey: host) ?? [] }
        for entry in held {
            guard let url = entry.request.url else { continue }
            if !entry.responseSent {
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(data.count)"])!
                entry.proto.client?.urlProtocol(entry.proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            entry.proto.client?.urlProtocol(entry.proto, didLoad: data)
            entry.proto.client?.urlProtocolDidFinishLoading(entry.proto)
        }
    }

    static func releaseHeld(host: String, byName payloads: [String: Data]) {
        let held = store.withLock { $0.held.removeValue(forKey: host) ?? [] }
        for entry in held {
            guard let url = entry.request.url, let data = payloads[url.lastPathComponent] else { continue }
            if !entry.responseSent {
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(data.count)"])!
                entry.proto.client?.urlProtocol(entry.proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            entry.proto.client?.urlProtocol(entry.proto, didLoad: data)
            entry.proto.client?.urlProtocolDidFinishLoading(entry.proto)
        }
    }

    @discardableResult
    static func sendChunk(host: String, name: String, data: Data, totalLength: Int, finish: Bool) -> Bool {
        let match = store.withLock { state -> (VoiceDownloadStubProtocol, URL, Bool)? in
            guard var entries = state.held[host],
                let index = entries.firstIndex(where: { $0.request.url?.lastPathComponent == name }),
                let url = entries[index].request.url
            else { return nil }
            let proto = entries[index].proto
            let needsResponse = !entries[index].responseSent
            if finish {
                entries.remove(at: index)
            } else {
                entries[index].responseSent = true
            }
            state.held[host] = entries
            return (proto, url, needsResponse)
        }
        guard let (proto, url, needsResponse) = match else { return false }
        if needsResponse {
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(totalLength)"])!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        if !data.isEmpty {
            proto.client?.urlProtocol(proto, didLoad: data)
        }
        if finish {
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
        return true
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
        case .delayed(let data, let delay):
            let id = ObjectIdentifier(self)
            Self.store.withLock { state in
                state.activeDelayedIDs.insert(id)
                let current = (state.inFlight[host] ?? 0) + 1
                state.inFlight[host] = current
                state.peakInFlight[host] = max(state.peakInFlight[host] ?? 0, current)
            }
            let task = Task {
                try? await Task.sleep(for: delay)
                let shouldDeliver = Self.store.withLock { state -> Bool in
                    state.delayedTasks[host]?.removeValue(forKey: id)
                    guard state.activeDelayedIDs.remove(id) != nil else { return false }
                    state.inFlight[host] = max(0, (state.inFlight[host] ?? 1) - 1)
                    return !Task.isCancelled
                }
                guard shouldDeliver else { return }
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(data.count)"])!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            Self.store.withLock { state in
                if state.activeDelayedIDs.contains(id) {
                    state.delayedTasks[host, default: [:]][id] = task
                } else {
                    task.cancel()
                }
            }
        case .hold:
            Self.store.withLock { $0.held[host, default: []].append(HeldEntry(proto: self, request: request)) }
        }
    }

    override func stopLoading() {
        guard let url = request.url, let host = url.host else { return }
        let id = ObjectIdentifier(self)
        let name = url.lastPathComponent
        let delayedTask = Self.store.withLock { state -> Task<Void, Never>? in
            var stoppedActive = false
            if var entries = state.held[host],
                let index = entries.firstIndex(where: { $0.proto === self })
            {
                entries.remove(at: index)
                state.held[host] = entries
                stoppedActive = true
            }
            let task = state.delayedTasks[host]?.removeValue(forKey: id)
            if state.activeDelayedIDs.remove(id) != nil {
                state.inFlight[host] = max(0, (state.inFlight[host] ?? 1) - 1)
                stoppedActive = true
            }
            if stoppedActive {
                state.cancelled[host, default: []].insert(name)
            }
            return task
        }
        delayedTask?.cancel()
    }
}

private final class EventCollector: Sendable {
    private struct State: Sendable {
        var progress: [VoiceDownloadProgress] = []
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
    var readyCount: Int { state.withLock { $0.readyCount } }
    var failures: [Error] { state.withLock { $0.failures } }

    @discardableResult
    func waitForProgress(atLeast bytes: Int64, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while (progress.last?.downloadedBytes ?? -1) < bytes {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private struct ModelFixture {
    let vocab: Data
    let editor: Data
    let acoustic: Data
    let license: Data

    init(
        vocab: Data = Data("voice-vocab-data".utf8),
        editor: Data = Data([83, 89, 80, 84, 2, 0, 0, 0]) + Data("editor-body".utf8),
        acoustic: Data = Data(repeating: 0x42, count: 4096),
        license: Data = Data("AGPL-3.0-only".utf8)
    ) {
        self.vocab = vocab
        self.editor = editor
        self.acoustic = acoustic
        self.license = license
    }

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
        licenseResponse: VoiceDownloadStubProtocol.Response? = nil,
        vocabResponse: VoiceDownloadStubProtocol.Response? = nil,
        editorResponse: VoiceDownloadStubProtocol.Response? = nil,
        acousticResponse: VoiceDownloadStubProtocol.Response? = nil
    ) -> [String: VoiceDownloadStubProtocol.Response] {
        [
            "manifest.json": .ok(manifest),
            "LICENSE": licenseResponse ?? .ok(license),
            "voice.syav": vocabResponse ?? .ok(vocab),
            "voice.sypost": editorResponse ?? .ok(editor),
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

    @Test func startDownloadsLicenseAndAuxiliaryFilesConcurrently() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                licenseResponse: .hold,
                vocabResponse: .hold,
                editorResponse: .hold,
                acousticResponse: .ok(fixture.acoustic)))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        let startTask = Task {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        // All three foreground requests must be in flight simultaneously; sequential execution would time out here.
        let allHeld = await VoiceDownloadStubProtocol.waitForHeld(host: host, count: 3, timeout: .seconds(3))
        #expect(allHeld)
        #expect(VoiceDownloadStubProtocol.heldNames(host: host) == ["LICENSE", "voice.syav", "voice.sypost"])
        let requestedBeforeRelease = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .compactMap { $0.url?.lastPathComponent }
        #expect(!requestedBeforeRelease.contains(VoicePackageFormat.acousticModel))

        VoiceDownloadStubProtocol.releaseHeld(
            host: host,
            byName: [
                "LICENSE": fixture.license,
                "voice.syav": fixture.vocab,
                "voice.sypost": fixture.editor,
            ])

        try await startTask.value
        await collector.waitForTerminal()

        #expect(collector.readyCount == 1)
        #expect(collector.failures.isEmpty)
        #expect(try Data(contentsOf: staging.appendingPathComponent("MODEL_LICENSE")) == fixture.license)
        #expect(FileManager.default.fileExists(atPath: staging.appendingPathComponent("NOTICE").path))
        #expect(try Data(contentsOf: staging.appendingPathComponent("voice.syav")) == fixture.vocab)
        #expect(try Data(contentsOf: staging.appendingPathComponent("voice.sypost")) == fixture.editor)
        #expect(try Data(contentsOf: staging.appendingPathComponent("mandarin.syad")) == fixture.acoustic)
    }

    @Test func concurrentAuxiliaryProgressAggregatesMonotonically() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let vocab = Data(repeating: 0x31, count: 2048)
        let editor = Data([83, 89, 80, 84, 2, 0, 0, 0]) + Data(repeating: 0x32, count: 2040)
        let fixture = ModelFixture(vocab: vocab, editor: editor)
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                vocabResponse: .hold,
                editorResponse: .hold,
                acousticResponse: .hold))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        let startTask = Task {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        let bothHeld = await VoiceDownloadStubProtocol.waitForHeld(host: host, count: 2, timeout: .seconds(3))
        #expect(bothHeld)

        // Interleave partial chunks across both concurrent auxiliary transfers.
        #expect(
            VoiceDownloadStubProtocol.sendChunk(
                host: host, name: "voice.syav", data: Data(vocab.prefix(1024)),
                totalLength: vocab.count, finish: false))
        #expect(await collector.waitForProgress(atLeast: 1024))

        #expect(
            VoiceDownloadStubProtocol.sendChunk(
                host: host, name: "voice.sypost", data: Data(editor.prefix(1024)),
                totalLength: editor.count, finish: false))
        #expect(await collector.waitForProgress(atLeast: 2048))

        #expect(
            VoiceDownloadStubProtocol.sendChunk(
                host: host, name: "voice.syav", data: Data(vocab.dropFirst(1024)),
                totalLength: vocab.count, finish: true))
        #expect(await collector.waitForProgress(atLeast: 3072))

        #expect(
            VoiceDownloadStubProtocol.sendChunk(
                host: host, name: "voice.sypost", data: Data(editor.dropFirst(1024)),
                totalLength: editor.count, finish: true))

        try await startTask.value

        let foregroundProgress = collector.progress
        #expect(foregroundProgress.first == VoiceDownloadProgress(downloadedBytes: 0, totalBytes: fixture.totalBytes))
        #expect(
            foregroundProgress.last
                == VoiceDownloadProgress(downloadedBytes: fixture.smallBytes, totalBytes: fixture.totalBytes))
        for (previous, current) in zip(foregroundProgress, foregroundProgress.dropFirst()) {
            #expect(current.downloadedBytes >= previous.downloadedBytes)
            #expect(current.totalBytes == fixture.totalBytes)
        }

        await VoiceDownloadStubProtocol.waitForHeld(host: host)
        VoiceDownloadStubProtocol.releaseHeld(host: host, with: fixture.acoustic)
        await collector.waitForTerminal()
        #expect(collector.readyCount == 1)
        #expect(collector.progress.last?.downloadedBytes == fixture.totalBytes)
    }

    @Test func auxiliaryChecksumMismatchCancelsSiblingsAndSkipsAcousticModel() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        let corruptVocab = Data(repeating: 0x99, count: fixture.vocab.count)
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                licenseResponse: .hold,
                vocabResponse: .ok(corruptVocab),
                editorResponse: .hold,
                acousticResponse: .ok(fixture.acoustic)))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let collector = EventCollector()
        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { collector.record($0) }

        await #expect(throws: Error.self) {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        let requested = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .compactMap { $0.url?.lastPathComponent }
        #expect(!requested.contains(VoicePackageFormat.acousticModel))
        #expect(await VoiceDownloadStubProtocol.waitForNoHeld(host: host))
        #expect(VoiceDownloadStubProtocol.heldNames(host: host).isEmpty)
        #expect(collector.readyCount == 0)
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("voice.syav").path))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("voice.sypost").path))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("mandarin.syad").path))
    }

    @Test func licenseFailureCancelsSiblingsAndSkipsAcousticModel() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                licenseResponse: .ok(Data()),
                vocabResponse: .hold,
                editorResponse: .hold,
                acousticResponse: .ok(fixture.acoustic)))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { _ in }

        await #expect(throws: VoiceModelDownloader.Failure.self) {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        let requested = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .compactMap { $0.url?.lastPathComponent }
        #expect(!requested.contains(VoicePackageFormat.acousticModel))
        #expect(await VoiceDownloadStubProtocol.waitForNoHeld(host: host))
        #expect(VoiceDownloadStubProtocol.heldNames(host: host).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("MODEL_LICENSE").path))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("NOTICE").path))
    }

    @Test func unsupportedEditorFailsBeforeMovingAndSkipsAcousticModel() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let badEditor = Data("not-a-valid-sypost-header".utf8)
        let fixture = ModelFixture(editor: badEditor)
        VoiceDownloadStubProtocol.register(host: host, routes: fixture.routes())
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { _ in }

        await #expect(throws: VoiceModelDownloader.Failure.self) {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        let requested = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .compactMap { $0.url?.lastPathComponent }
        #expect(!requested.contains(VoicePackageFormat.acousticModel))
        #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("voice.sypost").path))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        #expect(remaining.isEmpty)
    }

    @Test func taskCancellationTearsDownForegroundTransfersAndSkipsAcousticModel() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                licenseResponse: .hold,
                vocabResponse: .hold,
                editorResponse: .hold,
                acousticResponse: .ok(fixture.acoustic)))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { _ in }

        let startTask = Task {
            try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        }

        let allHeld = await VoiceDownloadStubProtocol.waitForHeld(host: host, count: 3, timeout: .seconds(3))
        #expect(allHeld)

        startTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await startTask.value
        }

        let requested = VoiceDownloadStubProtocol.recordedRequests(host: host)
            .compactMap { $0.url?.lastPathComponent }
        #expect(!requested.contains(VoicePackageFormat.acousticModel))
        #expect(await VoiceDownloadStubProtocol.waitForNoHeld(host: host))
        #expect(VoiceDownloadStubProtocol.heldNames(host: host).isEmpty)
        #expect(VoiceDownloadStubProtocol.cancelledNames(host: host) == ["LICENSE", "voice.syav", "voice.sypost"])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        #expect(remaining.isEmpty)
    }

    @Test func concurrentForegroundDownloadsOverlapUnderSimulatedLatency() async throws {
        let host = "\(UUID().uuidString.lowercased()).test"
        let baseURL = URL(string: "https://\(host)/")!
        let fixture = ModelFixture()
        let perFileDelay: Duration = .milliseconds(200)
        VoiceDownloadStubProtocol.register(
            host: host,
            routes: fixture.routes(
                licenseResponse: .delayed(fixture.license, perFileDelay),
                vocabResponse: .delayed(fixture.vocab, perFileDelay),
                editorResponse: .delayed(fixture.editor, perFileDelay),
                acousticResponse: .hold))
        defer { VoiceDownloadStubProtocol.unregister(host: host) }

        let staging = try makeTempStaging()
        defer { try? FileManager.default.removeItem(at: staging) }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        coordinator.configure(stagingDirectory: staging) { _ in }

        let startTime = ContinuousClock.now
        try await coordinator.start(in: staging, baseURL: baseURL, allowExpensiveNetwork: false)
        let elapsed = startTime.duration(to: .now)

        #expect(VoiceDownloadStubProtocol.peakInFlight(host: host) == 3)
        // Three sequential 200 ms transfers would require at least 600 ms.
        #expect(elapsed < .milliseconds(550))
    }
}
