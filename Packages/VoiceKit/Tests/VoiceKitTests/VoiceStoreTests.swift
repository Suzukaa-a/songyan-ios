import Foundation
import XCTest

@testable import VoiceKit

final class VoiceStoreTests: XCTestCase {
    private func makeTemporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "voice-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func seedInstalledModel(
        in store: VoiceStore, marker: String, hasEditor: Bool = false
    ) throws -> VoiceModel {
        let fm = FileManager.default
        try fm.createDirectory(at: store.root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let folder = store.root.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: folder.appendingPathComponent("mandarin.syad"))
        if hasEditor {
            try Data("editor".utf8).write(to: folder.appendingPathComponent("voice.sypost"))
        }
        try Data(id.utf8).write(to: store.root.appendingPathComponent("selected"), options: .atomic)
        return VoiceModel(folder: folder, hasEditor: hasEditor)
    }

    func testPrepareStagingExcludesFromBackupAndPreservesExistingModel() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        let existing = try seedInstalledModel(in: store, marker: "existing-model")

        let staging = try store.prepareStaging()
        XCTAssertEqual(staging, store.staging)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
        let rootValues = try store.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let stagingValues = try staging.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(rootValues.isExcludedFromBackup, true)
        XCTAssertEqual(stagingValues.isExcludedFromBackup, true)
        XCTAssertEqual(store.current(), existing)
    }

    func testStagingIsPreservedAcrossLeftoverCleanupAndFailedInstall() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        let staging = try store.prepareStaging()
        let partialFile = staging.appendingPathComponent("voice.syav")
        try Data("verified-partial".utf8).write(to: partialFile)

        // An abandoned UUID directory should be removed, while staging must survive.
        let abandoned = store.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)

        do {
            _ = try await store.install { url in
                try Data("corrupt".utf8).write(to: url.appendingPathComponent("mandarin.syad"))
            }
            XCTFail("Expected invalid install to throw")
        } catch VoiceError.unavailable {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partialFile.path))
        XCTAssertEqual(try Data(contentsOf: partialFile), Data("verified-partial".utf8))
    }

    func testPromoteStagingRejectsInvalidModelWithoutReplacingExistingModel() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        let existing = try seedInstalledModel(in: store, marker: "good-model")

        let staging = try store.prepareStaging()
        try Data("not-a-valid-voice-model".utf8).write(to: staging.appendingPathComponent("mandarin.syad"))

        XCTAssertThrowsError(try store.promoteStaging()) { error in
            guard case VoiceError.unavailable = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        XCTAssertEqual(store.current(), existing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.folder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testPromoteStagingAtomicallyReplacesExistingModel() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        let oldModel = try seedInstalledModel(in: store, marker: "old-model", hasEditor: false)

        let staging = try store.prepareStaging()
        try Data("new-model".utf8).write(to: staging.appendingPathComponent("mandarin.syad"))
        try Data("new-editor".utf8).write(to: staging.appendingPathComponent("voice.sypost"))
        let stagingMeta = staging.appendingPathComponent(".voice-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingMeta, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: stagingMeta.appendingPathComponent("manifest.json"))

        let promoted = try store.promoteStaging { folder, hasEditor in
            XCTAssertEqual(folder, staging)
            XCTAssertTrue(hasEditor)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stagingMeta.path))
            return true
        }

        XCTAssertEqual(store.current(), promoted)
        XCTAssertNotEqual(promoted.folder, oldModel.folder)
        XCTAssertTrue(promoted.hasEditor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldModel.folder.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: promoted.folder.appendingPathComponent(".voice-staging", isDirectory: true).path))
        XCTAssertEqual(
            try Data(contentsOf: promoted.folder.appendingPathComponent("mandarin.syad")),
            Data("new-model".utf8))
    }

    func testDiscardStagingRemovesStagedFilesWithoutAffectingCurrentModel() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceStore(container: root)
        let existing = try seedInstalledModel(in: store, marker: "active-model")

        let staging = try store.prepareStaging()
        try Data("partial".utf8).write(to: staging.appendingPathComponent("mandarin.syad"))

        try store.discardStaging()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertEqual(store.current(), existing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.folder.path))
    }
}
