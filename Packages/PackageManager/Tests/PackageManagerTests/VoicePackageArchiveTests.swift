import Foundation
import PackageManager
import XCTest
import ZIPFoundation

final class VoicePackageArchiveTests: XCTestCase {
    private let basic = ["NOTICE", "MODEL_LICENSE", "voice.syav", "mandarin.syad"]
    private func unpack(_ paths: [String], verify: (URL) throws -> Void = { _ in }) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("speech.zip")
        let zip = try Archive(url: url, accessMode: .create)
        for path in paths {
            let bytes = Data(path.utf8)
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate)
            {
                offset, count in bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        let dest = directory.appendingPathComponent("unpacked")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
        try VoicePackageArchive.unpack(url, into: dest)
        try verify(dest)
    }

    func testInstallsOnlySelfContainedMobilePackages() throws {
        try unpack(basic + ["profile.json"]) { dest in
            XCTAssertEqual(
                try Data(contentsOf: dest.appendingPathComponent("MODEL_LICENSE")), Data("MODEL_LICENSE".utf8))
        }
        for paths in [
            Array(basic.dropFirst()), basic + ["voice.syat"], basic + ["../selected"], basic + ["voice.sypost"],
        ] {
            XCTAssertThrowsError(try unpack(paths)) { error in
                guard case VoicePackageArchive.Failure.invalidArchive = error else { return XCTFail("\(error)") }
            }
        }
    }
}
