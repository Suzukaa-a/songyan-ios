import CSongyanLM
import Foundation
import os

/// Thread-safe Swift wrapper around the zero-dependency C++ SongyanLM (.sylm) runtime.
/// Safe to use from both HostApp and KeyboardExtension (mmap file-backed weights stay clean
/// and do not count against the iOS KeyboardExtension dirty Jetsam memory limit).
public final class SongyanLMRuntime: @unchecked Sendable {
    public struct Prediction: Sendable, Equatable {
        public let text: String
        public let score: Float

        public init(text: String, score: Float) {
            self.text = text
            self.score = score
        }
    }

    public struct StoredModel: Codable, Sendable, Identifiable, Equatable {
        public let name: String
        public let displayName: String
        public let size: Int64

        public var id: String { name }

        public init(name: String, displayName: String, size: Int64) {
            self.name = name
            self.displayName = displayName
            self.size = size
        }
    }

    public struct Settings: Codable, Sendable, Equatable {
        public var models: [StoredModel]
        public var activeModel: String?
        public var predictionEnabled: Bool

        public init(models: [StoredModel] = [], activeModel: String? = nil, predictionEnabled: Bool = true) {
            self.models = models
            self.activeModel = activeModel
            self.predictionEnabled = predictionEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([StoredModel].self, forKey: .models) ?? []
            activeModel = try c.decodeIfPresent(String.self, forKey: .activeModel)
            predictionEnabled = try c.decodeIfPresent(Bool.self, forKey: .predictionEnabled) ?? true
        }
    }

    private struct State: @unchecked Sendable {
        var model: OpaquePointer?
        var session: OpaquePointer?
        var loadedPath: String?
        var enabled: Bool = true
    }

    public static let shared = SongyanLMRuntime()

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    deinit {
        unload()
    }

    public var isLoaded: Bool {
        lock.withLock { $0.model != nil && $0.session != nil }
    }

    public var loadedPath: String? {
        lock.withLock { $0.loadedPath }
    }

    @discardableResult
    public func load(path: String) -> Bool {
        lock.withLock { state in
            if state.loadedPath == path, state.model != nil, state.session != nil {
                return true
            }
            if let s = state.session {
                sylm_session_free(s)
                state.session = nil
            }
            if let m = state.model {
                sylm_model_free(m)
                state.model = nil
            }
            state.loadedPath = nil
            guard !path.isEmpty else { return false }
            guard let model = path.withCString({ sylm_model_load_mmap($0) }) else {
                return false
            }
            guard let session = sylm_session_create(model) else {
                sylm_model_free(model)
                return false
            }
            state.model = model
            state.session = session
            state.loadedPath = path
            return true
        }
    }

    public func unload() {
        lock.withLock { state in
            if let s = state.session {
                sylm_session_free(s)
                state.session = nil
            }
            if let m = state.model {
                sylm_model_free(m)
                state.model = nil
            }
            state.loadedPath = nil
        }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock { state in
            state.enabled = enabled
            if !enabled, let s = state.session {
                sylm_session_trim_memory(s)
            }
        }
    }

    public func setContext(_ textBeforeCursor: String) {
        lock.withLock { state in
            guard state.enabled, let session = state.session else { return }
            let suffix = String(textBeforeCursor.suffix(96))
            suffix.utf8CString.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let len = max(0, buf.count - 1)
                _ = sylm_session_set_context(session, base, len)
            }
        }
    }

    public func trimMemory() {
        lock.withLock { state in
            if let session = state.session {
                sylm_session_trim_memory(session)
            }
        }
    }

    public func scoreCandidates(_ candidates: [String], lengthNorm: Bool = false) -> [Float] {
        guard !candidates.isEmpty else { return [] }
        return lock.withLock { state in
            guard state.enabled, let session = state.session else { return [] }
            let cStrings = candidates.map { strdup($0) }
            defer { cStrings.forEach { free($0) } }
            var ptrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
            var scores = [Float](repeating: -1e9, count: candidates.count)
            let rc = ptrs.withUnsafeMutableBufferPointer { pBuf in
                scores.withUnsafeMutableBufferPointer { sBuf in
                    sylm_score_candidates(
                        session,
                        pBuf.baseAddress,
                        candidates.count,
                        sBuf.baseAddress,
                        lengthNorm ? 1 : 0
                    )
                }
            }
            return rc == 0 ? scores : []
        }
    }

    public func predictNext(beamWidth: Int32 = 6, maxSteps: Int32 = 2, topK: Int32 = 16) -> [Prediction] {
        guard topK > 0 else { return [] }
        return lock.withLock { state in
            guard state.enabled, let session = state.session else { return [] }
            var raw = [sylm_prediction_t](repeating: sylm_prediction_t(), count: Int(topK))
            let count = raw.withUnsafeMutableBufferPointer { buf in
                sylm_predict_next(session, beamWidth, maxSteps, topK, buf.baseAddress)
            }
            guard count > 0 else { return [] }
            var out: [Prediction] = []
            out.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                let text = withUnsafeBytes(of: raw[i].text) { bytes -> String in
                    let ptr = bytes.bindMemory(to: CChar.self).baseAddress!
                    return String(cString: ptr)
                }
                if !text.isEmpty {
                    out.append(Prediction(text: text, score: raw[i].score))
                }
            }
            return out
        }
    }

    /// Validates the 128-byte SYLM v1/v2 binary header before storing an imported model.
    public static func validateModelFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? Int64,
            size >= 128,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return false }
        let magic = header.prefix(4)
        guard magic == Data([0x53, 0x59, 0x4C, 0x4D]) else { return false }
        let version = header.dropFirst(4).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        return version == 1 || version == 2
    }

    public static func loadSettings(in directory: URL) -> Settings {
        let file = directory.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: file),
            let decoded = try? JSONDecoder().decode(Settings.self, from: data)
        else { return Settings() }
        return decoded
    }

    public static func saveSettings(_ settings: Settings, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(settings)
        try data.write(to: directory.appendingPathComponent("settings.json"), options: .atomic)
    }
}
