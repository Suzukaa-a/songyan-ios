import Foundation
import XCTest

@testable import RimeBridge

final class SongyanLMRuntimeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("songyan-lm-runtime-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func writeTemp(_ name: String, data: Data) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func putUInt32(_ data: inout Data, at offset: Int, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.replaceSubrange(offset..<(offset + 4), with: bytes)
        }
    }

    private func putBytes(_ data: inout Data, at offset: Int, _ bytes: [UInt8]) {
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    private func makeSylm(version: UInt32 = 2, flags: UInt32 = 1 << 3, totalSize: Int = 256) -> Data {
        var data = Data(count: totalSize)
        putBytes(&data, at: 0, Array("SYLM".utf8))
        putUInt32(&data, at: 4, version)
        putUInt32(&data, at: 8, 16_384)
        putUInt32(&data, at: 12, 512)
        putUInt32(&data, at: 16, 8)
        putUInt32(&data, at: 36, flags)
        return data
    }

    func testSylmV1AndV2AcceptedAndInspected() throws {
        let v1 = try writeTemp("legacy-v1.sylm", data: makeSylm(version: 1, flags: 0))
        let v2 = try writeTemp("legacy-v2.sylm", data: makeSylm(version: 2, flags: 1 << 3))

        let info1 = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: v1))
        XCTAssertEqual(info1.formatVersion, 1)
        XCTAssertEqual(info1.vocabSize, 16_384)
        XCTAssertEqual(info1.dModel, 512)
        XCTAssertEqual(info1.nLayers, 8)
        XCTAssertEqual(info1.qatBits, 8)
        XCTAssertTrue(SongyanLMRuntime.validateModelFile(at: v1))

        let info2 = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: v2))
        XCTAssertEqual(info2.formatVersion, 2)
        XCTAssertEqual(info2.qatBits, 4)
        XCTAssertTrue(SongyanLMRuntime.validateModelFile(at: v2))
    }

    func testSylmRejectsBadVersionAndShortFiles() throws {
        let badVer = try writeTemp("bad-ver.sylm", data: makeSylm(version: 3))
        let tooShort = try writeTemp("short.sylm", data: makeSylm(version: 2, totalSize: 64))
        let badMagic = try writeTemp("junk.sylm", data: Data(repeating: 0x41, count: 256))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badVer))
        XCTAssertFalse(SongyanLMRuntime.validateModelFile(at: badVer))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: tooShort))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badMagic))
    }

    func testSettingsRoundTrip() throws {
        let settings = SongyanLMRuntime.Settings(
            models: [
                SongyanLMRuntime.StoredModel(name: "songyan_lm_18m_q4.sylm", displayName: "18M", size: 37_000_000)
            ],
            activeModel: "songyan_lm_18m_q4.sylm",
            predictionEnabled: false
        )
        try SongyanLMRuntime.saveSettings(settings, in: tempDir)
        let loaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(loaded, settings)

        let legacyJSON = Data(#"{"models":[],"activeModel":"old.sylm","predictionEnabled":true}"#.utf8)
        try legacyJSON.write(to: tempDir.appendingPathComponent("settings.json"))
        let legacyLoaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(legacyLoaded.activeModel, "old.sylm")
        XCTAssertTrue(legacyLoaded.predictionEnabled)
    }

    func testUnsupportedImportIsInactiveAndPreservesOtherSettings() throws {
        let stored = SongyanLMRuntime.Settings(
            models: [
                .init(name: "one.sylm", displayName: "One", size: 256),
                .init(name: "other.bin", displayName: "Other", size: 128),
            ],
            activeModel: "other.bin", predictionEnabled: false)
        let other = try writeTemp("other.bin", data: Data(count: 128))
        try SongyanLMRuntime.saveSettings(stored, in: tempDir)
        let loaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertNil(loaded.activeModel)
        XCTAssertEqual(loaded.models, [stored.models[0]])
        XCTAssertFalse(loaded.predictionEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testSwitchTierAndClearDownloadsKeepsCustomModelAndSchemeGrammar() throws {
        let model18 = "songyan_lm_18m_q4.sylm"
        let model30 = "songyan_lm_30m_q4.sylm"
        let grammar = "songyan_gram_12m.sygr"
        let custom = "mine.sylm"
        let entries = [model18, model30, custom].map {
            SongyanLMRuntime.StoredModel(name: $0, displayName: $0, size: 256)
        }
        for entry in entries {
            _ = try writeTemp(entry.name, data: makeSylm())
        }
        _ = try writeTemp(grammar, data: Data(count: 128))
        let resources = tempDir.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let schemeGrammar = resources.appendingPathComponent(grammar)
        try Data(count: 128).write(to: schemeGrammar)
        try SongyanLMRuntime.saveSettings(.init(models: entries, activeModel: model30), in: tempDir)
        let files: Set<String> = [model18, model30, grammar]
        func storedBytes() -> Int64 {
            SongyanLMRuntime.managedStorageBytes(
                in: tempDir, additionalDirectories: [resources], managedFileNames: files)
        }
        XCTAssertEqual(storedBytes(), 768)
        let switched = try SongyanLMRuntime.pruneManagedModels(
            in: tempDir, managedModelFileNames: [model18, model30], keepingModelFileNames: [model30],
            managedGrammarFileNames: [grammar], keepingGrammarFileNames: [grammar])
        XCTAssertEqual(switched.removedModelNames, [model18])
        XCTAssertEqual(switched.freedBytes, 256)
        XCTAssertEqual(storedBytes(), 512)
        XCTAssertEqual(SongyanLMRuntime.loadSettings(in: tempDir).activeModel, model30)
        let cleared = try SongyanLMRuntime.pruneManagedModels(
            in: tempDir, managedModelFileNames: [model18, model30], keepingModelFileNames: [],
            managedGrammarFileNames: [grammar])
        XCTAssertEqual(cleared.removedModelNames, [model30])
        XCTAssertEqual(cleared.removedGrammarNames, [grammar])
        XCTAssertEqual(storedBytes(), 128)
        let settings = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(settings.models, [entries[2]])
        XCTAssertNil(settings.activeModel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(custom).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: schemeGrammar.path))
    }

    func testRuntimeLoadReceiptPersistsAtomicallyAndPrioritizesFailures() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sylm-receipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: tempDir))

        let receipt = SongyanLMRuntime.RuntimeLoadReceipt(
            schemaID: "songyan_pinyin",
            neuralModelName: "songyan_lm_30m_q4.sylm",
            neuralStatus: .invalidHeaderOrCorrupt,
            grammarModelName: "songyan_gram_12m.sygr",
            grammarStatus: .fileNotFound,
            updatedAtEpochMs: 1_700_000_000_000
        )
        try SongyanLMRuntime.saveRuntimeReceipt(receipt, in: tempDir)
        let loaded = SongyanLMRuntime.loadRuntimeReceipt(in: tempDir)
        XCTAssertEqual(loaded, receipt)
        XCTAssertEqual(loaded?.primaryFailureStatus, .invalidHeaderOrCorrupt)

        var grammarOnly = receipt
        grammarOnly.neuralStatus = .ok
        grammarOnly.grammarStatus = .unsupportedVersion
        XCTAssertEqual(grammarOnly.primaryFailureStatus, .unsupportedVersion)

        var healthy = receipt
        healthy.neuralStatus = .ok
        healthy.grammarStatus = .notConfigured
        XCTAssertNil(healthy.primaryFailureStatus)

        SongyanLMRuntime.clearRuntimeReceipt(in: tempDir)
        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: tempDir))
    }

    func testDiagnoseModelAndSygrFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sylm-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missing = tempDir.appendingPathComponent("missing.sylm")
        XCTAssertEqual(SongyanLMRuntime.diagnoseModelFile(at: missing), .fileNotFound)
        XCTAssertEqual(SongyanLMRuntime.diagnoseSygrFile(at: missing), .fileNotFound)

        let badMagic = tempDir.appendingPathComponent("bad.sylm")
        try Data(repeating: 0x00, count: 256).write(to: badMagic)
        XCTAssertEqual(SongyanLMRuntime.diagnoseModelFile(at: badMagic), .invalidHeaderOrCorrupt)

        var unsupportedSylm = Data(repeating: 0x00, count: 256)
        unsupportedSylm.replaceSubrange(0..<4, with: Data("SYLM".utf8))
        var v99: UInt32 = 99
        unsupportedSylm.replaceSubrange(4..<8, with: Data(bytes: &v99, count: 4))
        let badVersionUrl = tempDir.appendingPathComponent("v99.sylm")
        try unsupportedSylm.write(to: badVersionUrl)
        XCTAssertEqual(SongyanLMRuntime.diagnoseModelFile(at: badVersionUrl), .unsupportedVersion)

        var unsupportedSygr = Data(repeating: 0x00, count: 128)
        unsupportedSygr.replaceSubrange(0..<4, with: Data("SYGR".utf8))
        unsupportedSygr.replaceSubrange(4..<8, with: Data(bytes: &v99, count: 4))
        let badSygrUrl = tempDir.appendingPathComponent("v99.sygr")
        try unsupportedSygr.write(to: badSygrUrl)
        XCTAssertEqual(SongyanLMRuntime.diagnoseSygrFile(at: badSygrUrl), .unsupportedVersion)
    }
}
