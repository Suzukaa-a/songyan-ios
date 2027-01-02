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

    func testRuntimeLoadReceiptPersistsIndependentSlotsOnlyWhenChanged() throws {
        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: tempDir))
        XCTAssertEqual(SongyanLMRuntime.ModelLoadStatus.fromNativeCode(0), .ok)
        XCTAssertEqual(SongyanLMRuntime.ModelLoadStatus.fromNativeCode(1), .unreadable)
        XCTAssertEqual(SongyanLMRuntime.ModelLoadStatus.fromNativeCode(2), .damagedOrIncompatible)
        XCTAssertEqual(SongyanLMRuntime.ModelLoadStatus.fromNativeCode(3), .outOfMemory)
        XCTAssertNil(SongyanLMRuntime.ModelLoadStatus.fromNativeCode(99))
        XCTAssertTrue(SongyanLMRuntime.ModelLoadStatus.damagedOrIncompatible.requiresFreshModel)
        XCTAssertFalse(SongyanLMRuntime.ModelLoadStatus.unreadable.requiresFreshModel)
        XCTAssertFalse(SongyanLMRuntime.ModelLoadStatus.outOfMemory.requiresFreshModel)

        let neuralFailure = SongyanLMRuntime.ModelLoadFailure(
            schemaID: "songyan_pinyin",
            modelName: "songyan_lm_30m_q4.sylm",
            status: .damagedOrIncompatible
        )
        XCTAssertTrue(SongyanLMRuntime.recordNeuralFailure(neuralFailure, in: tempDir))
        XCTAssertFalse(SongyanLMRuntime.recordNeuralFailure(neuralFailure, in: tempDir))

        let grammarFailure = SongyanLMRuntime.ModelLoadFailure(
            schemaID: "songyan_pinyin",
            modelName: "songyan_gram_12m.sygr",
            status: .unreadable
        )
        XCTAssertTrue(SongyanLMRuntime.recordGrammarFailure(grammarFailure, in: tempDir))
        XCTAssertFalse(SongyanLMRuntime.recordGrammarFailure(grammarFailure, in: tempDir))

        let both = SongyanLMRuntime.loadRuntimeReceipt(in: tempDir)
        XCTAssertEqual(both?.neural, neuralFailure)
        XCTAssertEqual(both?.grammar, grammarFailure)

        XCTAssertTrue(SongyanLMRuntime.clearNeuralFailure(in: tempDir))
        XCTAssertFalse(SongyanLMRuntime.clearNeuralFailure(in: tempDir))
        let grammarOnly = SongyanLMRuntime.loadRuntimeReceipt(in: tempDir)
        XCTAssertNil(grammarOnly?.neural)
        XCTAssertEqual(grammarOnly?.grammar, grammarFailure)

        XCTAssertTrue(SongyanLMRuntime.clearGrammarFailure(in: tempDir))
        XCTAssertFalse(SongyanLMRuntime.clearGrammarFailure(in: tempDir))
        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: tempDir))
        let receiptURL = tempDir.appendingPathComponent(SongyanLMRuntime.runtimeReceiptFileName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))
    }

    func testPruneManagedModelsNeverDeletesUserImportWithManagedDisplayName() throws {
        let managedName = "songyan_lm_18m_q4.sylm"
        let importedName = "songyan-lm-12345678.sylm"
        let imported = SongyanLMRuntime.StoredModel(
            name: importedName,
            displayName: managedName,
            size: 256
        )
        let managed = SongyanLMRuntime.StoredModel(
            name: managedName,
            displayName: managedName,
            size: 256
        )
        _ = try writeTemp(importedName, data: makeSylm())
        _ = try writeTemp(managedName, data: makeSylm())
        try SongyanLMRuntime.saveSettings(
            .init(models: [managed, imported], activeModel: importedName),
            in: tempDir
        )

        let bytes = SongyanLMRuntime.managedStorageBytes(
            in: tempDir,
            managedFileNames: [managedName]
        )
        XCTAssertEqual(bytes, 256)

        let result = try SongyanLMRuntime.pruneManagedModels(
            in: tempDir,
            managedModelFileNames: [managedName],
            keepingModelFileNames: []
        )
        XCTAssertEqual(result.removedModelNames, [managedName])
        XCTAssertEqual(result.freedBytes, 256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(importedName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(managedName).path))
        let reloaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(reloaded.models, [imported])
        XCTAssertEqual(reloaded.activeModel, importedName)
    }

    func testRecoveryActionTable() {
        let cases: [(SongyanLMRuntime.ModelLoadStatus, Bool, Bool, SongyanLMRuntime.RecoveryAction?)] = [
            // status == .ok -> no warning/action regardless of ownership or file presence
            (.ok, true, true, nil),
            (.ok, true, false, nil),
            (.ok, false, true, nil),
            (.ok, false, false, nil),
            // status == .damagedOrIncompatible -> always replace via download (managed) or import (imported)
            (.damagedOrIncompatible, true, true, .downloadAgain),
            (.damagedOrIncompatible, true, false, .downloadAgain),
            (.damagedOrIncompatible, false, true, .importAgain),
            (.damagedOrIncompatible, false, false, .importAgain),
            // status == .unreadable -> retry if file still exists; download/import if file is missing
            (.unreadable, true, true, .retry),
            (.unreadable, true, false, .downloadAgain),
            (.unreadable, false, true, .retry),
            (.unreadable, false, false, .importAgain),
            // status == .outOfMemory -> retry if file still exists; download/import if file is missing
            (.outOfMemory, true, true, .retry),
            (.outOfMemory, true, false, .downloadAgain),
            (.outOfMemory, false, true, .retry),
            (.outOfMemory, false, false, .importAgain),
        ]
        for (status, isManaged, fileExists, expected) in cases {
            XCTAssertEqual(
                SongyanLMRuntime.recoveryAction(status: status, isManaged: isManaged, fileExists: fileExists),
                expected,
                "status=\(status) isManaged=\(isManaged) fileExists=\(fileExists)"
            )
        }
    }

    func testEffectiveFailureStatusTable() {
        let entry: (SongyanLMRuntime.ModelLoadStatus) -> SongyanLMRuntime.ModelLoadFailure = {
            SongyanLMRuntime.ModelLoadFailure(
                schemaID: "songyan_pinyin",
                modelName: "songyan_gram_12m.sygr",
                status: $0
            )
        }
        let cases:
            [(
                SongyanLMRuntime.ModelLoadFailure?,
                Bool,
                Bool,
                SongyanLMRuntime.ModelLoadStatus?
            )] = [
                // No receipt (e.g., Full Access off): warn as status 2 if missing or header-invalid.
                (nil, true, true, nil),
                (nil, true, false, .damagedOrIncompatible),
                (nil, false, true, .damagedOrIncompatible),
                (nil, false, false, .damagedOrIncompatible),
                // Receipt ok: warn as status 2 if file disappeared or header is now invalid.
                (entry(.ok), true, true, nil),
                (entry(.ok), true, false, .damagedOrIncompatible),
                (entry(.ok), false, true, .damagedOrIncompatible),
                (entry(.ok), false, false, .damagedOrIncompatible),
                // Receipt damaged: keep receipt even when header check passes (engine checks more).
                (entry(.damagedOrIncompatible), true, true, .damagedOrIncompatible),
                (entry(.damagedOrIncompatible), true, false, .damagedOrIncompatible),
                (entry(.damagedOrIncompatible), false, true, .damagedOrIncompatible),
                (entry(.damagedOrIncompatible), false, false, .damagedOrIncompatible),
                // Receipt unreadable: keep receipt when header passes; upgrade to damaged when missing/invalid.
                (entry(.unreadable), true, true, .unreadable),
                (entry(.unreadable), true, false, .damagedOrIncompatible),
                (entry(.unreadable), false, true, .damagedOrIncompatible),
                (entry(.unreadable), false, false, .damagedOrIncompatible),
                // Receipt outOfMemory: keep receipt when header passes; upgrade to damaged when missing/invalid.
                (entry(.outOfMemory), true, true, .outOfMemory),
                (entry(.outOfMemory), true, false, .damagedOrIncompatible),
                (entry(.outOfMemory), false, true, .damagedOrIncompatible),
                (entry(.outOfMemory), false, false, .damagedOrIncompatible),
            ]
        for (receiptEntry, fileExists, fileValid, expected) in cases {
            XCTAssertEqual(
                SongyanLMRuntime.effectiveFailureStatus(
                    receiptEntry: receiptEntry,
                    fileExists: fileExists,
                    fileValid: fileValid
                ),
                expected,
                "receipt=\(String(describing: receiptEntry?.status)) exists=\(fileExists) valid=\(fileValid)"
            )
        }
    }

    func testGrammarManagementFailureActionMapping() {
        let entry: (SongyanLMRuntime.ModelLoadStatus) -> SongyanLMRuntime.ModelLoadFailure = {
            SongyanLMRuntime.ModelLoadFailure(
                schemaID: "rime_ice",
                modelName: "songyan_gram_12m.sygr",
                status: $0
            )
        }
        let cases:
            [(
                SongyanLMRuntime.ModelLoadFailure?,
                Bool,
                Bool,
                SongyanLMRuntime.RecoveryAction?
            )] = [
                // Valid on-disk .sygr with no failure receipt -> no banner.
                (nil, true, true, nil),
                // Corrupted on-disk .sygr without receipt (e.g. Full Access off) -> re-import.
                (nil, true, false, .importAgain),
                // Recorded unreadable / OOM with valid file -> retry.
                (entry(.unreadable), true, true, .retry),
                (entry(.outOfMemory), true, true, .retry),
                // Recorded unreadable / OOM when file was deleted or corrupted -> re-import.
                (entry(.unreadable), false, false, .importAgain),
                (entry(.outOfMemory), true, false, .importAgain),
                // Recorded damaged/incompatible -> always re-import in grammar management view.
                (entry(.damagedOrIncompatible), true, true, .importAgain),
                (entry(.damagedOrIncompatible), false, false, .importAgain),
            ]
        for (receiptEntry, fileExists, fileValid, expected) in cases {
            let status = SongyanLMRuntime.effectiveFailureStatus(
                receiptEntry: receiptEntry,
                fileExists: fileExists,
                fileValid: fileValid
            )
            let action = status.flatMap {
                SongyanLMRuntime.recoveryAction(status: $0, isManaged: false, fileExists: fileExists)
            }
            XCTAssertEqual(
                action,
                expected,
                "receipt=\(String(describing: receiptEntry?.status)) exists=\(fileExists) valid=\(fileValid)"
            )
        }
    }

    func testImportModelFileAcceptsValidAndRejectsInvalidSylm() throws {
        let storeDir = tempDir.appendingPathComponent("models", isDirectory: true)
        let validSource = try writeTemp("valid-source.sylm", data: makeSylm(totalSize: 512))
        let invalidSource = try writeTemp("invalid-source.sylm", data: Data(repeating: 0x41, count: 256))

        _ = SongyanLMRuntime.recordNeuralFailure(
            SongyanLMRuntime.ModelLoadFailure(
                schemaID: "songyan_pinyin",
                modelName: "old.sylm",
                status: .damagedOrIncompatible
            ),
            in: storeDir
        )

        XCTAssertThrowsError(
            try SongyanLMRuntime.importModelFile(from: invalidSource, displayName: "bad.sylm", in: storeDir)
        ) { error in
            XCTAssertEqual(error as? SongyanLMRuntime.ModelImportError, .invalidModelFile)
        }
        XCTAssertTrue(SongyanLMRuntime.loadSettings(in: storeDir).models.isEmpty)
        XCTAssertNotNil(SongyanLMRuntime.loadRuntimeReceipt(in: storeDir)?.neural)

        let updated = try SongyanLMRuntime.importModelFile(
            from: validSource,
            displayName: "custom.sylm",
            in: storeDir
        )
        XCTAssertEqual(updated.models.count, 1)
        let imported = try XCTUnwrap(updated.models.first)
        XCTAssertEqual(imported.displayName, "custom.sylm")
        XCTAssertEqual(imported.size, 512)
        XCTAssertTrue(imported.name.hasSuffix(".sylm"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeDir.appendingPathComponent(imported.name).path))
        XCTAssertEqual(SongyanLMRuntime.loadSettings(in: storeDir), updated)
        XCTAssertNil(SongyanLMRuntime.loadRuntimeReceipt(in: storeDir)?.neural)
    }

    func testImportModelFileCleansUpCopiedFileWhenSaveFails() throws {
        let storeDir = tempDir.appendingPathComponent("models-save-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        // Placing a directory at settings.json causes atomic Data.write to fail with EISDIR.
        try FileManager.default.createDirectory(
            at: storeDir.appendingPathComponent("settings.json"),
            withIntermediateDirectories: true
        )
        let source = try writeTemp("source-save-fail.sylm", data: makeSylm())

        XCTAssertThrowsError(
            try SongyanLMRuntime.importModelFile(from: source, displayName: "custom.sylm", in: storeDir)
        ) { error in
            XCTAssertEqual(error as? SongyanLMRuntime.ModelImportError, .saveSettingsFailed)
        }

        let remaining = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)
            .filter { $0.hasSuffix(".sylm") }
        XCTAssertTrue(remaining.isEmpty, "Copied .sylm file should be removed when saveSettings fails")
    }

    func testImportModelFileRemovesInactiveDuplicatesOnlyAfterSaveSucceeds() throws {
        let storeDir = tempDir.appendingPathComponent("models-duplicates", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let inactiveName = "inactive-dup.sylm"
        let activeName = "active-dup.sylm"
        let inactiveURL = storeDir.appendingPathComponent(inactiveName)
        let activeURL = storeDir.appendingPathComponent(activeName)
        try makeSylm().write(to: inactiveURL)
        try makeSylm().write(to: activeURL)

        let initial = SongyanLMRuntime.Settings(
            models: [
                .init(name: inactiveName, displayName: "shared.sylm", size: 256),
                .init(name: activeName, displayName: "shared.sylm", size: 256),
            ],
            activeModel: activeName
        )
        try SongyanLMRuntime.saveSettings(initial, in: storeDir)
        let source = try writeTemp("replacement.sylm", data: makeSylm(totalSize: 384))

        struct SimulatedSaveError: Error {}
        var duplicateExistedDuringFailedSave = false
        XCTAssertThrowsError(
            try SongyanLMRuntime.importModelFile(
                from: source,
                displayName: "shared.sylm",
                in: storeDir,
                save: { _, _ in
                    duplicateExistedDuringFailedSave = FileManager.default.fileExists(atPath: inactiveURL.path)
                    throw SimulatedSaveError()
                }
            )
        ) { error in
            XCTAssertEqual(error as? SongyanLMRuntime.ModelImportError, .saveSettingsFailed)
        }
        XCTAssertTrue(duplicateExistedDuringFailedSave)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inactiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
        let sylmAfterFail = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)
            .filter { $0.hasSuffix(".sylm") }
            .sorted()
        XCTAssertEqual(sylmAfterFail, [activeName, inactiveName])

        var duplicateExistedDuringSuccessfulSave = false
        let updated = try SongyanLMRuntime.importModelFile(
            from: source,
            displayName: "shared.sylm",
            in: storeDir,
            save: { next, dir in
                duplicateExistedDuringSuccessfulSave = FileManager.default.fileExists(atPath: inactiveURL.path)
                try SongyanLMRuntime.saveSettings(next, in: dir)
            }
        )
        XCTAssertTrue(
            duplicateExistedDuringSuccessfulSave,
            "Superseded duplicate must remain on disk until saveSettings succeeds"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: inactiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
        XCTAssertEqual(updated.activeModel, activeName)
        XCTAssertEqual(updated.models.count, 2)
        XCTAssertTrue(updated.models.contains { $0.name == activeName })
        XCTAssertFalse(updated.models.contains { $0.name == inactiveName })
    }

    func testDeleteModelPreservesFileWhenSaveFailsAndDeletesAfterSave() throws {
        let storeDir = tempDir.appendingPathComponent("models-delete", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let modelName = "to-delete.sylm"
        let modelURL = storeDir.appendingPathComponent(modelName)
        try makeSylm().write(to: modelURL)
        let initial = SongyanLMRuntime.Settings(
            models: [.init(name: modelName, displayName: "My Model", size: 256)],
            activeModel: modelName
        )
        try SongyanLMRuntime.saveSettings(initial, in: storeDir)

        struct SimulatedSaveError: Error {}
        XCTAssertThrowsError(
            try SongyanLMRuntime.deleteModel(
                named: modelName,
                in: storeDir,
                removeFile: true,
                save: { _, _ in throw SimulatedSaveError() }
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: modelURL.path),
            "Model file must remain on disk if saving settings fails"
        )
        XCTAssertEqual(SongyanLMRuntime.loadSettings(in: storeDir), initial)

        // Deferring file removal (removeFile: false) persists settings while keeping the file for rollback.
        let deferred = try SongyanLMRuntime.deleteModel(named: modelName, in: storeDir, removeFile: false)
        XCTAssertTrue(deferred.models.isEmpty)
        XCTAssertNil(deferred.activeModel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelURL.path))

        // Restoring settings and completing deletion removes both the settings entry and the file.
        try SongyanLMRuntime.saveSettings(initial, in: storeDir)
        let committed = try SongyanLMRuntime.deleteModel(named: modelName, in: storeDir, removeFile: true)
        XCTAssertTrue(committed.models.isEmpty)
        XCTAssertNil(committed.activeModel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelURL.path))
    }
}
