import Foundation
import PackageManager
import Testing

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
}
