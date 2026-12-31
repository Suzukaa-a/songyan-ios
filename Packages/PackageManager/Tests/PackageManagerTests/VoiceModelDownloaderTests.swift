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

    @Test func manifestPersistenceAndResumeSkipVerifiedFiles() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "voice-dl-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("voice-syav-payload".utf8)
        let syadData = Data(repeating: 0x42, count: 4096)
        let manifestData = makeManifest(files: [
            ("voice.syav", syavData),
            ("mandarin.syad", syadData),
        ])
        let licenseData = Data("AGPL-3.0-only".utf8)
        let fakeResumeData = Data("saved-resume-token".utf8)

        // First attempt: manifest, LICENSE, voice.syav succeed; mandarin.syad drops with resume data.
        VoiceFixtureProtocol.setHandler { request in
            let name = request.url?.lastPathComponent ?? ""
            switch name {
            case "manifest.json":
                return .data(manifestData)
            case "LICENSE":
                return .data(licenseData)
            case "voice.syav":
                return .data(syavData)
            case "mandarin.syad":
                return .error(
                    NSError(
                        domain: NSURLErrorDomain,
                        code: NSURLErrorNetworkConnectionLost,
                        userInfo: [NSURLSessionDownloadTaskResumeData: fakeResumeData]))
            default:
                return .status(404)
            }
        }

        let coordinator = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { VoiceFixtureProtocol.configuration() },
            makeMetadataConfiguration: { VoiceFixtureProtocol.configuration() })
        defer { coordinator.invalidate() }

        do {
            try await coordinator.runToCompletion(
                in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL, onProgress: { _ in })
            Issue.record("Expected network interruption on mandarin.syad")
        } catch {}

        // Manifest, verified voice.syav, and saved resume data must all remain in staging.
        let staging = VoiceDownloadStaging(directory: stagingDir)
        #expect(staging.loadManifest()?.map(\.name) == ["voice.syav", "mandarin.syad"])
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(staging.loadResumeData(for: "mandarin.syad") == fakeResumeData)

        let stagedProgress = VoiceModelDownloadCoordinator.stagedProgress(in: stagingDir)
        #expect(stagedProgress?.downloadedBytes == Int64(syavData.count))
        #expect(stagedProgress?.totalBytes == Int64(syavData.count + syadData.count))

        // Second attempt: serve mandarin.syad; manifest.json and voice.syav must NOT be re-requested.
        VoiceFixtureProtocol.clearRequestedPaths()
        VoiceFixtureProtocol.setHandler { request in
            let name = request.url?.lastPathComponent ?? ""
            switch name {
            case "mandarin.syad":
                return .data(syadData)
            default:
                return .status(500)
            }
        }

        let resumedCoordinator = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { VoiceFixtureProtocol.configuration() },
            makeMetadataConfiguration: { VoiceFixtureProtocol.configuration() })
        defer { resumedCoordinator.invalidate() }

        try await resumedCoordinator.runToCompletion(
            in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL, onProgress: { _ in })

        let requestedOnResume = VoiceFixtureProtocol.requestedPaths
        #expect(!requestedOnResume.contains("/manifest.json"))
        #expect(!requestedOnResume.contains("/voice.syav"))
        #expect(requestedOnResume.contains("/mandarin.syad"))
        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))
        #expect(!FileManager.default.fileExists(atPath: staging.metadataDirectory.path))
    }

    @Test func unsafeRedirectAndCorruptChecksumAreRejectedWithoutRemovingVerifiedFiles() async throws {
        VoiceFixtureProtocol.reset()
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "voice-dl-security-\(UUID().uuidString)", isDirectory: true)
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

        let coordinator1 = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { VoiceFixtureProtocol.configuration() },
            makeMetadataConfiguration: { VoiceFixtureProtocol.configuration() })
        defer { coordinator1.invalidate() }

        do {
            try await coordinator1.runToCompletion(
                in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL, onProgress: { _ in })
            Issue.record("Expected unsafe HTTP redirect to fail")
        } catch {}

        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(!FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))

        // Case 2: Corrupt payload with same byte length but wrong SHA-256.
        let corruptSyad = Data(repeating: 0xFF, count: syadData.count)
        VoiceFixtureProtocol.setHandler { request in
            switch request.url?.lastPathComponent ?? "" {
            case "mandarin.syad": return .data(corruptSyad)
            default: return .status(500)
            }
        }

        let coordinator2 = VoiceModelDownloadCoordinator(
            makeSessionConfiguration: { VoiceFixtureProtocol.configuration() },
            makeMetadataConfiguration: { VoiceFixtureProtocol.configuration() })
        defer { coordinator2.invalidate() }

        do {
            try await coordinator2.runToCompletion(
                in: stagingDir, baseURL: VoiceFixtureProtocol.baseURL, onProgress: { _ in })
            Issue.record("Expected SHA-256 mismatch to fail")
        } catch {}

        #expect(FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("voice.syav").path))
        #expect(!FileManager.default.fileExists(atPath: stagingDir.appendingPathComponent("mandarin.syad").path))
    }

    @Test func cancelWithDiscardStagingRemovesAllStagedFiles() throws {
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "voice-dl-discard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let syavData = Data("partial-syav".utf8)
        let syadData = Data("partial-syad".utf8)
        let manifestData = makeManifest(files: [
            ("voice.syav", syavData),
            ("mandarin.syad", syadData),
        ])
        let staging = VoiceDownloadStaging(directory: stagingDir)
        try staging.saveManifest(manifestData, baseURL: VoiceFixtureProtocol.baseURL)
        try syavData.write(to: stagingDir.appendingPathComponent("voice.syav"))
        try staging.saveResumeData(
            Data("resume-blob".utf8), for: "mandarin.syad", receivedBytes: 5,
            baseURL: VoiceFixtureProtocol.baseURL)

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
    }

    static let baseURL = URL(string: "https://voice-fixture.test/")!
    private static let shared = OSAllocatedUnfairLock(initialState: Shared())

    static var requestedPaths: [String] {
        shared.withLock { $0.requestedPaths }
    }

    static func reset() {
        shared.withLock { $0 = Shared() }
    }

    static func clearRequestedPaths() {
        shared.withLock { $0.requestedPaths.removeAll() }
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
