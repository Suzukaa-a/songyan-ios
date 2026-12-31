import CryptoKit
import Foundation
import Testing
import os

@testable import PackageManager

@Suite(.serialized)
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

    @Test func resumeRefetchesManifestSkipsVerifiedSmallFilesAndKeepsMetadataUntilPromotion() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = makeTempDir("voice-dl-resume")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("voice-syav-payload".utf8)
        let syadData = Data(repeating: 0x42, count: 4096)
        let manifestData = makeManifest(files: [
            ("voice.syav", syavData),
            ("mandarin.syad", syadData),
        ])
        let licenseData = Data("AGPL-3.0-only".utf8)
        let resumeData = try makeResumeData(bytesReceived: 1024)

        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "LICENSE": return .data(licenseData)
            case "voice.syav": return .data(syavData)
            case "mandarin.syad":
                return .error(
                    NSError(
                        domain: NSURLErrorDomain,
                        code: NSURLErrorNetworkConnectionLost,
                        userInfo: [NSURLSessionDownloadTaskResumeData: resumeData]))
            default: return .status(404)
            }
        }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        let firstResult = await runUntilTerminal(coordinator: coordinator, stagingDir: stagingDir)
        guard case .failed = firstResult else {
            Issue.record("Expected network interruption on mandarin.syad, got \(firstResult)")
            return
        }

        // Manifest, verified voice.syav, and saved resume data must remain in staging.
        let staging = VoiceDownloadStaging(directory: stagingDir)
        #expect(staging.loadManifest()?.map(\.name) == ["voice.syav", "mandarin.syad"])
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(staging.loadResumeData() == resumeData)

        // Progress uses NSURLSessionResumeBytesReceived even though no didWriteData ran.
        let stagedProgress = VoiceModelDownloadCoordinator.stagedProgress(in: stagingDir)
        #expect(stagedProgress?.downloadedBytes == Int64(syavData.count + 1024))
        #expect(stagedProgress?.totalBytes == Int64(syavData.count + syadData.count))

        // Second attempt: manifest is re-fetched; verified voice.syav is skipped; mandarin.syad finishes.
        VoiceFixtureProtocol.clearRequestedPaths()
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "mandarin.syad": return .data(syadData)
            default: return .status(500)
            }
        }

        let resumedCoordinator = makeCoordinator()
        defer { resumedCoordinator.invalidate() }
        let secondResult = await runUntilTerminal(coordinator: resumedCoordinator, stagingDir: stagingDir)
        guard case .readyToPromote = secondResult else {
            Issue.record("Expected readyToPromote on resume, got \(secondResult)")
            return
        }

        let requestedOnResume = VoiceFixtureProtocol.requestedPaths
        #expect(requestedOnResume.contains("/manifest.json"))
        #expect(!requestedOnResume.contains("/voice.syav"))
        #expect(requestedOnResume.contains("/mandarin.syad"))
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))
        // Metadata must remain on disk until VoiceStore.promoteStaging() succeeds.
        #expect(FileManager.default.fileExists(atPath: staging.metadataDirectory.path))
    }

    @Test func changedUpstreamManifestDiscardsStagingAndDownloadsNewModel() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = makeTempDir("voice-dl-upstream-change")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let oldSyav = Data("old-syav-v1".utf8)
        let oldSyad = Data("old-syad-v1".utf8)
        let oldManifest = makeManifest(files: [("voice.syav", oldSyav), ("mandarin.syad", oldSyad)])
        let staging = VoiceDownloadStaging(directory: stagingDir)
        try staging.saveManifest(oldManifest, allowExpensiveNetwork: false)
        try oldSyav.write(to: stagingDir.appendingPathComponent("voice.syav"))
        try staging.saveResumeData(try makeResumeData(bytesReceived: 5))

        let newSyav = Data("new-syav-v2-payload".utf8)
        let newSyad = Data("new-syad-v2-payload-bytes".utf8)
        let newManifest = makeManifest(files: [("voice.syav", newSyav), ("mandarin.syad", newSyad)])

        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(newManifest)
            case "LICENSE": return .data(Data("AGPL-3.0-only".utf8))
            case "voice.syav": return .data(newSyav)
            case "mandarin.syad": return .data(newSyad)
            default: return .status(404)
            }
        }

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        let result = await runUntilTerminal(coordinator: coordinator, stagingDir: stagingDir)
        guard case .readyToPromote = result else {
            Issue.record("Expected updated upstream model to succeed, got \(result)")
            return
        }

        #expect(try Data(contentsOf: stagingDir.appendingPathComponent("voice.syav")) == newSyav)
        #expect(try Data(contentsOf: stagingDir.appendingPathComponent("mandarin.syad")) == newSyad)
        #expect(staging.loadResumeData() == nil)
    }

    @Test func pauseDuringPreparationEmitsTerminalEventWithoutManifest() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = makeTempDir("voice-dl-pause-prep")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let manifestStarted = AsyncGate()
        let releaseManifest = AsyncGate()
        VoiceFixtureProtocol.setHandler { request in
            if request.url?.lastPathComponent == "manifest.json" {
                manifestStarted.open()
                releaseManifest.waitBlocking(timeout: 5)
            }
            return .status(503)
        }

        let coordinator = makeCoordinator()
        defer {
            releaseManifest.open()
            coordinator.invalidate()
        }

        let terminalEvent: VoiceModelDownloadCoordinator.Event = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            coordinator.configure(stagingDirectory: stagingDir, baseURL: VoiceFixtureProtocol.baseURL) { event in
                switch event {
                case .paused, .cancelled, .failed, .readyToPromote:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: event)
                    }
                case .progress:
                    break
                }
            }
            coordinator.startOrResume(in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL)
            Task {
                await manifestStarted.wait()
                coordinator.pause()
            }
        }

        guard case .cancelled(let discarded) = terminalEvent else {
            Issue.record("Expected .cancelled(discarded: false) when pausing during prep, got \(terminalEvent)")
            return
        }
        #expect(discarded == false)
    }

    @Test func relaunchReconnectsRunningBackgroundTaskAndCompletes() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = makeTempDir("voice-dl-reconnect")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("reconnect-syav".utf8)
        let syadData = Data(repeating: 0x33, count: 2048)
        let manifestData = makeManifest(files: [("voice.syav", syavData), ("mandarin.syad", syadData)])

        let syadStarted = AsyncGate()
        let releaseSyad = AsyncGate()
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "LICENSE": return .data(Data("AGPL-3.0-only".utf8))
            case "voice.syav": return .data(syavData)
            case "mandarin.syad":
                syadStarted.open()
                releaseSyad.waitBlocking(timeout: 5)
                return .data(syadData)
            default: return .status(404)
            }
        }

        let coordinator = makeCoordinator()
        defer {
            releaseSyad.open()
            coordinator.invalidate()
        }

        let events = EventCollector()
        coordinator.configure(stagingDirectory: stagingDir, baseURL: VoiceFixtureProtocol.baseURL) { event in
            events.record(event)
        }
        coordinator.startOrResume(in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL)
        await syadStarted.wait()

        // Simulate app relaunch: wipe in-memory transfer state and reconnect pending session tasks.
        coordinator.simulateRelaunchResetForTesting()
        events.clear()
        await coordinator.reconnectPendingTasks()

        let sawProgress = events.snapshot().contains { event in
            if case .progress(let value) = event {
                return value.totalBytes == Int64(syavData.count + syadData.count)
            }
            return false
        }
        #expect(sawProgress)

        releaseSyad.open()
        let terminal = await events.waitForTerminal()
        guard case .readyToPromote = terminal else {
            Issue.record("Expected reconnected task to finish with readyToPromote, got \(String(describing: terminal))")
            return
        }
        #expect(try Data(contentsOf: stagingDir.appendingPathComponent("mandarin.syad")) == syadData)
    }

    @Test func relaunchAfterKillBeforePromotionEmitsReadyToPromote() async throws {
        let stagingDir = makeTempDir("voice-dl-relaunch-promote")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("done-syav".utf8)
        let syadData = Data("done-syad".utf8)
        let manifestData = makeManifest(files: [("voice.syav", syavData), ("mandarin.syad", syadData)])
        let staging = VoiceDownloadStaging(directory: stagingDir)
        try staging.saveManifest(manifestData, allowExpensiveNetwork: false)
        try Data("AGPL-3.0-only".utf8).write(to: stagingDir.appendingPathComponent("MODEL_LICENSE"))
        try Data("NOTICE".utf8).write(to: stagingDir.appendingPathComponent("NOTICE"))
        try syavData.write(to: stagingDir.appendingPathComponent("voice.syav"))
        try syadData.write(to: stagingDir.appendingPathComponent("mandarin.syad"))

        let coordinator = makeCoordinator()
        defer { coordinator.invalidate() }
        let events = EventCollector()
        coordinator.configure(stagingDirectory: stagingDir, baseURL: VoiceFixtureProtocol.baseURL) { event in
            events.record(event)
        }
        await coordinator.reconnectPendingTasks()

        let sawReady = events.snapshot().contains { event in
            if case .readyToPromote = event { return true }
            return false
        }
        #expect(sawReady)
    }

    @Test func expensiveNetworkAccessIsDisallowedUnlessAgreed() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir1 = makeTempDir("voice-dl-wifi-only")
        let stagingDir2 = makeTempDir("voice-dl-cellular-ok")
        defer {
            try? FileManager.default.removeItem(at: stagingDir1)
            try? FileManager.default.removeItem(at: stagingDir2)
        }

        let syavData = Data("net-syav".utf8)
        let syadData = Data("net-syad".utf8)
        let manifestData = makeManifest(files: [("voice.syav", syavData), ("mandarin.syad", syadData)])
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "LICENSE": return .data(Data("AGPL-3.0-only".utf8))
            case "voice.syav": return .data(syavData)
            case "mandarin.syad": return .data(syadData)
            default: return .status(404)
            }
        }

        let wifiCoordinator = makeCoordinator()
        defer { wifiCoordinator.invalidate() }
        _ = await runUntilTerminal(
            coordinator: wifiCoordinator, stagingDir: stagingDir1, allowExpensiveNetwork: false)
        let wifiSyadRequest = VoiceFixtureProtocol.recordedRequests.last {
            $0.url?.lastPathComponent == "mandarin.syad"
        }
        #expect(wifiSyadRequest?.allowsExpensiveNetworkAccess == false)

        VoiceFixtureProtocol.clearRequestedPaths()
        let cellularCoordinator = makeCoordinator()
        defer { cellularCoordinator.invalidate() }
        _ = await runUntilTerminal(
            coordinator: cellularCoordinator, stagingDir: stagingDir2, allowExpensiveNetwork: true)
        let cellularSyadRequest = VoiceFixtureProtocol.recordedRequests.last {
            $0.url?.lastPathComponent == "mandarin.syad"
        }
        #expect(cellularSyadRequest?.allowsExpensiveNetworkAccess == true)
    }

    @Test func unsafeRedirectAndCorruptChecksumAreRejectedWithoutRemovingVerifiedFiles() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = makeTempDir("voice-dl-security")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("valid-syav".utf8)
        let syadData = Data("expected-syad-bytes".utf8)
        let manifestData = makeManifest(files: [
            ("voice.syav", syavData),
            ("mandarin.syad", syadData),
        ])

        // Case 1: Unsafe HTTP redirect for mandarin.syad.
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "LICENSE": return .data(Data("AGPL-3.0-only".utf8))
            case "voice.syav": return .data(syavData)
            case "mandarin.syad": return .redirect("http://insecure.example/mandarin.syad")
            default: return .status(404)
            }
        }

        let coordinator1 = makeCoordinator()
        defer { coordinator1.invalidate() }
        let redirectResult = await runUntilTerminal(coordinator: coordinator1, stagingDir: stagingDir)
        guard case .failed = redirectResult else {
            Issue.record("Expected unsafe HTTP redirect to fail, got \(redirectResult)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(!FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))

        // Case 2: Corrupt payload with same byte length but wrong SHA-256.
        let corruptSyad = Data(repeating: 0xFF, count: syadData.count)
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "manifest.json": return .data(manifestData)
            case "mandarin.syad": return .data(corruptSyad)
            default: return .status(500)
            }
        }

        let coordinator2 = makeCoordinator()
        defer { coordinator2.invalidate() }
        let checksumResult = await runUntilTerminal(coordinator: coordinator2, stagingDir: stagingDir)
        guard case .failed = checksumResult else {
            Issue.record("Expected SHA-256 mismatch to fail, got \(checksumResult)")
            return
        }
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(!FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))
    }

    @Test func cancelWithDiscardStagingRemovesAllStagedFiles() throws {
        let stagingDir = makeTempDir("voice-dl-discard")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("partial-syav".utf8)
        let syadData = Data("partial-syad".utf8)
        let manifestData = makeManifest(files: [
            ("voice.syav", syavData),
            ("mandarin.syad", syadData),
        ])
        let staging = VoiceDownloadStaging(directory: stagingDir)
        try staging.saveManifest(manifestData, allowExpensiveNetwork: false)
        try syavData.write(to: stagingDir.appendingPathComponent("voice.syav"))
        try staging.saveResumeData(try makeResumeData(bytesReceived: 5))

        let coordinator = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { .ephemeral },
            makeMetadataConfiguration: { .ephemeral })
        defer { coordinator.invalidate() }

        let discardedFlag = OSAllocatedUnfairLock(initialState: false)
        coordinator.configure(stagingDirectory: stagingDir) { event in
            if case .cancelled(let discarded) = event {
                discardedFlag.withLock { $0 = discarded }
            }
        }
        coordinator.cancel(discardStaging: true)

        #expect(discardedFlag.withLock { $0 } == true)
        #expect(!FileManager.default.fileExists(atPath: stagingDir.path))
    }

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeCoordinator() -> VoiceModelDownloadCoordinator {
        VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { VoiceFixtureProtocol.configuration() },
            makeMetadataConfiguration: { VoiceFixtureProtocol.configuration() })
    }

    private func makeResumeData(bytesReceived: Int64) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["NSURLSessionResumeBytesReceived": NSNumber(value: bytesReceived)],
            format: .xml,
            options: 0)
    }

    private func runUntilTerminal(
        coordinator: VoiceModelDownloadCoordinator,
        stagingDir: URL,
        allowExpensiveNetwork: Bool = false
    ) async -> VoiceModelDownloadCoordinator.Event {
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            coordinator.configure(stagingDirectory: stagingDir, baseURL: VoiceFixtureProtocol.baseURL) { event in
                switch event {
                case .readyToPromote, .paused, .cancelled, .failed:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: event)
                    }
                case .progress:
                    break
                }
            }
            coordinator.startOrResume(
                in: stagingDir,
                baseURL: VoiceFixtureProtocol.baseURL,
                allowExpensiveNetwork: allowExpensiveNetwork)
        }
    }

    private func makeManifest(files: [(String, Data)]) -> Data {
        var entries: [String] = []
        for (name, data) in files {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            entries.append("\"\(name)\": {\"bytes\": \(data.count), \"sha256\": \"\(digest)\"}")
        }
        let json = """
            {
              "format_version": 1,
              "license": "AGPL-3.0-only",
              "files": {
                \(entries.joined(separator: ",\n    "))
              }
            }
            """
        return Data(json.utf8)
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let opened = OSAllocatedUnfairLock(initialState: false)

    func open() {
        let shouldSignal = opened.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }

    func waitBlocking(timeout seconds: TimeInterval) {
        if opened.withLock({ $0 }) { return }
        _ = semaphore.wait(timeout: .now() + seconds)
    }

    func wait() async {
        if opened.withLock({ $0 }) { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.waitBlocking(timeout: 5)
                continuation.resume()
            }
        }
    }
}

private final class EventCollector: Sendable {
    private struct Storage {
        var events: [VoiceModelDownloadCoordinator.Event] = []
        var terminal: VoiceModelDownloadCoordinator.Event?
        var waiter: CheckedContinuation<VoiceModelDownloadCoordinator.Event?, Never>?
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    func record(_ event: VoiceModelDownloadCoordinator.Event) {
        let waiter = storage.withLock { state -> CheckedContinuation<VoiceModelDownloadCoordinator.Event?, Never>? in
            state.events.append(event)
            switch event {
            case .readyToPromote, .paused, .cancelled, .failed:
                state.terminal = event
                let current = state.waiter
                state.waiter = nil
                return current
            case .progress:
                return nil
            }
        }
        waiter?.resume(returning: event)
    }

    func clear() {
        storage.withLock {
            $0.events.removeAll()
            $0.terminal = nil
        }
    }

    func snapshot() -> [VoiceModelDownloadCoordinator.Event] {
        storage.withLock { $0.events }
    }

    func waitForTerminal() async -> VoiceModelDownloadCoordinator.Event? {
        await withCheckedContinuation { continuation in
            let existing = storage.withLock { state -> VoiceModelDownloadCoordinator.Event? in
                if let terminal = state.terminal {
                    return terminal
                }
                state.waiter = continuation
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
            }
        }
    }
}

private final class VoiceFixtureProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case data(Data)
        case status(Int)
        case redirect(String)
        case error(NSError)
    }

    private struct Shared {
        var handler: (@Sendable (URLRequest) -> Action)?
        var requestedPaths: [String] = []
        var recordedRequests: [URLRequest] = []
    }

    static let baseURL = URL(string: "https://voice-fixture.test/")!
    private static let shared = OSAllocatedUnfairLock(initialState: Shared())

    static var requestedPaths: [String] {
        shared.withLock { $0.requestedPaths }
    }

    static var recordedRequests: [URLRequest] {
        shared.withLock { $0.recordedRequests }
    }

    static func reset() {
        shared.withLock { $0 = Shared() }
    }

    static func clearRequestedPaths() {
        shared.withLock {
            $0.requestedPaths.removeAll()
            $0.recordedRequests.removeAll()
        }
    }

    static func setHandler(_ handler: @escaping @Sendable (URLRequest) -> Action) {
        shared.withLock { $0.handler = handler }
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VoiceFixtureProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.shared.withLock { state -> (@Sendable (URLRequest) -> Action)? in
            state.requestedPaths.append(url.path)
            state.recordedRequests.append(request)
            return state.handler
        }
        guard let action = handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        switch action {
        case .data(let data):
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(data.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .status(let code):
            let response = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let location):
            let target = URL(string: location)!
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                headerFields: ["Location": location])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case .error(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
