import CSongyanVoice
import Foundation

/// Typed ASR runtime error codes matching native `SYM_*` status values.
public enum AsrErrorCode: Int32, Error, Sendable, Equatable, CaseIterable {
    case invalid = -1
    case io = -2
    case format = -3
    case limit = -4
    case noAudio = -5
    case memory = -6
    case cancelled = -7

    public init(status: Int32) {
        self = AsrErrorCode(rawValue: status) ?? .invalid
    }
}

public enum VoiceError: Error, Sendable, Equatable {
    case unavailable
    case invalidAudio
    case recognitionFailed
    case engine(AsrErrorCode)
}

public struct VoiceModel: Sendable, Equatable {
    public let folder: URL
    public let hasEditor: Bool
}

public struct VoiceStore: Sendable {
    public let root: URL

    public init(container: URL) {
        root = container.appendingPathComponent("VoiceModels", isDirectory: true)
    }

    private var selection: URL { root.appendingPathComponent("selected") }

    public func current() -> VoiceModel? {
        guard let name = try? String(contentsOf: selection, encoding: .utf8),
            let id = UUID(uuidString: name)
        else { return nil }
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return VoiceModel(
            folder: folder,
            hasEditor: FileManager.default.fileExists(atPath: folder.appendingPathComponent("voice.sypost").path))
    }

    /// Deletes what an import, a download or a removal left when the app was killed. Only the
    /// serialized host actions below call it, so nothing else is being written.
    private func removeLeftovers() {
        let fm = FileManager.default
        let kept = Set([selection.lastPathComponent, current()?.folder.lastPathComponent].compactMap { $0 })
        for item in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where !kept.contains(item.lastPathComponent) {
            try? fm.removeItem(at: item)
        }
    }

    /// The host is the only writer. A failed import must leave open keyboard sessions usable.
    public func install(unpack: @Sendable (URL) async throws -> Void) async throws -> VoiceModel {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        removeLeftovers()
        let old = current()
        let id = UUID().uuidString
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try await unpack(folder)
            let hasEditor = fm.fileExists(atPath: folder.appendingPathComponent("voice.sypost").path)
            guard let test = sy_voice_open(folder.path, hasEditor ? 1 : 0, 0, 0, 0, nil, nil) else {
                throw VoiceError.unavailable
            }
            defer { sy_voice_close(test) }
            if hasEditor && sy_voice_has_editor(test) == 0 {
                throw VoiceError.unavailable
            }
            try Task.checkCancellation()
            try Data(id.utf8).write(to: selection, options: .atomic)
            if let old { try? fm.removeItem(at: old.folder) }
            return VoiceModel(folder: folder, hasEditor: hasEditor)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    public func remove() throws {
        guard current() != nil else { return }
        try FileManager.default.removeItem(at: selection)
        removeLeftovers()
    }
}
