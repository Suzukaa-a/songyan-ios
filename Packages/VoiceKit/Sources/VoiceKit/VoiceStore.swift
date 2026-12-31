import CSongyanVoice
import Foundation

public enum VoiceError: Error, Sendable {
    case unavailable
    case invalidAudio
    case recognitionFailed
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

    public var staging: URL { root.appendingPathComponent("staging", isDirectory: true) }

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
    /// Preserves the dedicated `staging` directory so resumable downloads survive interruptions.
    private func removeLeftovers() {
        let fm = FileManager.default
        let kept = Set(
            [selection.lastPathComponent, staging.lastPathComponent, current()?.folder.lastPathComponent]
                .compactMap { $0 })
        for item in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where !kept.contains(item.lastPathComponent) {
            try? fm.removeItem(at: item)
        }
    }

    /// The host is the only writer. A failed import must leave open keyboard sessions usable.
    public func install(unpack: @Sendable (URL) async throws -> Void) async throws -> VoiceModel {
        let fm = FileManager.default
        try ensureRootDirectory()
        removeLeftovers()
        let old = current()
        let id = UUID().uuidString
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try await unpack(folder)
            let hasEditor = fm.fileExists(atPath: folder.appendingPathComponent("voice.sypost").path)
            guard Self.probeModel(at: folder, hasEditor: hasEditor) else {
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

    /// Creates and returns the persistent staging directory for resumable background downloads,
    /// excluding both `VoiceModels` and `staging` from backups. Host App only.
    public func prepareStaging() throws -> URL {
        let fm = FileManager.default
        try ensureRootDirectory()
        removeLeftovers()
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try excludeFromBackup(staging)
        return staging
    }

    /// Explicitly removes staged download files without affecting the currently selected model.
    public func discardStaging() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: staging.path) else { return }
        try fm.removeItem(at: staging)
    }

    /// Validates staged files with `sy_voice_open` and atomically promotes them to `selected`.
    /// A failed probe leaves the existing installed model untouched. Host App only.
    public func promoteStaging() throws -> VoiceModel {
        try promoteStaging(validate: Self.probeModel)
    }

    internal func promoteStaging(validate: (URL, Bool) -> Bool) throws -> VoiceModel {
        let fm = FileManager.default
        try ensureRootDirectory()
        guard fm.fileExists(atPath: staging.path) else {
            throw VoiceError.unavailable
        }
        let hasEditor = fm.fileExists(atPath: staging.appendingPathComponent("voice.sypost").path)
        guard validate(staging, hasEditor) else {
            try? fm.removeItem(at: staging)
            throw VoiceError.unavailable
        }
        let old = current()
        let id = UUID().uuidString
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try fm.moveItem(at: staging, to: folder)
        do {
            try Data(id.utf8).write(to: selection, options: .atomic)
        } catch {
            try? fm.moveItem(at: folder, to: staging)
            throw error
        }
        try? fm.removeItem(at: folder.appendingPathComponent(".voice-staging", isDirectory: true))
        if let old { try? fm.removeItem(at: old.folder) }
        return VoiceModel(folder: folder, hasEditor: hasEditor)
    }

    private func ensureRootDirectory() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try excludeFromBackup(root)
    }

    private func excludeFromBackup(_ directory: URL) throws {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func probeModel(at folder: URL, hasEditor: Bool) -> Bool {
        guard let test = sy_voice_open(folder.path, hasEditor ? 1 : 0, 0, 0, 0, nil) else {
            return false
        }
        sy_voice_close(test)
        return true
    }

    public func remove() throws {
        guard current() != nil else { return }
        try FileManager.default.removeItem(at: selection)
        removeLeftovers()
    }
}
