import XCTest

@testable import PackageManager

/// Decisions behind keeping hotwords in Songyan Pinyin packages in step with the user's choice and
/// the synced dictionaries.
final class HotwordsSyncTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hotwords-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func dict(_ name: String, version: String, entries: [String]) -> Data {
        let body = entries.joined(separator: "\n")
        return Data(
            """
            # Rime dictionary
            ---
            name: \(name)
            version: "\(version)"
            sort: by_weight
            ...

            \(body)

            """.utf8)
    }

    private func manifest(updatedAt: String, zh: String, en: String?) throws -> HotwordsContract.Manifest {
        var object: [String: Any] = [
            "schema_version": 1, "id": "songyan_hotwords", "file": "songyan_hotwords.dict.yaml.gz",
            "updated_at": updatedAt, "entry_count": 1, "dict_sha256": zh, "gz_sha256": "00", "gz_size_bytes": 1,
        ]
        if let en {
            object["en_file"] = "songyan_en_hotwords.dict.yaml.gz"
            object["en_entry_count"] = 1
            object["en_dict_sha256"] = en
            object["en_gz_sha256"] = "00"
            object["en_gz_size_bytes"] = 1
        }
        return try JSONDecoder().decode(
            HotwordsContract.Manifest.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private let rootWithAnchor = """
        ---
        name: songyan_pinyin
        import_tables:
          - dicts/songyan_base
          - dicts/songyan_extend
        ...
        """

    // MARK: - Corrupt state fails closed

    func testMissingStateIsAFreshInstallButCorruptStateFailsClosed() throws {
        XCTAssertTrue(HotwordsSyncState.decode(nil).enabled)

        let corrupt = HotwordsSyncState.decode(Data("{\"enabled\": tru".utf8))
        XCTAssertFalse(corrupt.enabled, "an unreadable state must not turn hotwords back on")
        XCTAssertNil(corrupt.dictSha256, "nothing cached is trusted, so the next sync downloads again")
        XCTAssertNil(corrupt.updatedAt)
        XCTAssertEqual(corrupt.expectation, .disabled)

        let store = HotwordsCacheStore(directory: try workspace())
        try Data("not json".utf8).write(to: store.stateURL)
        XCTAssertFalse(store.readState().enabled)
    }

    func testStateWrittenBeforeVerifiedRecordsStillDecodes() throws {
        let legacy = #"{"enabled":false,"autoSyncEnabled":true,"entryCount":3,"dictSha256":"ab"}"#
        let state = HotwordsSyncState.decode(Data(legacy.utf8))
        XCTAssertFalse(state.enabled)
        XCTAssertTrue(state.autoSyncEnabled)
        XCTAssertEqual(state.dictSha256, "ab")
        XCTAssertEqual(state.verified, [:])
    }

    // MARK: - Write ordering and cache rejection

    func testSyncedDictionariesAreWrittenBeforeTheStateThatNamesThem() throws {
        let store = HotwordsCacheStore(directory: try workspace())
        var old = HotwordsSyncState()
        old.dictSha256 = "old"
        try store.writeState(old)

        // A directory where the Chinese dictionary goes makes that write fail.
        try FileManager.default.createDirectory(at: store.zhURL, withIntermediateDirectories: true)
        var next = HotwordsSyncState()
        next.dictSha256 = HotwordsContract.sha256Hex(Data("new".utf8))
        XCTAssertThrowsError(try store.writeSynced(zh: Data("new".utf8), en: nil, state: next))
        XCTAssertEqual(store.readState().dictSha256, "old", "state must not claim a dictionary that failed to write")
    }

    func testCachedDictionaryThatDoesNotMatchStateIsIgnored() throws {
        let store = HotwordsCacheStore(directory: try workspace())
        let zh = dict("dicts/songyan_hotwords", version: "2026-12-08", entries: ["热词\tre ci\t1"])
        let en = dict("dicts/songyan_en_hotwords", version: "2026-12-08", entries: ["Word\tword\t1"])
        var state = HotwordsSyncState()
        state.dictSha256 = HotwordsContract.sha256Hex(zh)
        state.enDictSha256 = HotwordsContract.sha256Hex(en)
        try store.writeSynced(zh: zh, en: en, state: state)
        XCTAssertEqual(store.verifiedDicts(for: state).zh, zh)
        XCTAssertEqual(store.verifiedDicts(for: state).en, en)

        try Data("truncated".utf8).write(to: store.zhURL)
        XCTAssertTrue(store.hasCache(for: state), "presence alone is cheap to check")
        XCTAssertNil(store.verifiedDicts(for: state).zh, "a cache that no longer hashes to the state is refetched")

        let shipped = dict("dicts/songyan_hotwords", version: "2026-12-01", entries: ["旧词\tjiu ci\t1"])
        try store.writeBackup(shipped, english: false)
        XCTAssertEqual(store.restorableDicts(for: state).zh, shipped)
    }

    // MARK: - Republish failure does not move the check time

    func testFailedPublishKeepsCheckTimeAndDropsEtag() throws {
        var state = HotwordsSyncState()
        let earlier = Date(timeIntervalSince1970: 1_000)
        state.lastCheckedAt = earlier
        state.etag = "\"old\""
        let incoming = try manifest(updatedAt: "2026-12-09T00:00:00Z", zh: "aa", en: "bb")
        let now = Date(timeIntervalSince1970: 2_000)

        let failed = state.recordingUpdate(incoming, enDictSha256: "bb", etag: "\"new\"", published: false, now: now)
        XCTAssertEqual(failed.dictSha256, "aa")
        XCTAssertEqual(failed.lastCheckedAt, earlier, "the next foreground or sync must retry instead of waiting a day")
        XCTAssertNil(failed.etag, "a 304 must not hide that the keyboard is behind")

        let published = state.recordingUpdate(incoming, enDictSha256: "bb", etag: "\"new\"", published: true, now: now)
        XCTAssertEqual(published.lastCheckedAt, now)
        XCTAssertEqual(published.etag, "\"new\"")
    }

    // MARK: - Root imports without an anchor

    func testRootWithoutAnchorIsNotStaleAndIsLeftAlone() {
        let bridge = HotwordsPackagePlan.rootImports[0]
        let anchorless = "---\nname: songyan_pinyin\nimport_tables:\n  - dicts/songyan_base\n...\n"
        XCTAssertFalse(HotwordsPackagePlan.needsBridge(bridge, rootText: anchorless))
        XCTAssertTrue(HotwordsPackagePlan.needsBridge(bridge, rootText: rootWithAnchor))

        let zh = Data("zh".utf8)
        let package: [String: Data] = [
            HotwordsContract.dictRelativePath: zh,
            bridge.file: Data(anchorless.utf8),
        ]
        let expectation = HotwordsPackageExpectation(zhSha256: HotwordsContract.sha256Hex(zh), enSha256: nil)
        XCTAssertTrue(
            HotwordsPackagePlan.matches(expectation) { package[$0] },
            "a root that cannot take the import must not ask for a patch on every sync")
        XCTAssertNil(HotwordsPackagePlan.files(zh: zh, en: nil) { package[$0] }[bridge.file])
    }

    func testRootWithAnchorGetsTheImportOnceAndThenMatches() throws {
        let bridge = HotwordsPackagePlan.rootImports[0]
        let zh = Data("zh".utf8)
        var package: [String: Data] = [bridge.file: Data(rootWithAnchor.utf8)]
        let expectation = HotwordsPackageExpectation(zhSha256: HotwordsContract.sha256Hex(zh), enSha256: nil)
        XCTAssertFalse(HotwordsPackagePlan.matches(expectation) { package[$0] })

        package.merge(HotwordsPackagePlan.files(zh: zh, en: nil) { package[$0] }) { _, new in new }
        let root = try XCTUnwrap(String(data: try XCTUnwrap(package[bridge.file]), encoding: .utf8))
        XCTAssertTrue(root.contains("  - dicts/songyan_extend\n  - dicts/songyan_hotwords\n"))
        XCTAssertTrue(HotwordsPackagePlan.matches(expectation) { package[$0] })
    }

    // MARK: - Rollback floor

    func testDifferentFilesMustBeStrictlyNewerThanTheFloor() throws {
        let floor = try XCTUnwrap(HotwordsContract.parseUpdatedAt("2026-12-08T00:00:00Z"))
        let same = try manifest(updatedAt: "2026-12-08T00:00:00Z", zh: "new", en: "en")
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: same, storedZhSha: "old", storedEnSha: "en", cached: true, floor: floor),
            .rollback)
        let older = try manifest(updatedAt: "2026-12-07T00:00:00Z", zh: "new", en: "en")
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: older, storedZhSha: nil, storedEnSha: nil, cached: false, floor: floor),
            .rollback)
        let newer = try manifest(updatedAt: "2026-12-08T00:00:01Z", zh: "new", en: "en")
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: newer, storedZhSha: "old", storedEnSha: "en", cached: true, floor: floor),
            .download)
    }

    func testSameFilesAreUpToDateOrRefetchedWhateverTheDate() throws {
        let floor = try XCTUnwrap(HotwordsContract.parseUpdatedAt("2026-12-08T00:00:00Z"))
        let same = try manifest(updatedAt: "2026-12-08T00:00:00Z", zh: "AA", en: "bb")
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: same, storedZhSha: "aa", storedEnSha: "bb", cached: true, floor: floor),
            .upToDate)
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: same, storedZhSha: "aa", storedEnSha: "bb", cached: false, floor: floor),
            .download, "a lost cache is downloaded again even at the stored date")
    }

    func testManifestWithoutEnglishReplacesTheOldEnglishDictionary() throws {
        let noEnglish = try manifest(updatedAt: "2026-12-09T00:00:00Z", zh: "aa", en: nil)
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: noEnglish, storedZhSha: "aa", storedEnSha: "old-english", cached: true, floor: nil),
            .download)
        let stubSha = HotwordsContract.sha256Hex(HotwordsContract.emptyEnStubDict())
        XCTAssertEqual(
            HotwordsContract.fetchDecision(
                manifest: noEnglish, storedZhSha: "aa", storedEnSha: stubSha, cached: true, floor: nil),
            .upToDate)
    }

    func testNotModifiedRaisesButNeverLowersTheStoredDate() {
        var state = HotwordsSyncState()
        state.updatedAt = "2026-12-08T00:00:00Z"
        let now = Date(timeIntervalSince1970: 5)
        XCTAssertEqual(
            state.recordingNotModified(etag: nil, serverUpdatedAt: "2026-12-09T00:00:00Z", now: now).updatedAt,
            "2026-12-09T00:00:00Z")
        XCTAssertEqual(
            state.recordingNotModified(etag: nil, serverUpdatedAt: "2026-12-01T00:00:00Z", now: now).updatedAt,
            "2026-12-08T00:00:00Z")
        XCTAssertEqual(state.recordingNotModified(etag: nil, serverUpdatedAt: nil, now: now).lastCheckedAt, now)
    }

    func testShippedDictionaryVersionIsTheFloorWhenNothingWasSynced() throws {
        let shipped = dict("dicts/songyan_hotwords", version: "2026-12-08", entries: ["热词\tre ci\t1"])
        XCTAssertEqual(
            HotwordsContract.versionDate(dictHeader: shipped),
            HotwordsContract.parseUpdatedAt("2026-12-08T00:00:00Z"))
        XCTAssertNil(HotwordsContract.versionDate(dictHeader: HotwordsContract.emptyStubDict()))
    }

    func testForgettingAnOlderSyncLeavesTheShippedDictionaryInCharge() {
        var state = HotwordsSyncState()
        state.autoSyncEnabled = true
        state.updatedAt = "2026-11-01T00:00:00Z"
        state.dictSha256 = "aa"
        state.enDictSha256 = "bb"
        state.etag = "\"e\""
        let forgotten = state.forgettingSync()
        XCTAssertTrue(forgotten.enabled)
        XCTAssertTrue(forgotten.autoSyncEnabled)
        XCTAssertNil(forgotten.expectation, "nothing synced to enforce, so the package keeps its own")
        XCTAssertNil(forgotten.etag)
        XCTAssertNil(forgotten.updatedAt)
    }

    // MARK: - Bundled install markers

    func testBundledInstallRetriesActivationWithoutReinstalling() {
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d2", installedDigest: nil, handledDigest: nil, packageOnDisk: false), .install)
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d2", installedDigest: "d2", handledDigest: nil, packageOnDisk: true), .activate,
            "an install whose activation failed must not unpack and deploy again")
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d2", installedDigest: "d1", handledDigest: "d1", packageOnDisk: true), .install)
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d2", installedDigest: "d2", handledDigest: "d2", packageOnDisk: true), .upToDate)
    }

    func testPackageDeletedAfterAFailedActivationStaysDeleted() {
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d1", installedDigest: "d1", handledDigest: nil, packageOnDisk: false), .respectDeletion)
        XCTAssertEqual(
            BundledSchemeInstallAction.decide(
                digest: "d2", installedDigest: nil, handledDigest: "d1", packageOnDisk: false), .respectDeletion)
    }

    // MARK: - Install carries the hotwords state

    func testPreparedSongyanPinyinCarriesTheDisabledStubsAndBridge() throws {
        let root = try workspace()
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("dicts"), withIntermediateDirectories: true)
        try Data("schema: {schema_id: songyan_pinyin, name: 松烟拼音}\n".utf8)
            .write(to: source.appendingPathComponent("songyan_pinyin.schema.yaml"))
        try Data("schema_list:\n  - schema: songyan_pinyin\n".utf8)
            .write(to: source.appendingPathComponent("default.yaml"))
        try Data(rootWithAnchor.utf8).write(to: source.appendingPathComponent("songyan_pinyin.dict.yaml"))
        try dict("dicts/songyan_hotwords", version: "2026-12-08", entries: ["热词\tre ci\t1"])
            .write(to: source.appendingPathComponent(HotwordsContract.dictRelativePath))
        let manager = RecipePackageManager(rootURL: root.appendingPathComponent("store"))
        let prepared = try manager.prepareSchemeImport(directory: source)

        let files = HotwordsPackagePlan.files(
            zh: HotwordsContract.emptyStubDict(), en: HotwordsContract.emptyEnStubDict()
        ) { prepared.preparedBytes(for: $0) }
        let carried = try prepared.carryingFiles(files)

        XCTAssertEqual(carried.preparedBytes(for: HotwordsContract.dictRelativePath), HotwordsContract.emptyStubDict())
        XCTAssertEqual(
            carried.preparedBytes(for: HotwordsContract.enDictRelativePath), HotwordsContract.emptyEnStubDict())
        XCTAssertTrue(
            HotwordsPackagePlan.matches(.disabled) { carried.preparedBytes(for: $0) },
            "the installed package already holds the user's choice, so no repair pass follows")
        XCTAssertNotEqual(carried.manifest.revision, prepared.manifest.revision)
        XCTAssertTrue(carried.manifest.files.contains { $0.path == HotwordsContract.enDictRelativePath })
        XCTAssertEqual(try prepared.carryingFiles([:]).manifest.revision, prepared.manifest.revision)
    }
}
