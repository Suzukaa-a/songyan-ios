import CryptoKit
import XCTest
import os

@testable import PackageManager

/// Deterministic offline coverage for the bounded HTTPS transport. A `URLProtocol`
/// fixture serves every response from memory, so these tests exercise redirect
/// refusal, the pre-body Content-Length rejection, incremental byte enforcement,
/// cancellation and batch transport reuse without touching the network.
final class HTTPSResourceReaderTests: XCTestCase {
    override func tearDown() {
        FixtureTransport.reset()
        super.tearDown()
    }

    // MARK: - Over budget

    /// Declared length over budget must fail before any body byte is buffered. The
    /// fixture keeps pushing (as a hostile peer would), so the invariant under test is
    /// the delegate's own buffer, observed directly.
    func testDeclaredLengthOverBudgetRejectedBeforeBody() async throws {
        let body = Data(repeating: 0x41, count: 8192)
        FixtureTransport.plan = [
            .init(path: "/declared", status: 200, declaredLength: 8192, body: body, chunkCount: 8, chunkDelay: 0.002)
        ]
        let observations = Observation()
        do {
            _ = try await read(FixtureTransport.url("/declared"), maximumBytes: 1024, observations: observations)
            XCTFail("Declared over-budget length was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(detail.contains("exceeds"), detail)
        }
        XCTAssertEqual(
            observations.values.count, 0,
            "the declared length is rejected in didReceive, before any body chunk is delivered")
    }

    /// A lying/absent Content-Length must not grow the buffer; the running count stops it.
    func testUnannouncedBodyOverBudgetStopsIncrementally() async throws {
        let body = Data(repeating: 0x42, count: 4096)
        FixtureTransport.plan = [
            .init(
                path: "/unannounced", status: 200, declaredLength: nil,
                body: body, chunkCount: 8, chunkDelay: 0.002)
        ]
        let observations = Observation()
        do {
            _ = try await read(FixtureTransport.url("/unannounced"), maximumBytes: 1024, observations: observations)
            XCTFail("Unannounced over-budget body was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(detail.contains("exceeds"), detail)
        }
        let peak = observations.values.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 1024, "the accumulated buffer must never exceed the budget")
        XCTAssertGreaterThan(peak, 0, "the first chunk under budget is legitimately buffered")
    }

    func testExactBudgetIsAccepted() async throws {
        let body = Data(repeating: 0x43, count: 1024)
        FixtureTransport.plan = [.init(path: "/exact", status: 200, declaredLength: 1024, body: body)]
        let data = try await read(FixtureTransport.url("/exact"), maximumBytes: 1024)
        XCTAssertEqual(data, body, "a body exactly at the budget is allowed")
    }

    /// An empty body is a valid, empty read (not a silent failure).
    func testEmptyBodyAccepted() async throws {
        FixtureTransport.plan = [.init(path: "/empty", status: 200, declaredLength: 0, body: Data())]
        let data = try await read(FixtureTransport.url("/empty"), maximumBytes: 16)
        XCTAssertEqual(data, Data())
    }

    // MARK: - Redirects

    /// https -> https is followed, and the final bytes are what the caller gets.
    func testHTTPSRedirectIsFollowed() async throws {
        FixtureTransport.plan = [
            .init(path: "/start", status: 302, redirectTo: "https://fixture.test/final"),
            .init(path: "/final", status: 200, declaredLength: 4, body: Data("done".utf8)),
        ]
        let data = try await read(FixtureTransport.url("/start"), maximumBytes: 64)
        XCTAssertEqual(data, Data("done".utf8))
        XCTAssertEqual(FixtureTransport.requestedPaths, ["/start", "/final"])
    }

    /// https -> http downgrade is refused; the insecure target is never fetched.
    func testHTTPDowngradeRedirectIsRefused() async throws {
        FixtureTransport.plan = [
            .init(path: "/downgrade", status: 302, redirectTo: "http://fixture.test/final"),
            .init(path: "/final", status: 200, declaredLength: 4, body: Data("leak".utf8)),
        ]
        do {
            _ = try await read(FixtureTransport.url("/downgrade"), maximumBytes: 64)
            XCTFail("Insecure redirect was followed")
        } catch let error as RecipeInstallError {
            guard case .invalidResource(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(detail.contains("不安全的地址"), detail)
        }
        XCTAssertEqual(FixtureTransport.requestedPaths, ["/downgrade"], "the downgraded target must never be requested")
    }

    /// A redirect to a URL carrying embedded credentials is refused as well.
    func testCredentialedRedirectIsRefused() async throws {
        FixtureTransport.plan = [
            .init(path: "/credentials", status: 302, redirectTo: "https://user:secret@fixture.test/final"),
            .init(path: "/final", status: 200, declaredLength: 4, body: Data("leak".utf8)),
        ]
        do {
            _ = try await read(FixtureTransport.url("/credentials"), maximumBytes: 64)
            XCTFail("Credentialed redirect was followed")
        } catch is RecipeInstallError {}
        XCTAssertEqual(FixtureTransport.requestedPaths, ["/credentials"])
    }

    // MARK: - Status and scheme

    func testNonHTTPSInputIsRejectedWithoutStartingATransfer() async throws {
        do {
            _ = try await read(URL(string: "http://fixture.test/insecure")!, maximumBytes: 64)
            XCTFail("Plain HTTP input was accepted")
        } catch let error as RecipeInstallError {
            guard case .invalidResource = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(FixtureTransport.requestedPaths, [])
    }

    func testNonSuccessStatusIsReportedAsHTTPError() async throws {
        FixtureTransport.plan = [.init(path: "/missing", status: 404, declaredLength: 3, body: Data("no!".utf8))]
        do {
            _ = try await read(FixtureTransport.url("/missing"), maximumBytes: 64)
            XCTFail("404 was accepted")
        } catch let error as RecipeInstallError {
            guard case .http(let code) = error, code == 404 else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Cancellation

    func testCancellationBeforeRunCompletesRegardlessOfCallbackOrder() async {
        for completesBeforeRun in [true, false] {
            let session = URLSession(configuration: FixtureTransport.configuration())
            defer { session.invalidateAndCancel() }
            // Leave the task's delegate unset: manually deliver completion so the
            // regression cannot pass because URLSession happens to deliver it late.
            let dataTask = session.dataTask(with: FixtureTransport.url("/cancel-before-run"))
            let delegate = HTTPSResourceDelegate(maximumBytes: 64)
            delegate.cancel(task: dataTask)
            if completesBeforeRun {
                delegate.urlSession(session, task: dataTask, didCompleteWithError: URLError(.cancelled))
            }
            let finished = expectation(description: "cancelled run finishes; early callback: \(completesBeforeRun)")
            finished.assertForOverFulfill = true
            let read = Task {
                do {
                    _ = try await delegate.run(task: dataTask)
                    XCTFail("Cancelled read returned data")
                } catch is CancellationError {
                } catch {
                    XCTFail("Expected CancellationError, got \(error)")
                }
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 1)
            // Late/duplicate completions must not resume the checked continuation
            // twice. This also releases a stuck read if the regression returns.
            delegate.urlSession(session, task: dataTask, didCompleteWithError: URLError(.cancelled))
            delegate.urlSession(session, task: dataTask, didCompleteWithError: nil)
            await read.value
        }
        XCTAssertEqual(FixtureTransport.requestedPaths, [])
    }

    func testCancellationPropagatesAndStopsTransfer() async throws {
        FixtureTransport.plan = [
            .init(
                path: "/slow", status: 200, declaredLength: nil,
                body: Data(repeating: 0x44, count: 4096), chunkCount: 64, chunkDelay: 0.02)
        ]
        let task = Task { try await read(FixtureTransport.url("/slow"), maximumBytes: 1024 * 1024) }
        try await FixtureTransport.waitForFirstChunk()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled read returned data")
        } catch is CancellationError {}
        // Let any already-queued chunk land, then prove delivery has stopped for good.
        try await Task.sleep(nanoseconds: 300_000_000)
        let deliveredAtCancel = FixtureTransport.servedBodyBytes
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(
            FixtureTransport.servedBodyBytes, deliveredAtCancel, "no chunk may be delivered after cancellation")
        XCTAssertLessThan(deliveredAtCancel, 4096, "cancellation must stop a slow transfer early")
    }

    // MARK: - Batch transport reuse

    /// One transport serves a whole batch: every request shares the same session
    /// (proved by the transport marker) and no per-file session is created.
    func testBatchReusesOneTransportAcrossFiles() async throws {
        FixtureTransport.plan = (0..<5).map { index in
            .init(path: "/batch/\(index)", status: 200, declaredLength: 3, body: Data("f\(index)".utf8))
        }
        let transport = HTTPSResourceTransport(configuration: FixtureTransport.configuration())
        defer { transport.invalidate() }
        for index in 0..<5 {
            let data = try await transport.read(FixtureTransport.url("/batch/\(index)"), maximumBytes: 64)
            XCTAssertEqual(data, Data("f\(index)".utf8))
        }
        XCTAssertTrue(
            FixtureTransport.transportMarkers.allSatisfy { $0 == FixtureTransport.marker },
            "all batch reads must flow through one transport: \(FixtureTransport.transportMarkers)")
        // One capacity prefix reserved per read would be invisible; what matters is that
        // the batch is actually serialized on the shared transport and completes.
        XCTAssertEqual(FixtureTransport.requestedPaths.count, 5)
    }

    /// The manager-batch read keeps the public per-manager transport while never
    /// creating a new session per file. Exercised through the real `prefetch` path,
    /// which is what a recipe install actually calls.
    func testRecipePackageManagerReusesItsOwnTransportForPrefetch() async throws {
        let files = [
            "a.schema.yaml": Data("schema: {schema_id: a}".utf8),
            "LICENSE": Data("license".utf8),
            "recipe.yaml": Data("recipe: {}".utf8),
        ]
        FixtureTransport.plan = files.map { path, body in
            .init(path: "/" + path, status: 200, declaredLength: body.count, body: body)
        }
        let manifest = RecipeManifest(
            id: "test", repository: "user/test", revision: String(repeating: "a", count: 40),
            recipePath: "recipe.yaml", license: "LICENSE", schemaID: "a", requiredComponents: [],
            files: files.map { path, body in
                .init(
                    path: path, sha256: sha256Hex(body),
                    size: body.count)
            }, origin: nil)
        let manager = RecipePackageManager(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("transport-" + UUID().uuidString),
            configuration: FixtureTransport.configuration())
        // `prefetch` builds raw.githubusercontent.com URLs; the fixture matches on path.
        let prepared = try await manager.prefetch(manifest)
        XCTAssertEqual(prepared.manifest.files.count, files.count)
        XCTAssertEqual(FixtureTransport.requestedPaths.count, files.count)
        XCTAssertTrue(
            files.keys.allSatisfy { path in FixtureTransport.requestedPaths.contains { $0.hasSuffix("/" + path) } },
            "every pinned file must have been requested: \(FixtureTransport.requestedPaths)")
        XCTAssertTrue(
            FixtureTransport.transportMarkers.allSatisfy { $0 == FixtureTransport.marker },
            "every prefetch read must flow through the manager's one transport")
    }

    /// `RecipeFileResource.download` uses the disk path and the same bounded transport.
    func testDiskBackedDownloadEnforcesBudgetAndCleansUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        FixtureTransport.plan = [
            .init(
                path: "/model", status: 200, declaredLength: nil,
                body: Data(repeating: 0x45, count: 4096))
        ]
        do {
            _ = try await RecipeFileResource.download(
                from: FixtureTransport.url("/model"), directory: directory, maximumBytes: 1024)
            XCTFail("Over-budget disk download was accepted")
        } catch {}
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path), [],
            "an over-budget download must not publish or leak a resource")
    }

    /// The voice model is larger than any typing model, and the budget is checked again on capture.
    func testDiskBackedDownloadAcceptsTheVoiceModelBudget() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = Data("voice".utf8)
        FixtureTransport.plan = [.init(path: "/voice", status: 200, declaredLength: body.count, body: body)]
        let transport = HTTPSResourceTransport(configuration: FixtureTransport.configuration())
        defer { transport.invalidate() }
        let asset = try await RecipeFileResource.download(
            from: FixtureTransport.url("/voice"), directory: directory, maximumBytes: 682_148_544,
            expectedSHA256: sha256Hex(body), transport: transport)
        XCTAssertEqual(try Data(contentsOf: asset.url), body)
    }

    // MARK: - BoundedHTTPSDownloader

    func testHTTPSResourceReaderValidatesSchemeHostAndCredentials() {
        XCTAssertTrue(HTTPSResourceReader.isValidURL(URL(string: "https://example.com/file.zip")!))
        XCTAssertNoThrow(try HTTPSResourceReader.validate(URL(string: "https://example.com/file.zip")!))
        XCTAssertFalse(HTTPSResourceReader.isValidURL(URL(string: "http://example.com/file.zip")!))
        XCTAssertFalse(HTTPSResourceReader.isValidURL(URL(string: "https:///file.zip")!))
        XCTAssertFalse(HTTPSResourceReader.isValidURL(URL(string: "https://user@example.com/file.zip")!))
        XCTAssertFalse(HTTPSResourceReader.isValidURL(URL(string: "https://user:secret@example.com/file.zip")!))
        XCTAssertThrowsError(try HTTPSResourceReader.validate(URL(string: "https:///file.zip")!))
        XCTAssertThrowsError(try HTTPSResourceReader.validate(URL(string: "https://user:secret@example.com/file.zip")!))
    }

    func testBoundedDownloaderRefusesEmptyHostRedirectImmediately() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-empty-host-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(path: "/empty-host", status: 302, redirectTo: "https:///final"),
            .init(path: "/final", status: 200, declaredLength: 4, body: Data("leak".utf8)),
        ]
        do {
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/empty-host"),
                to: destination,
                maximumBytes: 64,
                configuration: FixtureTransport.configuration())
            XCTFail("Empty-host redirect was followed")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .unsafeRedirect)
        }
        XCTAssertEqual(FixtureTransport.requestedPaths, ["/empty-host"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBoundedDownloaderRefusesCredentialedRedirectImmediately() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-creds-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(path: "/cred-redirect", status: 302, redirectTo: "https://user:secret@fixture.test/final"),
            .init(path: "/final", status: 200, declaredLength: 4, body: Data("leak".utf8)),
        ]
        do {
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/cred-redirect"),
                to: destination,
                maximumBytes: 64,
                configuration: FixtureTransport.configuration())
            XCTFail("Credentialed redirect was followed")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .unsafeRedirect)
        }
        XCTAssertEqual(FixtureTransport.requestedPaths, ["/cred-redirect"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBoundedDownloaderCancelsTaskImmediatelyOnRedirectRefusal() {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-redirect-cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let session = URLSession(configuration: FixtureTransport.configuration())
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: FixtureTransport.url("/start"))
        let downloader = BoundedHTTPSDownloadDelegate(destination: destination, maximumBytes: 64)
        let response = HTTPURLResponse(
            url: FixtureTransport.url("/start"), statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "http://fixture.test/insecure"])!
        let nextRequest = URLRequest(url: URL(string: "http://fixture.test/insecure")!)
        var handled = false
        var forwarded: URLRequest? = nextRequest
        downloader.urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: nextRequest
        ) { request in
            handled = true
            forwarded = request
        }
        XCTAssertTrue(handled)
        XCTAssertNil(forwarded, "unsafe redirect must invoke completionHandler(nil)")
        XCTAssertEqual(downloader.failure, .unsafeRedirect)
        XCTAssertTrue(
            task.state == .canceling || task.state == .completed,
            "unsafe redirect must cancel the task immediately instead of waiting for timeout")
    }

    func testBoundedDownloaderStopsOnTotalBytesWrittenOverflow() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-written-overflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(
                path: "/unannounced-download", status: 200, declaredLength: nil,
                body: Data(repeating: 0x45, count: 4096), chunkCount: 8, chunkDelay: 0.002)
        ]
        let progress = ProgressRecorder()
        do {
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/unannounced-download"),
                to: destination,
                maximumBytes: 1024,
                configuration: FixtureTransport.configuration()
            ) { written, expected in
                progress.record(written: written, expected: expected)
            }
            XCTFail("Overflowing download was accepted")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertTrue(
            progress.events.allSatisfy { $0.written <= 1024 },
            "overflowing writes must not report progress beyond maximumBytes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBoundedDownloaderAbortsEarlyOnTotalBytesExpectedToWriteOverflow() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-expected-overflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(
                path: "/declared-download", status: 200, declaredLength: 8192,
                body: Data(repeating: 0x46, count: 8192), chunkCount: 8, chunkDelay: 0.01)
        ]
        let progress = ProgressRecorder()
        do {
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/declared-download"),
                to: destination,
                maximumBytes: 1024,
                configuration: FixtureTransport.configuration()
            ) { written, expected in
                progress.record(written: written, expected: expected)
            }
            XCTFail("Declared over-budget download was accepted")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertEqual(
            progress.events.count, 0,
            "totalBytesExpectedToWrite over budget must abort before reporting progress")
        XCTAssertLessThan(FixtureTransport.servedBodyBytes, 8192, "expected-size abort must stop transfer early")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBoundedDownloaderPropagatesTaskCancellation() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(
                path: "/slow-download", status: 200, declaredLength: nil,
                body: Data(repeating: 0x47, count: 4096), chunkCount: 64, chunkDelay: 0.02)
        ]
        let task = Task {
            try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/slow-download"),
                to: destination,
                maximumBytes: 1024 * 1024,
                configuration: FixtureTransport.configuration())
        }
        try await FixtureTransport.waitForFirstChunk()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled download returned a response")
        } catch is CancellationError {}
        try await Task.sleep(nanoseconds: 300_000_000)
        let deliveredAtCancel = FixtureTransport.servedBodyBytes
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(FixtureTransport.servedBodyBytes, deliveredAtCancel)
        XCTAssertLessThan(deliveredAtCancel, 4096)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBoundedDownloaderReportsProgressAndSavesFile() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-ok-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let body = Data(repeating: 0x48, count: 1024)
        FixtureTransport.plan = [
            .init(path: "/ok-download", status: 200, declaredLength: body.count, body: body, chunkCount: 4)
        ]
        let progress = ProgressRecorder()
        let response = try await BoundedHTTPSDownloader.download(
            from: FixtureTransport.url("/ok-download"),
            to: destination,
            maximumBytes: 2048,
            configuration: FixtureTransport.configuration()
        ) { written, expected in
            progress.record(written: written, expected: expected)
        }
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertFalse(progress.events.isEmpty)
        XCTAssertTrue(progress.events.allSatisfy { $0.expected == Int64(body.count) })
    }

    func testBoundedDownloaderStandaloneConfigurationDoesNotWaitForConnectivity() {
        let configuration = BoundedHTTPSDownloader.standaloneConfiguration()
        XCTAssertFalse(
            configuration.waitsForConnectivity,
            "standalone ephemeral downloads must keep the system default so offline requests fail immediately")
    }

    func testBoundedDownloaderFailsImmediatelyWhenOffline() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-offline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        FixtureTransport.plan = [
            .init(path: "/offline-download", status: 0, error: .notConnectedToInternet)
        ]
        let configuration = BoundedHTTPSDownloader.standaloneConfiguration()
        configuration.protocolClasses = [FixtureTransport.self]
        XCTAssertFalse(configuration.waitsForConnectivity)
        do {
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/offline-download"),
                to: destination,
                maximumBytes: 64,
                configuration: configuration)
            XCTFail("Offline download unexpectedly succeeded")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: - BoundedHTTPSDownloader.downloadBatch

    func testBoundedDownloaderBatchReusesSharedSessionAndBoundsConcurrency() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-shared-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bodies = (0..<7).map { index in Data(repeating: UInt8(0x30 + index), count: 512) }
        FixtureTransport.plan = bodies.enumerated().map { index, body in
            .init(
                path: "/batch-shared/\(index)", status: 200, declaredLength: body.count,
                body: body, chunkCount: 2, chunkDelay: 0.04)
        }
        let requests = bodies.indices.map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-shared/\(index)"),
                destination: directory.appendingPathComponent("archive-\(index).zip"))
        }
        let progress = BatchProgressRecorder()
        let responses = try await BoundedHTTPSDownloader.downloadBatch(
            requests: requests,
            maximumTotalBytes: 8192,
            maxConcurrentTransfers: 3,
            configuration: FixtureTransport.configuration()
        ) { total in
            progress.record(total)
        }

        XCTAssertEqual(responses.count, requests.count)
        for (index, response) in responses.enumerated() {
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(try Data(contentsOf: requests[index].destination), bodies[index])
        }
        XCTAssertEqual(FixtureTransport.transportMarkers.count, requests.count)
        XCTAssertTrue(
            FixtureTransport.transportMarkers.allSatisfy { $0 == FixtureTransport.marker },
            "all batch downloads must flow through the shared session configuration")
        XCTAssertEqual(
            Set(FixtureTransport.taskIdentifiers).count, requests.count,
            "one shared URLSession assigns distinct taskIdentifier values to each transfer")
        XCTAssertLessThanOrEqual(
            FixtureTransport.peakActiveTransfers, 3,
            "peak concurrency must respect maxConcurrentTransfers")
        XCTAssertGreaterThanOrEqual(
            FixtureTransport.peakActiveTransfers, 2,
            "batch transfers should run concurrently rather than serially")
        let totals = progress.values
        XCTAssertFalse(totals.isEmpty)
        XCTAssertTrue(
            zip(totals, totals.dropFirst()).allSatisfy { $0 <= $1 },
            "aggregated batch progress must be monotonically non-decreasing: \(totals)")
        let expectedTotal = Int64(bodies.reduce(0) { $0 + $1.count })
        XCTAssertTrue(totals.allSatisfy { $0 <= expectedTotal })
    }

    func testBoundedDownloaderBatchPreservesRequestOrderOnOutOfOrderCompletion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-order-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let delays: [TimeInterval] = [0.12, 0.09, 0.06, 0.03, 0.005]
        let bodies = delays.indices.map { index in Data("archive-\(index)".utf8) }
        FixtureTransport.plan = delays.enumerated().map { index, delay in
            .init(
                path: "/batch-order/\(index)", status: 200, declaredLength: bodies[index].count,
                body: bodies[index], chunkCount: 1, chunkDelay: delay)
        }
        let requests = delays.indices.map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-order/\(index)"),
                destination: directory.appendingPathComponent("ordered-\(index).zip"))
        }

        let responses = try await BoundedHTTPSDownloader.downloadBatch(
            requests: requests,
            maximumTotalBytes: 4096,
            maxConcurrentTransfers: 5,
            configuration: FixtureTransport.configuration())

        XCTAssertEqual(responses.map { $0.url?.path }, delays.indices.map { "/batch-order/\($0)" })
        for index in delays.indices {
            XCTAssertEqual(try Data(contentsOf: requests[index].destination), bodies[index])
        }
    }

    func testBoundedDownloaderBatchEnforcesCombinedMaximumTotalBytes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-budget-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let body = Data(repeating: 0x51, count: 600)
        FixtureTransport.plan = (0..<3).map { index in
            .init(
                path: "/batch-budget/\(index)", status: 200, declaredLength: nil,
                body: body, chunkCount: 6, chunkDelay: 0.005)
        }
        let requests = (0..<3).map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-budget/\(index)"),
                destination: directory.appendingPathComponent("budget-\(index).zip"))
        }
        let progress = BatchProgressRecorder()
        do {
            _ = try await BoundedHTTPSDownloader.downloadBatch(
                requests: requests,
                maximumTotalBytes: 1000,
                maxConcurrentTransfers: 3,
                configuration: FixtureTransport.configuration()
            ) { total in
                progress.record(total)
            }
            XCTFail("Over-budget batch download was accepted")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertTrue(
            progress.values.allSatisfy { $0 <= 1000 },
            "overflowing batch writes must not report progress beyond maximumTotalBytes")
        for request in requests {
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.destination.path))
        }
    }

    func testBoundedDownloaderBatchCancelsSiblingsOnFirstError() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-error-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        FixtureTransport.plan = [
            .init(path: "/batch-err/0", status: 302, redirectTo: "http://fixture.test/insecure"),
            .init(
                path: "/batch-err/1", status: 200, declaredLength: nil,
                body: Data(repeating: 0x52, count: 4096), chunkCount: 64, chunkDelay: 0.02),
            .init(
                path: "/batch-err/2", status: 200, declaredLength: nil,
                body: Data(repeating: 0x53, count: 4096), chunkCount: 64, chunkDelay: 0.02),
            .init(
                path: "/batch-err/3", status: 200, declaredLength: nil,
                body: Data(repeating: 0x54, count: 4096), chunkCount: 64, chunkDelay: 0.02),
        ]
        let requests = (0..<4).map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-err/\(index)"),
                destination: directory.appendingPathComponent("err-\(index).zip"))
        }

        do {
            _ = try await BoundedHTTPSDownloader.downloadBatch(
                requests: requests,
                maximumTotalBytes: 1024 * 1024,
                maxConcurrentTransfers: 4,
                configuration: FixtureTransport.configuration())
            XCTFail("Batch with unsafe redirect unexpectedly succeeded")
        } catch let error as BoundedHTTPSDownloader.Failure {
            XCTAssertEqual(error, .unsafeRedirect)
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        let deliveredAfterError = FixtureTransport.servedBodyBytes
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(
            FixtureTransport.servedBodyBytes, deliveredAfterError,
            "sibling transfers must stop after the first batch error")
        XCTAssertLessThan(deliveredAfterError, 3 * 4096)
        for request in requests {
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.destination.path))
        }
    }

    func testBoundedDownloaderBatchCancelsSiblingsOnTaskCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        FixtureTransport.plan = (0..<4).map { index in
            .init(
                path: "/batch-cancel/\(index)", status: 200, declaredLength: nil,
                body: Data(repeating: UInt8(0x60 + index), count: 4096), chunkCount: 64, chunkDelay: 0.02)
        }
        let requests = (0..<4).map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-cancel/\(index)"),
                destination: directory.appendingPathComponent("cancel-\(index).zip"))
        }

        let task = Task {
            try await BoundedHTTPSDownloader.downloadBatch(
                requests: requests,
                maximumTotalBytes: 1024 * 1024,
                maxConcurrentTransfers: 4,
                configuration: FixtureTransport.configuration())
        }
        try await FixtureTransport.waitForFirstChunk()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled batch download returned responses")
        } catch is CancellationError {}
        try await Task.sleep(nanoseconds: 250_000_000)
        let deliveredAtCancel = FixtureTransport.servedBodyBytes
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(FixtureTransport.servedBodyBytes, deliveredAtCancel)
        XCTAssertLessThan(deliveredAtCancel, 4 * 4096)
        for request in requests {
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.destination.path))
        }
    }

    func testBoundedDownloaderBatchFailsImmediatelyWhenOffline() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-offline-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        FixtureTransport.plan = (0..<3).map { index in
            .init(path: "/batch-offline/\(index)", status: 0, error: .notConnectedToInternet)
        }
        let configuration = BoundedHTTPSDownloader.standaloneConfiguration()
        configuration.protocolClasses = [FixtureTransport.self]
        XCTAssertFalse(configuration.waitsForConnectivity)
        let requests = (0..<3).map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/batch-offline/\(index)"),
                destination: directory.appendingPathComponent("offline-\(index).zip"))
        }

        do {
            _ = try await BoundedHTTPSDownloader.downloadBatch(
                requests: requests,
                maximumTotalBytes: 4096,
                configuration: configuration)
            XCTFail("Offline batch download unexpectedly succeeded")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        for request in requests {
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.destination.path))
        }
    }

    /// Compares wall-clock latency on a 7-archive fixture matching `rime-cantonese`
    /// between serial per-archive `download` calls and shared-session `downloadBatch`.
    func testBoundedDownloaderBatchWallClockSpeedupOverSerialFixture() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-batch-bench-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let archiveCount = 7
        let bodies = (0..<archiveCount).map { index in Data(repeating: UInt8(0x70 + index), count: 256) }
        let plan: [FixtureTransport.Response] = bodies.enumerated().map { index, body in
            .init(
                path: "/cantonese-bench/\(index)", status: 200, declaredLength: body.count,
                body: body, chunkCount: 1, chunkDelay: 0.08)
        }
        let clock = ContinuousClock()

        FixtureTransport.plan = plan
        let serialStart = clock.now
        for index in 0..<archiveCount {
            let destination = directory.appendingPathComponent("serial-\(index).zip")
            _ = try await BoundedHTTPSDownloader.download(
                from: FixtureTransport.url("/cantonese-bench/\(index)"),
                to: destination,
                maximumBytes: 8192,
                configuration: FixtureTransport.configuration())
        }
        let serialElapsed = serialStart.duration(to: clock.now)

        FixtureTransport.reset()
        FixtureTransport.plan = plan
        let batchRequests = (0..<archiveCount).map { index in
            BoundedHTTPSDownloader.Request(
                url: FixtureTransport.url("/cantonese-bench/\(index)"),
                destination: directory.appendingPathComponent("batch-\(index).zip"))
        }
        let batchStart = clock.now
        let responses = try await BoundedHTTPSDownloader.downloadBatch(
            requests: batchRequests,
            maximumTotalBytes: 8192,
            maxConcurrentTransfers: BoundedHTTPSDownloader.defaultMaxConcurrentTransfers,
            configuration: FixtureTransport.configuration())
        let batchElapsed = batchStart.duration(to: clock.now)

        XCTAssertEqual(responses.count, archiveCount)
        for index in 0..<archiveCount {
            XCTAssertEqual(try Data(contentsOf: batchRequests[index].destination), bodies[index])
        }
        let serialSeconds =
            Double(serialElapsed.components.seconds)
            + Double(serialElapsed.components.attoseconds) / 1e18
        let batchSeconds =
            Double(batchElapsed.components.seconds)
            + Double(batchElapsed.components.attoseconds) / 1e18
        XCTAssertLessThan(
            batchSeconds, serialSeconds * 0.6,
            "shared-session batch (\(batchSeconds)s) should be significantly faster than serial (\(serialSeconds)s)")
    }

    // MARK: - Helpers

    /// Thread-safe sink for the transport's internal buffer observations.
    fileprivate final class Observation: Sendable {
        private let recorded = OSAllocatedUnfairLock(initialState: [Int]())
        var values: [Int] { recorded.withLock { $0 } }
        func record(_ value: Int) { recorded.withLock { $0.append(value) } }
    }

    fileprivate final class ProgressRecorder: Sendable {
        struct Event: Sendable, Equatable {
            let written: Int64
            let expected: Int64?
        }
        private let recorded = OSAllocatedUnfairLock(initialState: [Event]())
        var events: [Event] { recorded.withLock { $0 } }
        func record(written: Int64, expected: Int64?) {
            recorded.withLock { $0.append(Event(written: written, expected: expected)) }
        }
    }

    fileprivate final class BatchProgressRecorder: Sendable {
        private let recorded = OSAllocatedUnfairLock(initialState: [Int64]())
        var values: [Int64] { recorded.withLock { $0 } }
        func record(_ value: Int64) { recorded.withLock { $0.append(value) } }
    }
}

private func read(_ url: URL, maximumBytes: Int, observations: HTTPSResourceReaderTests.Observation? = nil) async throws
    -> Data
{
    var observer: (@Sendable (Int) -> Void)?
    if let observations { observer = { observations.record($0) } }
    let transport = HTTPSResourceTransport(
        configuration: FixtureTransport.configuration(),
        bufferedByteObserver: observer)
    defer { transport.invalidate() }
    return try await transport.read(url, maximumBytes: maximumBytes)
}

/// In-memory `URLProtocol` fixture. Responses are planned per path; body delivery is
/// chunked so incremental budget enforcement and cancellation are observable.
// @unchecked: URLProtocol is not Sendable; this subclass keeps its own state in a lock and
// URLProtocolClient callbacks may come from any thread.
private final class FixtureTransport: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var path: String
        var status: Int
        var declaredLength: Int?
        var body: Data = Data()
        var redirectTo: String?
        var error: URLError.Code?
        var chunkCount: Int = 1
        var chunkDelay: TimeInterval = 0
    }

    static let marker = "fixture-transport"
    static let markerHeader = "X-Fixture-Transport"
    private struct Shared {
        var plan: [Response] = []
        var requestedPaths: [String] = []
        var servedBodyBytes = 0
        var markers: [String] = []
        var taskIdentifiers: [Int] = []
        var activeTransfers = 0
        var peakActiveTransfers = 0
        var firstChunk: CheckedContinuation<Void, Never>?
        var sawFirstChunk = false
    }
    private static let shared = OSAllocatedUnfairLock(initialState: Shared())
    // URLProtocol object addresses can be reused between successive file requests.
    private let delivery = OSAllocatedUnfairLock(initialState: (isStopped: false, generation: 0, isActive: false))

    static var plan: [Response] {
        get { shared.withLock { $0.plan } }
        set { shared.withLock { $0.plan = newValue } }
    }
    static var requestedPaths: [String] { shared.withLock { $0.requestedPaths } }
    static var servedBodyBytes: Int { shared.withLock { $0.servedBodyBytes } }
    static var transportMarkers: [String] { shared.withLock { $0.markers } }
    static var taskIdentifiers: [Int] { shared.withLock { $0.taskIdentifiers } }
    static var peakActiveTransfers: Int { shared.withLock { $0.peakActiveTransfers } }

    static func reset() {
        shared.withLock { $0 = Shared() }
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureTransport.self]
        configuration.httpAdditionalHeaders = [markerHeader: marker]
        return configuration
    }

    static func url(_ path: String) -> URL { URL(string: "https://fixture.test\(path)")! }

    static func waitForFirstChunk() async throws {
        if shared.withLock({ $0.sawFirstChunk }) { return }
        await withCheckedContinuation { continuation in
            let seen = shared.withLock { state in
                if !state.sawFirstChunk { state.firstChunk = continuation }
                return state.sawFirstChunk
            }
            if seen { continuation.resume() }
        }
    }

    private func stopped(generation: Int) -> Bool {
        delivery.withLock { $0.isStopped || $0.generation != generation }
    }

    private func markActive() {
        let becameActive = delivery.withLock { state -> Bool in
            guard !state.isActive else { return false }
            state.isActive = true
            return true
        }
        guard becameActive else { return }
        Self.shared.withLock { state in
            state.activeTransfers += 1
            if state.activeTransfers > state.peakActiveTransfers {
                state.peakActiveTransfers = state.activeTransfers
            }
        }
    }

    private func markInactive() {
        let wasActive = delivery.withLock { state -> Bool in
            guard state.isActive else { return false }
            state.isActive = false
            return true
        }
        guard wasActive else { return }
        Self.shared.withLock { state in
            state.activeTransfers = max(0, state.activeTransfers - 1)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let generation = delivery.withLock { state -> Int in
            state.isStopped = false
            state.generation &+= 1
            return state.generation
        }
        let path = request.url?.path ?? ""
        let marker = request.value(forHTTPHeaderField: Self.markerHeader)
        let taskIdentifier = task?.taskIdentifier
        let plan = Self.shared.withLock { state in
            state.requestedPaths.append(path)
            if let marker { state.markers.append(marker) }
            if let taskIdentifier { state.taskIdentifiers.append(taskIdentifier) }
            return state.plan.first { plan in
                // `prefetch` builds raw.githubusercontent.com URLs, so match on the suffix.
                path == plan.path || path.hasSuffix(plan.path)
            }
        }
        guard let plan else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if let errorCode = plan.error {
            client?.urlProtocol(self, didFailWithError: URLError(errorCode))
            return
        }
        // Redirects are expressed as an HTTP redirect; the session then re-enters this
        // fixture for the target path (or refuses it in willPerformHTTPRedirection).
        if let target = plan.redirectTo {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1",
                headerFields: ["Location": target])!
            var next = URLRequest(url: URL(string: target)!)
            next.httpMethod = request.httpMethod
            next.httpBody = request.httpBody
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        var headers: [String: String] = [:]
        if let length = plan.declaredLength { headers["Content-Length"] = String(length) }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliver on a background queue, like a real connection, so the framework's
        // `stopLoading()` can actually preempt the remaining chunks. A synchronous loop
        // would drain the whole body before any cancel could be observed.
        let chunks = Self.split(plan.body, into: plan.chunkCount)
        markActive()
        DispatchQueue.global().async { [weak self] in
            defer { self?.markInactive() }
            for chunk in chunks {
                guard let self, !self.stopped(generation: generation) else { return }
                if plan.chunkDelay > 0 { Thread.sleep(forTimeInterval: plan.chunkDelay) }
                guard !self.stopped(generation: generation) else { return }
                let continuation = Self.shared.withLock { state in
                    state.servedBodyBytes += chunk.count
                    let first = !state.sawFirstChunk
                    state.sawFirstChunk = true
                    let continuation = first ? state.firstChunk : nil
                    if first { state.firstChunk = nil }
                    return continuation
                }
                continuation?.resume()
                self.client?.urlProtocol(self, didLoad: chunk)
            }
            guard let self, !self.stopped(generation: generation) else { return }
            self.markInactive()
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        delivery.withLock { state in
            state.isStopped = true
            state.generation &+= 1
        }
        markInactive()
    }

    private static func split(_ data: Data, into count: Int) -> [Data] {
        guard count > 1, data.count > 1 else { return data.isEmpty ? [] : [data] }
        let size = max(1, data.count / count)
        var chunks: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + size, data.count)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }
}
