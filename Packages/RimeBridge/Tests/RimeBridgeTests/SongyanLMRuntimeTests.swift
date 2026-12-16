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

    private func putUInt64(_ data: inout Data, at offset: Int, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.replaceSubrange(offset..<(offset + 8), with: bytes)
        }
    }

    private func putBytes(_ data: inout Data, at offset: Int, _ bytes: [UInt8]) {
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }

    private func crc32IEEE(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }

    private func sealHeaderCRC32(_ header: inout Data) {
        putUInt32(&header, at: 12, 0)
        let crc = crc32IEEE(header)
        putUInt32(&header, at: 12, crc)
    }

    private func makeLegacySylm(version: UInt32 = 2, flags: UInt32 = 1 << 3, totalSize: Int = 256) -> Data {
        var data = Data(count: totalSize)
        putBytes(&data, at: 0, Array("SYLM".utf8))
        putUInt32(&data, at: 4, version)
        putUInt32(&data, at: 8, 16_384)
        putUInt32(&data, at: 12, 512)
        putUInt32(&data, at: 16, 8)
        putUInt32(&data, at: 36, flags)
        return data
    }

    private func makeSybase(
        tier: String = "v10-s",
        embeddedPacks: [String] = ["cmn", "en"],
        archHash: [UInt8] = Array(repeating: 0xAB, count: 32),
        totalSize: UInt64 = 1024
    ) -> Data {
        var hdr = Data(count: 320)
        putBytes(&hdr, at: 0, Array("SYBS".utf8))
        putUInt32(&hdr, at: 4, 1)
        putUInt32(&hdr, at: 8, 320)
        putUInt64(&hdr, at: 16, totalSize)
        putBytes(&hdr, at: 32, archHash)
        putUInt32(&hdr, at: 96, 24_576)
        putUInt32(&hdr, at: 100, 512)
        putUInt32(&hdr, at: 104, 12)
        putUInt32(&hdr, at: 108, 8)
        putUInt32(&hdr, at: 112, 2)
        putUInt32(&hdr, at: 116, 64)
        putUInt32(&hdr, at: 120, 1024)
        putUInt32(&hdr, at: 124, 512)
        putUInt32(&hdr, at: 128, 256)
        putUInt32(&hdr, at: 132, 2)
        putUInt32(&hdr, at: 148, 4)
        putUInt32(&hdr, at: 192, UInt32(embeddedPacks.count))
        putUInt64(&hdr, at: 200, 320)
        putUInt64(&hdr, at: 208, 64)
        putUInt64(&hdr, at: 216, 384)
        putUInt64(&hdr, at: 224, 128)
        putBytes(&hdr, at: 232, Array(tier.utf8.prefix(15)))
        for (idx, pack) in embeddedPacks.prefix(4).enumerated() {
            putBytes(&hdr, at: 248 + idx * 12, Array(pack.utf8.prefix(11)))
        }
        sealHeaderCRC32(&hdr)
        var file = hdr
        if Int(totalSize) > hdr.count {
            file.append(Data(count: Int(totalSize) - hdr.count))
        }
        return file
    }

    private func makeSypack(
        packName: String = "yue",
        archHash: [UInt8] = Array(repeating: 0xAB, count: 32),
        totalSize: UInt64 = 512
    ) -> Data {
        var hdr = Data(count: 256)
        putBytes(&hdr, at: 0, Array("SYPK".utf8))
        putUInt32(&hdr, at: 4, 1)
        putUInt32(&hdr, at: 8, 256)
        putUInt64(&hdr, at: 16, totalSize)
        putBytes(&hdr, at: 32, archHash)
        putBytes(&hdr, at: 96, Array(packName.utf8.prefix(31)))
        putUInt32(&hdr, at: 128, 512)
        putUInt32(&hdr, at: 132, 12)
        putUInt32(&hdr, at: 136, 512)
        putUInt32(&hdr, at: 144, 4)
        putUInt64(&hdr, at: 176, 256)
        putUInt64(&hdr, at: 184, 64)
        sealHeaderCRC32(&hdr)
        var file = hdr
        if Int(totalSize) > hdr.count {
            file.append(Data(count: Int(totalSize) - hdr.count))
        }
        return file
    }

    private func makeSyasr(
        archHash: [UInt8] = Array(repeating: 0xAB, count: 32),
        totalSize: UInt64 = 512
    ) -> Data {
        var hdr = Data(count: 256)
        putBytes(&hdr, at: 0, Array("SYAS".utf8))
        putUInt32(&hdr, at: 4, 1)
        putUInt32(&hdr, at: 8, 256)
        putUInt64(&hdr, at: 16, totalSize)
        putBytes(&hdr, at: 32, archHash)
        putUInt32(&hdr, at: 96, 512)
        putUInt32(&hdr, at: 100, 12)
        putUInt32(&hdr, at: 104, 896)
        putUInt32(&hdr, at: 128, 4)
        putUInt64(&hdr, at: 168, 256)
        putUInt64(&hdr, at: 176, 64)
        sealHeaderCRC32(&hdr)
        var file = hdr
        if Int(totalSize) > hdr.count {
            file.append(Data(count: Int(totalSize) - hdr.count))
        }
        return file
    }

    func testLegacySylmV1AndV2AcceptedAndInspected() throws {
        let v1 = try writeTemp("legacy-v1.sylm", data: makeLegacySylm(version: 1, flags: 0))
        let v2 = try writeTemp("legacy-v2.sylm", data: makeLegacySylm(version: 2, flags: 1 << 3))

        let info1 = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: v1))
        XCTAssertEqual(info1.kind, .legacyV9)
        XCTAssertEqual(info1.formatVersion, 1)
        XCTAssertEqual(info1.vocabSize, 16_384)
        XCTAssertEqual(info1.dModel, 512)
        XCTAssertEqual(info1.nLayers, 8)
        XCTAssertEqual(info1.qatBits, 8)
        XCTAssertEqual(info1.tier, "v9")
        XCTAssertNil(info1.archHashHex)
        XCTAssertTrue(SongyanLMRuntime.validateModelFile(at: v1))
        XCTAssertFalse(SongyanLMRuntime.validateBaseModelFile(at: v1))
        XCTAssertFalse(SongyanLMRuntime.validatePackFile(at: v1))
        XCTAssertFalse(SongyanLMRuntime.validateAsrFile(at: v1))

        let info2 = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: v2))
        XCTAssertEqual(info2.kind, .legacyV9)
        XCTAssertEqual(info2.formatVersion, 2)
        XCTAssertEqual(info2.qatBits, 4)
        XCTAssertTrue(SongyanLMRuntime.validateModelFile(at: v2))
    }

    func testLegacySylmRejectsBadVersionAndShortFiles() throws {
        let badVer = try writeTemp("bad-ver.sylm", data: makeLegacySylm(version: 3))
        let tooShort = try writeTemp("short.sylm", data: makeLegacySylm(version: 2, totalSize: 64))
        let badMagic = try writeTemp("junk.sylm", data: Data(repeating: 0x41, count: 256))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badVer))
        XCTAssertFalse(SongyanLMRuntime.validateModelFile(at: badVer))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: tooShort))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badMagic))
    }

    func testSybaseV1HeaderValidatedAndInspected() throws {
        let url = try writeTemp("songyan_v10_s.sybase", data: makeSybase())
        let info = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: url))
        XCTAssertEqual(info.kind, .v10Base)
        XCTAssertEqual(info.formatVersion, 1)
        XCTAssertEqual(info.vocabSize, 24_576)
        XCTAssertEqual(info.dModel, 512)
        XCTAssertEqual(info.nLayers, 12)
        XCTAssertEqual(info.qatBits, 4)
        XCTAssertEqual(info.tier, "v10-s")
        XCTAssertEqual(info.embeddedPacks, ["cmn", "en"])
        XCTAssertEqual(info.archHashHex, String(repeating: "ab", count: 32))
        XCTAssertTrue(SongyanLMRuntime.validateModelFile(at: url))
        XCTAssertTrue(SongyanLMRuntime.validateBaseModelFile(at: url))
        XCTAssertFalse(SongyanLMRuntime.validatePackFile(at: url))
        XCTAssertFalse(SongyanLMRuntime.validateAsrFile(at: url))
    }

    func testSybaseRejectsCorruptCRCTruncatedFileAndBadDimensions() throws {
        var badCRC = makeSybase()
        badCRC[232] ^= 0x01
        let badCRCUrl = try writeTemp("bad-crc.sybase", data: badCRC)
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badCRCUrl))
        XCTAssertFalse(SongyanLMRuntime.validateModelFile(at: badCRCUrl))

        let truncated = makeSybase(totalSize: 2048).prefix(1024)
        let truncUrl = try writeTemp("trunc.sybase", data: Data(truncated))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: truncUrl))

        var badVocab = Data(makeSybase().prefix(320))
        putUInt32(&badVocab, at: 96, 16_384)
        sealHeaderCRC32(&badVocab)
        badVocab.append(Data(count: 1024 - 320))
        let badVocabUrl = try writeTemp("bad-vocab.sybase", data: badVocab)
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badVocabUrl))

        var badDir = Data(makeSybase().prefix(320))
        putUInt64(&badDir, at: 216, 960)
        putUInt64(&badDir, at: 224, 128)
        sealHeaderCRC32(&badDir)
        badDir.append(Data(count: 1024 - 320))
        let badDirUrl = try writeTemp("bad-dir.sybase", data: badDir)
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: badDirUrl))
    }

    func testSypackV1HeaderValidatedAndSeparatedFromBaseValidator() throws {
        let baseUrl = try writeTemp("base.sybase", data: makeSybase())
        let packUrl = try writeTemp("pack_yue.sypack", data: makeSypack(packName: "yue"))

        let baseInfo = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: baseUrl))
        let packInfo = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: packUrl))
        XCTAssertEqual(packInfo.kind, .v10Pack)
        XCTAssertEqual(packInfo.packName, "yue")
        XCTAssertEqual(packInfo.dModel, 512)
        XCTAssertEqual(packInfo.nLayers, 12)
        XCTAssertEqual(packInfo.archHashHex, baseInfo.archHashHex)

        XCTAssertTrue(SongyanLMRuntime.validatePackFile(at: packUrl))
        XCTAssertFalse(SongyanLMRuntime.validateModelFile(at: packUrl))
        XCTAssertFalse(SongyanLMRuntime.validateBaseModelFile(at: packUrl))
        XCTAssertFalse(SongyanLMRuntime.validateAsrFile(at: packUrl))

        let emptyNameUrl = try writeTemp("empty-pack.sypack", data: makeSypack(packName: ""))
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: emptyNameUrl))

        var corruptPack = makeSypack(packName: "yue")
        corruptPack[96] ^= 0xFF
        let corruptPackUrl = try writeTemp("corrupt-pack.sypack", data: corruptPack)
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: corruptPackUrl))
    }

    func testSyasrV1HeaderValidatedAndSeparatedFromBaseValidator() throws {
        let asrUrl = try writeTemp("speech.syasr", data: makeSyasr())
        let info = try XCTUnwrap(SongyanLMRuntime.inspectModelFile(at: asrUrl))
        XCTAssertEqual(info.kind, .v10Asr)
        XCTAssertEqual(info.tier, "syasr")
        XCTAssertEqual(info.dModel, 512)
        XCTAssertEqual(info.nLayers, 12)
        XCTAssertEqual(info.archHashHex, String(repeating: "ab", count: 32))
        XCTAssertTrue(SongyanLMRuntime.validateAsrFile(at: asrUrl))
        XCTAssertFalse(SongyanLMRuntime.validateModelFile(at: asrUrl))
        XCTAssertFalse(SongyanLMRuntime.validateBaseModelFile(at: asrUrl))
        XCTAssertFalse(SongyanLMRuntime.validatePackFile(at: asrUrl))

        var corruptAsr = makeSyasr()
        corruptAsr[104] ^= 0x01
        let corruptAsrUrl = try writeTemp("corrupt.syasr", data: corruptAsr)
        XCTAssertNil(SongyanLMRuntime.inspectModelFile(at: corruptAsrUrl))
    }

    func testSettingsRoundTrip() throws {
        let settings = SongyanLMRuntime.Settings(
            models: [
                SongyanLMRuntime.StoredModel(name: "songyan_v10_s.sybase", displayName: "v10-S", size: 37_000_000)
            ],
            packs: [
                SongyanLMRuntime.StoredModel(
                    name: "songyan-pack-yue-1234.sypack", displayName: "pack_yue.sypack", size: 11_000_000)
            ],
            activeModel: "songyan_v10_s.sybase",
            predictionEnabled: false
        )
        try SongyanLMRuntime.saveSettings(settings, in: tempDir)
        let loaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(loaded, settings)

        // Legacy settings.json without `packs` must still decode cleanly.
        let legacyJSON = Data(#"{"models":[],"activeModel":"old.sylm","predictionEnabled":true}"#.utf8)
        try legacyJSON.write(to: tempDir.appendingPathComponent("settings.json"))
        let legacyLoaded = SongyanLMRuntime.loadSettings(in: tempDir)
        XCTAssertEqual(legacyLoaded.activeModel, "old.sylm")
        XCTAssertTrue(legacyLoaded.packs.isEmpty)
        XCTAssertTrue(legacyLoaded.predictionEnabled)
    }

    func testDiscoverCompatibleLanguagePacksMatchesHashAndRespectsDirectoryPriority() throws {
        let userDir = tempDir.appendingPathComponent("user", isDirectory: true)
        let sharedDir = tempDir.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let hashA = Array(repeating: UInt8(0xAA), count: 32)
        let hashB = Array(repeating: UInt8(0xBB), count: 32)
        let baseURL = userDir.appendingPathComponent("songyan_v10_s.sybase")
        try makeSybase(archHash: hashA).write(to: baseURL)

        let userYue = userDir.appendingPathComponent("pack_yue.sypack")
        let sharedYue = sharedDir.appendingPathComponent("pack_yue.sypack")
        let sharedJa = sharedDir.appendingPathComponent("pack_ja.sypack")
        let mismatchedPack = userDir.appendingPathComponent("pack_wrong.sypack")
        let corruptPack = userDir.appendingPathComponent("pack_corrupt.sypack")
        let asrFile = userDir.appendingPathComponent("speech.syasr")

        try makeSypack(packName: "yue", archHash: hashA).write(to: userYue)
        try makeSypack(packName: "yue", archHash: hashA).write(to: sharedYue)
        try makeSypack(packName: "ja", archHash: hashA).write(to: sharedJa)
        try makeSypack(packName: "yue_other", archHash: hashB).write(to: mismatchedPack)
        var bad = makeSypack(packName: "bad", archHash: hashA)
        bad[96] ^= 0xFF
        try bad.write(to: corruptPack)
        try makeSyasr(archHash: hashA).write(to: asrFile)

        let found = SongyanLMRuntime.discoverCompatibleLanguagePacks(
            forBaseModelAt: baseURL, in: [userDir, sharedDir, userDir])
        XCTAssertEqual(found.map(\.packName), ["yue", "ja"])
        XCTAssertEqual(found[0].url.standardizedFileURL, userYue.standardizedFileURL)
        XCTAssertEqual(found[1].url.standardizedFileURL, sharedJa.standardizedFileURL)

        // Legacy v9 .sylm never discovers v10 packs.
        let legacyURL = userDir.appendingPathComponent("legacy.sylm")
        try makeLegacySylm().write(to: legacyURL)
        XCTAssertTrue(
            SongyanLMRuntime.discoverCompatibleLanguagePacks(
                forBaseModelAt: legacyURL, in: [userDir, sharedDir]
            ).isEmpty)
    }

    func testDefaultAllowedPacksForSchemaIsolatesLanguages() {
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "songyan_quanpin"), ["cmn", "en"])
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "songyan_flypy"), ["cmn", "en"])
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "songyan_jyutping"), ["cmn", "en", "yue"])
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "cantonese_hk"), ["cmn", "en", "yue"])
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "kagiroi"), ["cmn", "en", "ja"])
        XCTAssertEqual(SongyanLMRuntime.defaultAllowedPacks(forSchemaID: "ja_romaji"), ["cmn", "en", "ja"])
    }

    func testStoreAndRemoveLanguagePackPersistsAndDeletesDiskFile() throws {
        let modelDir = tempDir.appendingPathComponent("neural", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let packSource = stagingDir.appendingPathComponent("pack_yue.sypack")
        try makeSypack(packName: "yue").write(to: packSource)
        let stored = try SongyanLMRuntime.storePack(
            from: packSource, canonicalFileName: "songyan_pack_yue.sypack", displayName: "pack_yue.sypack",
            in: modelDir)
        XCTAssertEqual(stored.name, "songyan_pack_yue.sypack")
        XCTAssertEqual(stored.displayName, "pack_yue.sypack")
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelDir.appendingPathComponent(stored.name).path))
        XCTAssertEqual(SongyanLMRuntime.loadSettings(in: modelDir).packs, [stored])

        // Rejects non-pack files.
        let notAPack = stagingDir.appendingPathComponent("base.sybase")
        try makeSybase().write(to: notAPack)
        XCTAssertThrowsError(
            try SongyanLMRuntime.storePack(from: notAPack, canonicalFileName: "bad.sypack", in: modelDir)
        ) { error in
            XCTAssertEqual(error as? SongyanLMRuntime.StoreError, .invalidPackFile)
        }

        // Removing the pack deletes both the settings entry and the disk file.
        let afterRemove = try SongyanLMRuntime.removePack(named: stored.name, in: modelDir)
        XCTAssertTrue(afterRemove.packs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.appendingPathComponent(stored.name).path))
        XCTAssertTrue(SongyanLMRuntime.loadSettings(in: modelDir).packs.isEmpty)
    }

    func testPruneManagedModelsReclaimsTierSwitchV9ToV10AndOffWhilePreservingCustomModels() throws {
        let modelDir = tempDir.appendingPathComponent("neural-gc", isDirectory: true)
        let pkgResDir = tempDir.appendingPathComponent("pkg-resources", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pkgResDir, withIntermediateDirectories: true)

        let lm18 = modelDir.appendingPathComponent("songyan_lm_18m_q4.sylm")
        let lm30 = modelDir.appendingPathComponent("songyan_lm_30m_q4.sylm")
        let v10Base = modelDir.appendingPathComponent("songyan_v10_s.sybase")
        let customBase = modelDir.appendingPathComponent("user_custom.sybase")
        let managedPack = modelDir.appendingPathComponent("songyan_v10_yue.sypack")
        let customPack = modelDir.appendingPathComponent("user_custom_ja.sypack")
        let fallbackGrammar = modelDir.appendingPathComponent("songyan_gram_12m.sygr")
        let pkgGrammar = pkgResDir.appendingPathComponent("songyan_gram_12m.sygr")

        try makeLegacySylm(totalSize: 256).write(to: lm18)
        try makeLegacySylm(totalSize: 384).write(to: lm30)
        try makeSybase(totalSize: 1024).write(to: v10Base)
        try makeSybase(totalSize: 1024).write(to: customBase)
        try makeSypack(packName: "yue", totalSize: 512).write(to: managedPack)
        try makeSypack(packName: "ja", totalSize: 512).write(to: customPack)
        try Data(repeating: 0x53, count: 200).write(to: fallbackGrammar)
        try Data(repeating: 0x53, count: 300).write(to: pkgGrammar)

        let initial = SongyanLMRuntime.Settings(
            models: [
                .init(name: "songyan_lm_18m_q4.sylm", displayName: "songyan_lm_18m_q4.sylm", size: 256),
                .init(name: "songyan_lm_30m_q4.sylm", displayName: "songyan_lm_30m_q4.sylm", size: 384),
                .init(name: "songyan_v10_s.sybase", displayName: "songyan_v10_s.sybase", size: 1024),
                .init(name: "user_custom.sybase", displayName: "My Custom v10", size: 1024),
            ],
            packs: [
                .init(name: "songyan_v10_yue.sypack", displayName: "songyan_v10_yue.sypack", size: 512),
                .init(name: "user_custom_ja.sypack", displayName: "My Custom JA Pack", size: 512),
            ],
            activeModel: "songyan_lm_30m_q4.sylm",
            predictionEnabled: true)
        try SongyanLMRuntime.saveSettings(initial, in: modelDir)

        let allManagedModels: Set<String> = [
            "songyan_lm_18m_q4.sylm",
            "songyan_lm_30m_q4.sylm",
            "songyan_v10_s.sybase",
        ]
        let allManagedPacks: Set<String> = ["songyan_v10_yue.sypack"]
        let allManagedGrammars: Set<String> = ["songyan_gram_12m.sygr"]
        let allManaged = allManagedModels.union(allManagedPacks).union(allManagedGrammars)

        // Managed storage accounts for managed files across both directories and excludes custom files.
        XCTAssertEqual(
            SongyanLMRuntime.managedStorageBytes(
                in: modelDir, additionalDirectories: [pkgResDir], managedFileNames: allManaged),
            256 + 384 + 1024 + 512 + 200 + 300)

        // 1) Tier switch (`light` -> `balance`) reclaims superseded 18M while keeping 30M + grammar + custom files.
        let tierSwitch = try SongyanLMRuntime.pruneManagedModels(
            in: modelDir,
            managedModelFileNames: allManagedModels,
            keepingModelFileNames: ["songyan_lm_30m_q4.sylm", "songyan_v10_s.sybase"],
            managedPackFileNames: allManagedPacks,
            keepingPackFileNames: ["songyan_v10_yue.sypack"],
            managedGrammarFileNames: allManagedGrammars,
            keepingGrammarFileNames: ["songyan_gram_12m.sygr"])
        XCTAssertEqual(tierSwitch.removedModelNames, ["songyan_lm_18m_q4.sylm"])
        XCTAssertEqual(tierSwitch.freedBytes, 256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lm18.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lm30.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customBase.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customPack.path))

        // 2) v9 -> v10 upgrade replaces 30M `.sylm` with v10 `.sybase` + `.sypack` and reclaims old `.sylm`.
        var v10Settings = SongyanLMRuntime.loadSettings(in: modelDir)
        v10Settings.activeModel = "songyan_v10_s.sybase"
        try SongyanLMRuntime.saveSettings(v10Settings, in: modelDir)
        let v10Upgrade = try SongyanLMRuntime.pruneManagedModels(
            in: modelDir,
            managedModelFileNames: allManagedModels,
            keepingModelFileNames: ["songyan_v10_s.sybase"],
            managedPackFileNames: allManagedPacks,
            keepingPackFileNames: ["songyan_v10_yue.sypack"],
            managedGrammarFileNames: allManagedGrammars,
            keepingGrammarFileNames: [])
        XCTAssertEqual(v10Upgrade.removedModelNames, ["songyan_lm_30m_q4.sylm"])
        XCTAssertEqual(v10Upgrade.removedGrammarNames, ["songyan_gram_12m.sygr"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: lm30.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackGrammar.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: v10Base.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managedPack.path))
        XCTAssertEqual(v10Upgrade.settings.activeModel, "songyan_v10_s.sybase")

        // 3) Switching to `.off` / clearing managed models removes all remaining managed files
        //    while keeping user-imported custom base model and custom language pack completely intact.
        let cleared = try SongyanLMRuntime.pruneManagedModels(
            in: modelDir,
            managedModelFileNames: allManagedModels,
            keepingModelFileNames: [],
            managedPackFileNames: allManagedPacks,
            keepingPackFileNames: [],
            managedGrammarFileNames: allManagedGrammars,
            keepingGrammarFileNames: [])
        XCTAssertEqual(cleared.removedModelNames, ["songyan_v10_s.sybase"])
        XCTAssertEqual(cleared.removedPackNames, ["songyan_v10_yue.sypack"])
        XCTAssertNil(cleared.settings.activeModel)
        XCTAssertEqual(cleared.settings.models.map(\.name), ["user_custom.sybase"])
        XCTAssertEqual(cleared.settings.packs.map(\.name), ["user_custom_ja.sypack"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: v10Base.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: managedPack.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customBase.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customPack.path))
        XCTAssertEqual(
            SongyanLMRuntime.managedStorageBytes(in: modelDir, managedFileNames: allManaged),
            0)
    }
}
