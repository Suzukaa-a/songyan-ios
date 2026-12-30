import Darwin
import Foundation
import RimeKit
import os

/// One memoized `schemaValue` answer. `value == nil` is the real answer for an
/// absent key (or an unopenable schema) and must stay distinguishable from
/// "not cached", which is why it is wrapped instead of stored as `String?`.
struct RimeCachedSchemaString {
    let value: String?
}

/// One memoized `schemaStringList` answer. `value == nil` is absent/non-list;
/// `value == []` is a real empty list — the public contract keeps them apart.
struct RimeCachedSchemaList {
    let value: [String]?
}

/// Memo of schema config reads for an immutable prebuilt build. Only touched on
/// the engine queue; cleared on cleanup and whenever the build may be rewritten.
/// Only successful reads are stored, so a transient failure is re-read.
struct RimeSchemaConfigFacts {
    var components: [String: [String]] = [:]
    var strings: [String: [String: RimeCachedSchemaString]] = [:]
    var lists: [String: [String: RimeCachedSchemaList]] = [:]
    mutating func removeAll() {
        components.removeAll()
        strings.removeAll()
        lists.removeAll()
    }
}

/// Thin, thread-safe Swift wrapper over librime 1.17.0 (vendored as the
/// `RimeKit` XCFramework + the `rb_*` C bridge).
///
/// # Concurrency model
/// Every engine instance shares one process-wide dispatch queue, and librime
/// API access never leaves that queue (except the deployment notification,
/// which the C bridge reduces to an atomic state int). Only one instance may
/// be started in a process at a time. All public
/// methods are synchronous and safe to call from any thread, **but never
/// re-entrantly** (do not call a method from inside another method of this
/// object — e.g. from a callback that itself runs on the same caller).
///
/// # C memory / session lifecycle rules enforced here
/// * librime strings are copied out by the C bridge into snapshots that are
///   freed after conversion to Swift value types;
/// * `RimeSyncUserData()` destroys every librime session, so after `sync()` a
///   fresh session is created and the previously active schema re-selected;
/// * `shutdown()`/`deinit` finalize the engine on the serial queue.
// @unchecked: every mutable field is confined to `processQueue` (each entry point is a
// `queue.sync`); the remaining shared state sits behind locks.
public final class RimeEngine: @unchecked Sendable {

    public struct Configuration {
        /// Directory holding the Rime data (default.yaml, *.schema.yaml,
        /// *.dict.yaml, ...). Read-only for the engine.
        public var sharedDirectory: URL
        /// Per-device writable directory (build/, *.userdb/, sync/...).
        /// Created automatically if it does not exist.
        public var userDirectory: URL
        /// librime `app_name` — must start with "rime." so old log files are
        /// cleaned automatically.
        public var appName: String
        /// librime `distribution_version`, recorded in installation.yaml.
        /// Defaults to the running bundle's marketing version.
        public var distributionVersion: String?
        /// Immutable deployed build directory. Non-nil skips ALL maintenance;
        /// schema/version errors fail start instead of compiling dictionaries.
        public var prebuiltDirectory: URL?
        /// Development diagnostics only: records bounded actual decoder context/word samples.
        /// Default off; load outcomes contain paths/metadata only and remain available.
        public var grammarDiagnosticsEnabled: Bool

        public init(
            sharedDirectory: URL,
            userDirectory: URL,
            appName: String = "rime.songyan",
            distributionVersion: String? =
                Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            prebuiltDirectory: URL? = nil,
            grammarDiagnosticsEnabled: Bool = false
        ) {
            self.sharedDirectory = sharedDirectory
            self.userDirectory = userDirectory
            self.appName = appName
            self.distributionVersion = distributionVersion
            self.prebuiltDirectory = prebuiltDirectory
            self.grammarDiagnosticsEnabled = grammarDiagnosticsEnabled
        }
    }

    let configuration: Configuration
    private static let processQueue = DispatchQueue(
        label: "app.songyan.rimebridge.engine",
        qos: .userInteractive
    )
    var queue: DispatchQueue { Self.processQueue }
    // Written only on processQueue; the lock just makes the static storage Sendable.
    // Identity avoids retention and stays reserved until deinit's queued cleanup
    // finishes (weak references clear earlier).
    static let processOwnerID = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)

    /// Tracks the currently loaded process-wide `.sylm` model on `processQueue` so repeated
    /// keyboard appearances and schema switches skip redundant teardown/reallocation churn.
    private struct LoadedModelSignature: Equatable {
        let path: String
        let size: Int64
        let mtime: TimeInterval
    }
    nonisolated(unsafe) private static var loadedNeuralModel: LoadedModelSignature?

    // Internal (not private) only so the RimeEngine+*.swift extensions can reach it;
    // like all engine state, touch it only on `queue`. `atomicSessionID` mirrors it
    // so main-thread generation hints never block behind slow engine work.
    var engine: OpaquePointer?
    private let atomicSessionID = OSAllocatedUnfairLock<UInt>(initialState: 0)
    var session: UInt = 0 {
        didSet { atomicSessionID.withLock { $0 = session } }
    }
    // Written only on `queue`; the lock lets the main thread read it per key without
    // waiting behind a slow engine op. Main's own ops are synchronous, so it never
    // observes a value older than its last completed op.
    private let storedSnapshotRecoveryRequired = OSAllocatedUnfairLock(initialState: false)
    var snapshotRecoveryRequired: Bool {
        get { storedSnapshotRecoveryRequired.withLock { $0 } }
        set { storedSnapshotRecoveryRequired.withLock { $0 = newValue } }
    }
    var lastTrustedState: RimeState = .empty

    public var requiresSnapshotRecovery: Bool { snapshotRecoveryRequired }
    /// Read-only word-completion session (the ABC page queries the active scheme). Same
    /// engine instance, never commits, destroyed with the input session.
    var wordSession: UInt = 0
    private var wordSchemaID = ""
    var activeSchemaID: String = ""
    var explicitlySetOptions: Set<String> = []
    struct SuspendedSession {
        let schemaID: String
        let options: [(String, Int32)]
    }
    var suspendedSession: SuspendedSession?
    #if SONGYAN_TEST_FAILPOINTS
        /// Test-only (macOS real-engine harness compiles with `-DSONGYAN_TEST_FAILPOINTS`).
        /// Forces the next state read to fail before native pending commit is consumed.
        /// This symbol
        /// does not exist in app targets (the flag is never passed to Xcode builds).
        var testFailNextSnapshotOnQueue = false
    #endif
    /// Active-schema display context (capability + source facts). Read on the
    /// serialized queue and invalidated whenever the session/schema can change,
    /// so a re-deploy in the same instance cannot leave a stale mapping.
    var displayContextSchema: String = ""
    var displayContextComputed = false
    var cachedDisplayContext: RimeDisplayContext?

    /// Used on `queue` only, and only when `prebuiltDirectory` is set.
    var schemaFacts = RimeSchemaConfigFacts()
    var memoizesSchemaFacts: Bool { configuration.prebuiltDirectory != nil }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: - Lifecycle

    /// librime version, or "-" before `start()`.
    public var engineVersion: String {
        queue.sync {
            guard let engine = engine else { return "-" }
            return string(fromC: rb_engine_version(engine)) ?? "-"
        }
    }

    public var isRunning: Bool {
        queue.sync {
            guard let engine = engine else { return false }
            return rb_engine_ready(engine) != 0 && session != 0
        }
    }

    /// Initializes librime, deploys the shared data into `userDirectory` and
    /// opens the first usable session. Synchronous and potentially slow on
    /// first run (dictionary compilation) — call it off the keyboard's
    /// performance-critical path.
    public func start() throws {
        try queue.sync {
            if engine != nil { return }  // already started
            guard Self.processOwnerID.withLock({ $0 }) == nil else {
                throw RimeEngineError.initializationFailed(
                    "another RimeEngine is active in this process; shut it down first")
            }
            rb_grammar_diagnostics_reset(configuration.grammarDiagnosticsEnabled ? 1 : 0)
            let fm = FileManager.default
            let sharedExists = fm.fileExists(atPath: configuration.sharedDirectory.path)
            guard sharedExists else {
                throw RimeEngineError.initializationFailed(
                    "shared data directory missing: \(configuration.sharedDirectory.path)")
            }
            if let prebuilt = configuration.prebuiltDirectory {
                try validatePrebuiltDirectory(prebuilt)
            }
            try fm.createDirectory(
                at: configuration.userDirectory,
                withIntermediateDirectories: true
            )

            let cEngine = configuration.sharedDirectory.path.withCString { sharedPtr in
                configuration.userDirectory.path.withCString { userPtr in
                    configuration.appName.withCString { appPtr in
                        withOptionalCString(configuration.distributionVersion) { versionPtr in
                            if let prebuilt = configuration.prebuiltDirectory {
                                return prebuilt.path.withCString {
                                    rb_engine_create_prebuilt(sharedPtr, userPtr, appPtr, versionPtr, $0)
                                }
                            }
                            return rb_engine_create(sharedPtr, userPtr, appPtr, versionPtr)
                        }
                    }
                }
            }
            guard let cEngine = cEngine else {
                throw RimeEngineError.initializationFailed(
                    "rb_engine_create returned NULL")
            }
            engine = cEngine
            guard rb_engine_ready(cEngine) != 0 else {
                var detail = "engine not ready"
                if let errorPtr = rb_engine_last_error(cEngine) {
                    detail = String(cString: errorPtr)
                }
                cleanupEngineOnQueue()
                throw RimeEngineError.initializationFailed(detail)
            }
            let sid = rb_session_create(cEngine)
            guard sid != 0 else {
                cleanupEngineOnQueue()
                throw RimeEngineError.initializationFailed("cannot create session")
            }
            session = sid
            let owner = ObjectIdentifier(self)
            Self.processOwnerID.withLock { $0 = owner }
            activeSchemaID = readCurrentSchemaIDOnQueue()
            if configuration.prebuiltDirectory != nil && (activeSchemaID.isEmpty || activeSchemaID == ".default") {
                cleanupEngineOnQueue()
                throw RimeEngineError.initializationFailed(
                    "prebuilt default schema is unavailable; republish from the host App")
            }
        }
    }

    /// Releases the engine and all librime state. Idempotent; safe to call
    /// when not started. Call start() to reopen this instance afterwards.
    public func shutdown() {
        queue.sync {
            cleanupEngineOnQueue()
        }
    }

    /// A hidden keyboard must not retain the userdb file lock across iOS suspension.
    /// Keep librime initialized so the same engine and route can be reused on return.
    @discardableResult
    public func suspendSession() -> Bool {
        queue.sync {
            guard let engine, session != 0 else { return false }
            let schemaID = readCurrentSchemaIDOnQueue()
            let names = explicitlySetOptions.union([
                "ascii_mode", "full_shape", "simplification", "ascii_punct",
            ])
            let options = names.sorted().map { name in
                (name, name.withCString { rb_get_option(engine, session, $0) })
            }
            rb_session_destroy(engine, session)
            session = 0
            destroyWordSessionOnQueue()
            suspendedSession = SuspendedSession(schemaID: schemaID, options: options)
            invalidateDisplayContextOnQueue()
            return true
        }
    }

    /// Restore only the session, not the deployed engine. A failed restore stays
    /// suspended so a later appearance can retry without claiming input succeeded.
    @discardableResult
    public func resumeSession() throws -> Bool {
        try queue.sync {
            guard let saved = suspendedSession else { return false }
            guard let engine else { throw RimeEngineError.notStarted }
            // Another path (redeploy/sync) rebuilt the session while suspended: don't stack a second one (it would leak and hold the userdb).
            guard session == 0 else {
                suspendedSession = nil
                return false
            }
            let restoredSession = rb_session_create(engine)
            guard restoredSession != 0 else {
                throw RimeEngineError.operationFailed("cannot recreate suspended session")
            }
            session = restoredSession
            let restored =
                saved.schemaID.isEmpty
                || saved.schemaID.withCString {
                    rb_select_schema(engine, restoredSession, $0) != 0
                }
            guard restored else {
                rb_session_destroy(engine, restoredSession)
                session = 0
                throw RimeEngineError.operationFailed("cannot restore suspended schema")
            }
            for (name, value) in saved.options {
                name.withCString { _ = rb_set_option(engine, restoredSession, $0, value) }
            }
            activeSchemaID = readCurrentSchemaIDOnQueue()
            invalidateDisplayContextOnQueue()
            guard let state = snapshotOnQueue(recovering: true), !state.isComposing,
                state.commitText.isEmpty
            else {
                rb_session_destroy(engine, restoredSession)
                session = 0
                throw RimeEngineError.snapshotUnavailable
            }
            snapshotRecoveryRequired = false
            lastTrustedState = state.withoutCommit()
            suspendedSession = nil
            return true
        }
    }

    deinit {
        // No other strong reference can exist at this point; still serialize
        // the finalize on our own queue for safety.
        queue.sync {
            cleanupEngineOnQueue()
        }
    }

    func destroyWordSessionOnQueue() {
        if let engine, wordSession != 0 { rb_session_destroy(engine, wordSession) }
        wordSession = 0
        wordSchemaID = ""
    }

    /// A second session holds its own schema, translators and dictionary pages; a
    /// keyboard extension's memory limit is tight, so it lives only while ABC is used.
    public func releaseWordCompletions() {
        queue.sync { destroyWordSessionOnQueue() }
    }

    /// librime-predict's switch (`predictor` checks it on every context update).
    static let predictionOption = "prediction"

    /// Completions of `prefix` from a read-only session on `schemaID` (candidate
    /// texts in engine order, at most `limit`). nil = the schema cannot be selected
    /// or the engine is not running; the caller then offers no suggestions.
    public func wordCompletions(prefix: String, schemaID: String, limit: Int) -> [String]? {
        queue.sync {
            guard let engine, session != 0, !schemaID.isEmpty, limit > 0,
                let api = rime_get_api()
            else { return nil }
            if wordSession == 0 || wordSchemaID != schemaID {
                destroyWordSessionOnQueue()
                let created = rb_session_create(engine)
                guard created != 0 else { return nil }
                guard schemaID.withCString({ rb_select_schema(engine, created, $0) != 0 }),
                    readSchemaID(session: created, api: api) == schemaID
                else {
                    rb_session_destroy(engine, created)
                    return nil
                }
                // A read-only lookup session never predicts: librime-predict's engine state is
                // shared per database across sessions, so a second predicting session would
                // disturb the keyboard's own predictions (and crashed the simplifier behind
                // them on device). The option is the one `predictor` consults; absent → no-op.
                Self.predictionOption.withCString { _ = rb_set_option(engine, created, $0, 0) }
                api.pointee.clear_composition(created)
                wordSession = created
                wordSchemaID = schemaID
            }
            defer { api.pointee.clear_composition(wordSession) }
            guard !prefix.isEmpty else { return [] }
            guard prefix.withCString({ api.pointee.set_input(wordSession, $0) }) != 0 else { return nil }
            var iterator = RimeCandidateListIterator()
            guard api.pointee.candidate_list_begin(wordSession, &iterator) != 0 else { return [] }
            defer { api.pointee.candidate_list_end(&iterator) }
            var words: [String] = []
            while words.count < limit, api.pointee.candidate_list_next(&iterator) != 0 {
                if let text = string(fromC: iterator.candidate.text), !text.isEmpty { words.append(text) }
            }
            return words
        }
    }

    /// Schemas a word-completion session may use for `sourceSchemaID`, read from its
    /// own config: each `table_translator@ns` it mounts (as `ns` and as `ns/dictionary`),
    /// then the source itself. No recipe or dictionary name is assumed; ids that
    /// are not selectable schemas simply fail in `wordCompletions`.
    public func wordCompletionSchemas(sourceSchemaID: String) -> [String] {
        queue.sync {
            guard !sourceSchemaID.isEmpty else { return [] }
            var chain: [String] = []
            let prefix = "table_translator@"
            for translator in schemaStringListOnQueue(sourceSchemaID, key: "engine/translators") ?? []
            where translator.hasPrefix(prefix) {
                let namespace = String(translator.dropFirst(prefix.count))
                let dictionaryKey = "\(namespace)/dictionary"
                let dictionary = schemaStringsOnQueue(sourceSchemaID, keys: [dictionaryKey])?[dictionaryKey]
                for id in [namespace, dictionary].compactMap({ $0 })
                where !id.isEmpty && id != sourceSchemaID && !chain.contains(id) {
                    chain.append(id)
                }
            }
            chain.append(sourceSchemaID)
            return chain
        }
    }

    private func readSchemaID(session: UInt, api: UnsafeMutablePointer<RimeApi>) -> String {
        var status = RimeStatus()
        status.data_size = Int32(MemoryLayout<RimeStatus>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_status(session, &status) != 0 else { return "" }
        defer { _ = api.pointee.free_status(&status) }
        return status.schema_id.flatMap { string(fromC: $0) } ?? ""
    }

    func cleanupEngineOnQueue() {
        destroyWordSessionOnQueue()
        let hadEngine = engine != nil
        if let engine = engine {
            if session != 0 {
                rb_session_destroy(engine, session)
                session = 0
            }
            rb_lm_unload_model()
            rb_lm_unload_grammar()
            Self.loadedNeuralModel = nil
            rb_engine_destroy(engine)
            self.engine = nil
        }
        session = 0
        suspendedSession = nil
        snapshotRecoveryRequired = false
        lastTrustedState = .empty
        activeSchemaID = ""
        explicitlySetOptions.removeAll()
        displayContextSchema = ""
        displayContextComputed = false
        cachedDisplayContext = nil
        schemaFacts.removeAll()
        let owner = ObjectIdentifier(self)
        Self.processOwnerID.withLock { if $0 == owner { $0 = nil } }
        if hadEngine {
            // Return freed librime/OpenCC/Lua/LM small-zone pages to the OS immediately so
            // in-process reloads do not accumulate dirty pages toward the extension Jetsam limit.
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: - State

    /// Current schema id, or nil when idle/unknown.
    public var currentSchemaID: String? {
        queue.sync {
            let schema = readCurrentSchemaIDOnQueue()
            return schema.isEmpty ? nil : schema
        }
    }

    /// Current full state snapshot. Consumes any pending commit exactly once;
    /// action methods already consume theirs in the returned state. If reading
    /// fails, returns the last trusted observation without a commit and sets
    /// `requiresSnapshotRecovery`; it does not claim the observation is current.
    public func state() -> RimeState {
        queue.sync {
            snapshotOnQueue() ?? lastTrustedState
        }
    }

    /// Reads a candidate page of the current segment by absolute index, **read-only**, for
    /// cross-page browsing: it never changes the engine's current page, highlight or
    /// selected candidate (unlike `pageForward/Backward` -> `change_page` -> `Context::Highlight`).
    /// It uses librime's candidate list iterator (`candidate_list_from_index` +
    /// `candidate_list_next`), which only reads the current segment's menu (generating
    /// candidates via the translator if needed) and never writes `selected_index`.
    ///
    /// Error / end semantics (matching librime 1.17 `RimeCandidateListFromIndex`):
    ///   * engine not started / no session / no `RimeApi` -> `throw` (genuinely unavailable, retryable);
    ///   * invalid `fromIndex`/`count` -> `throw` (caller bug, never treated as an empty page);
    ///   * `candidate_list_from_index` returns false **only when the session is invalid or
    ///     the Context has no menu** (it is not an out-of-range check; `index` is just the
    ///     iteration start). The read-only `get_status` tells them apart: live session =>
    ///     no candidate list (not composing / empty) => return `[]`; dead session => `throw`;
    ///   * running past the end is `candidate_list_next` returning false, yielding an
    ///     empty or short page (a short page is a real EOF), not a failure.
    /// - Parameters:
    ///   - fromIndex: global absolute index (0-based, accumulated across pages).
    ///   - count: maximum number of candidates to read (usually the current pageSize).
    public func readCandidatePage(fromIndex: Int, count: Int, includeReadings: Bool = false) throws -> [RimeCandidate] {
        try queue.sync {
            // Protect both the C index conversion and the page reservation from malformed requests.
            guard fromIndex >= 0, fromIndex < Int(Int32.max),
                count > 0, count <= 1024, count <= Int(Int32.max) - fromIndex
            else {
                throw RimeEngineError.operationFailed(
                    RimeText.format(
                        "engine.diagnostic.candidateRequestInvalid", String(describing: fromIndex),
                        String(describing: count)))
            }
            guard engine != nil else { throw RimeEngineError.notStarted }
            guard session != 0, let api = rime_get_api() else {
                throw RimeEngineError.noSession
            }
            var iterator = RimeCandidateListIterator()
            guard api.pointee.candidate_list_from_index(session, &iterator, Int32(fromIndex)) != 0 else {
                // Only two causes remain: invalid session, or no menu in the Context.
                // get_status only reads session/schema/context; it never touches menu/commit/highlight.
                guard hasLiveStatusOnQueue(api: api) else { throw RimeEngineError.noSession }
                return []
            }
            defer { api.pointee.candidate_list_end(&iterator) }
            // Per-page-slot select metadata, read once from the LIVE schema. This
            // dedicated helper consumes no pending commit (unlike rb_snapshot_get)
            // and is page-independent, so every read-only page keeps the schema's
            // own slot labels. Undeclared stays nil; nothing is fabricated.
            let selectMetadata = contextSelectMetadataOnQueue()
            var entries: [(text: String, comment: String?)] = []
            entries.reserveCapacity(count)
            while entries.count < count, api.pointee.candidate_list_next(&iterator) != 0 {
                entries.append(
                    (
                        string(fromC: iterator.candidate.text) ?? "",
                        iterator.candidate.comment.flatMap { string(fromC: $0) }
                    ))
            }
            let readings = includeReadings ? candidateReadingsOnQueue(fromIndex: fromIndex, count: entries.count) : []
            let page = entries.enumerated().map { offset, entry in
                let reading = offset < readings.count ? readings[offset] : nil
                var selectKey: String?
                var selectLabel: String?
                if let metadata = selectMetadata, metadata.pageSize > 0 {
                    let slot = (fromIndex + offset) % metadata.pageSize
                    selectKey = metadata.selectKey(pageLocalIndex: slot)
                    selectLabel = metadata.selectLabel(pageLocalIndex: slot)
                }
                return RimeCandidate(
                    text: entry.text, comment: entry.comment,
                    readingPaths: reading?.paths, readingsComplete: reading?.complete ?? false,
                    selectKey: selectKey, selectLabel: selectLabel)
            }
            return page
        }
    }

    private struct ReadingWire: Decodable {
        let paths: [[String]]
        let complete: Bool
    }

    /// Must run on `queue`. One entry per candidate; nil where the engine cannot prove a reading.
    /// Asking once per page checks the schema once instead of once per candidate.
    private func candidateReadingsOnQueue(fromIndex: Int, count: Int) -> [ReadingWire?] {
        guard count > 0,
            let json = rb_copy_candidate_syllables_range_json(session, Int32(fromIndex), Int32(count))
        else { return [] }
        defer { free(json) }
        // Decoding copies every string out before the deferred free.
        let bytes = Data(bytesNoCopy: json, count: strlen(json), deallocator: .none)
        return (try? JSONDecoder().decode([ReadingWire?].self, from: bytes)) ?? []
    }

    /// Must run on `queue`. Read-only schema slot metadata for cross-page
    /// browsing. nil when the bridge cannot answer (no session/schema); an
    /// undeclared list decodes to nil slots, never a synthesized default.
    private func contextSelectMetadataOnQueue() -> RimePageSelectMetadata? {
        guard session != 0 else { return nil }
        guard let json = rb_copy_context_metadata_json(session) else { return nil }
        defer { free(json) }
        return RimePageSelectMetadata(json: Data(String(cString: json).utf8))
    }

    /// `RimeGetStatus` returns false only when session/context/schema is missing; it is
    /// read-only (builds no candidate page, consumes no commit, leaves highlight/page alone).
    /// Used only to tell "invalid session" from "no menu".
    func hasLiveStatusOnQueue(api: UnsafeMutablePointer<RimeApi>) -> Bool {
        guard session != 0 else { return false }
        var status = RimeStatus()
        status.data_size = Int32(MemoryLayout<RimeStatus>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_status(session, &status) != 0 else { return false }
        _ = api.pointee.free_status(&status)
        return true
    }

    private let storedSpellingDemand = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)

    /// Composition display request, and the **fail-closed gate before decoding**. The
    /// front end (the active 14/9-key layout) installs this closure; only when it returns
    /// true while composing do `state()`, every action's `RimeState.highlightedSpelling`
    /// and `highlightedSpelling()` ask the engine for spelling (which triggers candidate
    /// decoding). When it returns false or is not installed (nil), there is zero candidate
    /// spelling decoding **even if the current schema carries an authorized
    /// `keyboard_adapter` capability block**: the block is never used to decode or to
    /// bypass this gate. When true, the existing `authorizedMode()` contract (version /
    /// mode / source / producer agreement) must still pass.
    /// The closure is evaluated on the engine's serial queue, so it sees the same snapshot
    /// as the candidate list; the failure fallback path also uses the current layout.
    /// Default nil = never request.
    public var spellingDemand: (@Sendable () -> Bool)? {
        get { storedSpellingDemand.withLock { $0 } }
        set { storedSpellingDemand.withLock { $0 = newValue } }
    }

    // MARK: - Schema

    @discardableResult
    public func selectSchema(_ schemaID: String) -> Bool {
        queue.sync {
            guard let engine = engine, session != 0, !snapshotRecoveryRequired else { return false }
            let ok = schemaID.withCString { idPtr in
                rb_select_schema(engine, session, idPtr) != 0
            }
            if ok {
                activeSchemaID = readCurrentSchemaIDOnQueue()
                invalidateDisplayContextOnQueue()
            }
            return ok
        }
    }

    // MARK: - Key input

    /// Feeds one key. Returns whether librime consumed the key plus the state
    /// after the key (see `RimeActionResult`).
    @discardableResult
    public func processKey(_ key: RimeKey) throws -> RimeActionResult {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let engine else { throw RimeEngineError.notStarted }
            let consumed =
                rb_process_key(
                    engine, session, key.keycode, key.modifiers.rawValue
                ) != 0
            let state = try actionSnapshotOnQueue()
            return RimeActionResult(consumed: consumed, state: state)
        }
    }

    /// Feeds one key of a batch with the same effect on the session as
    /// `processKey`, but reads no state; call `actionState()` after the last key.
    public func feedKey(_ key: RimeKey) throws -> RimeKeyFeed {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let engine else { throw RimeEngineError.notStarted }
            var result = rb_key_result()
            guard rb_process_key_brief(engine, session, key.keycode, key.modifiers.rawValue, &result) != 0 else {
                throw RimeEngineError.noSession
            }
            defer { rb_key_result_free(engine, &result) }
            return RimeKeyFeed(
                consumed: result.consumed != 0, isComposing: result.is_composing != 0,
                hasInput: result.has_input != 0, commitText: string(fromC: result.commit_text) ?? "")
        }
    }

    /// Moves the composition caret by `offset` input characters and stops at either end, reported
    /// like a fed key. librime's own Left / Right keys jump by syllable and wrap from one end to the
    /// other, which a caret drag must never do. The caret moves by whole characters, so a
    /// multi-byte input never splits.
    public func feedCaretMove(by offset: Int) throws -> RimeKeyFeed {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard engine != nil, let api = rime_get_api(), let getInput = api.pointee.get_input,
                let getCaret = api.pointee.get_caret_pos, let setCaret = api.pointee.set_caret_pos
            else { throw RimeEngineError.notStarted }
            guard let input = getInput(session) else {
                return RimeKeyFeed(consumed: false, isComposing: false, hasInput: false, commitText: "")
            }
            let bytes = Array(String(cString: input).utf8)
            // Byte offsets where a character starts, and the end.
            let stops = bytes.indices.filter { bytes[$0] & 0xC0 != 0x80 } + [bytes.count]
            let caret = getCaret(session)
            let at = stops.firstIndex { $0 >= caret } ?? stops.count - 1
            let target = min(max(at + offset, 0), stops.count - 1)
            let moved = stops[target] != caret
            if moved { setCaret(session, stops[target]) }
            return RimeKeyFeed(consumed: moved, isComposing: !bytes.isEmpty, hasInput: !bytes.isEmpty, commitText: "")
        }
    }

    /// The state after keys fed with `feedKey`, with the same failure contract
    /// as an action's own read.
    public func actionState() throws -> RimeState {
        try queue.sync {
            try requireReadableSessionOnQueue()
            return try actionSnapshotOnQueue()
        }
    }

    /// Feeds a whole key sequence (letters/`{Return}`/`{BackSpace}` braces),
    /// same grammar as librime's `simulate_key_sequence`. Mostly for tests.
    @discardableResult
    public func processKeySequence(_ sequence: String) throws -> RimeActionResult {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let engine else { throw RimeEngineError.notStarted }
            let consumed = sequence.withCString { seqPtr in
                rb_simulate_key_sequence(engine, session, seqPtr) != 0
            }
            let state = try actionSnapshotOnQueue()
            return RimeActionResult(consumed: consumed, state: state)
        }
    }

    /// Replaces the raw uncommitted input string in one engine op so multi-character insertions
    /// (such as glide typing or stroke undo) run composition and neural LM reranking only once.
    public func setRawInput(_ input: String) throws -> RimeState? {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let api = rime_get_api() else { return nil }
            let ok = input.withCString { ptr in
                api.pointee.set_input(session, ptr) != 0
            }
            guard ok else { return nil }
            return try actionSnapshotOnQueue()
        }
    }

    /// Programmatic confirmation of the current composition. Unlike Return,
    /// this commits the composed candidate rather than a schema's raw-code action.
    @discardableResult
    public func commitComposition() throws -> RimeActionResult {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let engine else { throw RimeEngineError.notStarted }
            let ok = rb_commit_composition(engine, session) != 0
            let state = try actionSnapshotOnQueue()
            return RimeActionResult(consumed: ok, state: state)
        }
    }

    // MARK: - Candidates & paging

    /// The post-backspace rerank mutates librime's menu before the new page
    /// reaches the main actor. Resolve and commit on the same serial queue.
    public func selectCandidate(_ index: Int, matching text: String, absolute: Bool) throws -> RimeState? {
        try queue.sync {
            try requireReadableSessionOnQueue()
            guard let engine, index >= 0, index < Int(Int32.max) else { return nil }
            let menu = lastTrustedState
            let offset = menu.pageIndex * menu.pageSize
            let original = absolute ? index : offset + index
            guard let target = findCandidateOnQueue(text, original: original, pageOffset: offset) else { return nil }
            guard rb_select_candidate(engine, session, target) != 0 else { return nil }
            return try actionSnapshotOnQueue()
        }
    }

    private func findCandidateOnQueue(_ text: String, original: Int, pageOffset: Int) -> Int? {
        let page = lastTrustedState.candidates
        let local = original - pageOffset
        let onPage = page.indices.contains(local)
        if onPage {
            if page[local].text == text { return original }
            if let moved = page.firstIndex(where: { $0.text == text }) { return pageOffset + moved }
        }
        // A distant browsed slot can still match. If it moved, search only the
        // bounded leading window, never the entire dictionary.
        guard let api = rime_get_api() else { return nil }
        func find(from start: Int, count: Int) -> Int? {
            var iterator = RimeCandidateListIterator()
            guard let first = Int32(exactly: start),
                api.pointee.candidate_list_from_index(session, &iterator, first) != 0
            else { return nil }
            defer { api.pointee.candidate_list_end(&iterator) }
            for slot in start..<(start + count) {
                guard api.pointee.candidate_list_next(&iterator) != 0 else { break }
                if string(fromC: iterator.candidate.text) == text { return slot }
            }
            return nil
        }
        if !onPage, let exact = find(from: original, count: 1) { return exact }
        return find(from: 0, count: max(64, min(lastTrustedState.pageSize, 256)))
    }

    /// Selects the candidate at `index` (0-based) on the current page.
    @discardableResult
    public func selectCandidate(_ index: Int) -> RimeState? {
        queue.sync { () -> RimeState? in
            guard let engine = engine, session != 0, !snapshotRecoveryRequired else { return nil }
            guard index >= 0 else { return nil }
            guard rb_select_candidate_on_current_page(engine, session, index) != 0 else {
                return nil
            }
            return snapshotOnQueue()
        }
    }

    /// Selects a candidate by absolute index across pages (0-based).
    @discardableResult
    public func selectCandidateAbsolute(_ index: Int) -> RimeState? {
        queue.sync { () -> RimeState? in
            guard let engine = engine, session != 0, !snapshotRecoveryRequired, index >= 0 else { return nil }
            guard rb_select_candidate(engine, session, index) != 0 else {
                return nil
            }
            return snapshotOnQueue()
        }
    }

    @discardableResult
    public func pageForward() -> RimeState? {
        flipPage(backward: false)
    }

    @discardableResult
    public func pageBackward() -> RimeState? {
        flipPage(backward: true)
    }

    private func flipPage(backward: Bool) -> RimeState? {
        queue.sync { () -> RimeState? in
            guard let engine = engine, session != 0, !snapshotRecoveryRequired else { return nil }
            rb_change_page(engine, session, backward ? 1 : 0)
            return snapshotOnQueue()
        }
    }

    // MARK: - Editing

    /// Clears the current composition without committing.
    ///
    /// Best-effort void variant kept for callers that do not need a confirmed
    /// post-state (deployment/self-test teardown). The input-cancellation path
    /// must use `cancelComposition()` instead: this variant silently ignores a
    /// missing session and a failed state read, so it cannot authorize clearing
    /// host text.
    public func clearComposition() {
        queue.sync {
            guard let engine = engine, session != 0, !snapshotRecoveryRequired else { return }
            rb_clear_composition(engine, session)
        }
    }

    /// Cancels the current composition and returns a **validated** post-state,
    /// or throws. Unlike `clearComposition()` this never substitutes success:
    ///   * engine not started → `notStarted`;
    ///   * session/api unavailable or clear refused → `noSession`;
    ///   * the state read after the clear fails → `operationFailed`.
    ///
    /// Clear and the post-state read happen in the **same serial queue step** as
    /// the owning engine, so no other engine action can interleave between them.
    /// A read failure must never be folded into `.empty` (which would look like a
    /// successful non-composing state and grant the host a false clear license).
    public func cancelComposition() throws -> RimeState {
        try queue.sync {
            guard engine != nil else { throw RimeEngineError.notStarted }
            guard session != 0, let api = rime_get_api(), hasLiveStatusOnQueue(api: api) else {
                throw RimeEngineError.noSession
            }
            guard rb_clear_composition(engine, session) != 0 else {
                throw RimeEngineError.noSession
            }
            // ClearComposition does not clear Session's pending commit. Consume and
            // free it explicitly: cancellation never delivers an earlier failed action.
            var discarded = RimeCommit()
            discarded.data_size = Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size)
            if api.pointee.get_commit(session, &discarded) != 0 {
                _ = api.pointee.free_commit(&discarded)
            }
            guard let state = snapshotOnQueue(recovering: true),
                !state.isComposing, state.input.isEmpty, state.commitText.isEmpty
            else {
                snapshotRecoveryRequired = true
                throw RimeEngineError.snapshotUnavailable
            }
            snapshotRecoveryRequired = false
            lastTrustedState = state.withoutCommit()
            return state
        }
    }

    #if SONGYAN_TEST_FAILPOINTS
        /// Test-only (see `testFailNextSnapshotOnQueue`). Arms a single forced
        /// snapshot-read failure, executed by the next `cancelComposition()` on the
        /// owning serial queue. Absent from app targets.
        public func armCancelSnapshotFailureForTesting() { armSnapshotFailureForTesting() }

        public func armSnapshotFailureForTesting() {
            queue.sync { testFailNextSnapshotOnQueue = true }
        }
    #endif

    // MARK: - Options (ascii_mode, full_shape, simplification, ...)

    public func setOption(_ option: String, value: Bool) {
        queue.sync {
            guard let engine = engine, session != 0, !snapshotRecoveryRequired else { return }
            _ = option.withCString { optPtr in
                rb_set_option(engine, session, optPtr, value ? 1 : 0)
            }
            explicitlySetOptions.insert(option)
        }
    }

    public func option(_ option: String) -> Bool {
        queue.sync {
            guard let engine = engine, session != 0 else { return false }
            return option.withCString { optPtr in
                rb_get_option(engine, session, optPtr) != 0
            }
        }
    }

    // MARK: - SongyanLM (.sylm) & Songyan Grammar (.sygr)

    private typealias NativeStatusFn = @convention(c) () -> Int32

    private static func nativeLastModelStatusOnQueue() -> SongyanLMRuntime.ModelLoadStatus? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "rb_lm_last_model_status") else {
            return nil
        }
        let fn = unsafeBitCast(sym, to: NativeStatusFn.self)
        return SongyanLMRuntime.ModelLoadStatus.fromNativeCode(fn())
    }

    private static func nativeLastGrammarStatusOnQueue() -> SongyanLMRuntime.ModelLoadStatus? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "rb_lm_last_grammar_status") else {
            return nil
        }
        let fn = unsafeBitCast(sym, to: NativeStatusFn.self)
        return SongyanLMRuntime.ModelLoadStatus.fromNativeCode(fn())
    }

    @discardableResult
    public func loadNeuralModel(at url: URL) -> Bool {
        loadNeuralModelWithStatus(at: url) == .ok
    }

    @discardableResult
    public func loadNeuralModelWithStatus(at url: URL) -> SongyanLMRuntime.ModelLoadStatus {
        queue.sync {
            let signature = Self.modelSignature(for: url)
            if let signature, Self.loadedNeuralModel == signature, rb_lm_is_loaded() != 0 {
                return .ok
            }
            let loaded = url.path.withCString { rb_lm_load_model($0) != 0 }
            Self.loadedNeuralModel = loaded ? signature : nil
            if loaded {
                return .ok
            }
            if let nativeStatus = Self.nativeLastModelStatusOnQueue(), nativeStatus.isFailure {
                return nativeStatus
            }
            return SongyanLMRuntime.diagnoseModelFile(at: url)
        }
    }

    public func unloadNeuralModel() {
        queue.sync {
            let wasLoaded = Self.loadedNeuralModel != nil || rb_lm_is_loaded() != 0
            Self.loadedNeuralModel = nil
            rb_lm_unload_model()
            if wasLoaded { malloc_zone_pressure_relief(nil, 0) }
        }
    }

    private static func modelSignature(for url: URL) -> LoadedModelSignature? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = attrs[.size] as? Int64,
            let mtime = attrs[.modificationDate] as? Date
        else { return nil }
        return LoadedModelSignature(path: url.path, size: size, mtime: mtime.timeIntervalSince1970)
    }

    public func isNeuralModelLoaded() -> Bool {
        queue.sync { rb_lm_is_loaded() != 0 }
    }

    public func enqueueNeuralEnabled(_ enabled: Bool) {
        // The filter survives a suspended session, but not a change of keyboard.
        let owner = ObjectIdentifier(self)
        queue.async {
            guard Self.processOwnerID.withLock({ $0 }) == owner else { return }
            rb_lm_set_enabled(enabled ? 1 : 0)
        }
    }

    public func setNeuralPredictionEnabled(_ enabled: Bool) {
        queue.sync { rb_lm_set_prediction_enabled(enabled ? 1 : 0) }
    }

    /// Lock-free atomic hint telling SongyanLM how many follow-up keys are already queued behind
    /// the current keystroke so mid-burst intermediate keys skip neural reranking.
    public static func setNeuralPendingKeys(_ count: Int) {
        rb_lm_set_pending_keys(Int32(max(0, count)))
    }

    public func setNeuralContext(_ textBeforeCursor: String) {
        queue.sync { Self.setNeuralContextOnQueue(textBeforeCursor) }
    }

    public func enqueueNeuralContext(_ textBeforeCursor: String) {
        enqueueForSession { _ in Self.setNeuralContextOnQueue(textBeforeCursor) }
    }

    private static func setNeuralContextOnQueue(_ textBeforeCursor: String) {
        let suffix = String(textBeforeCursor.suffix(96))
        suffix.utf8CString.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let len = max(0, buf.count - 1)
            _ = rb_lm_set_context(base, len)
        }
    }

    /// Drop typing buffers while browsing or dictating. The caller supplies
    /// the current context on return. Recent word choices stay in the session.
    public func releaseNeuralWorkspace() {
        queue.sync {
            rb_lm_pause_for_dictation()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    public func trimNeuralMemory() {
        queue.sync {
            rb_lm_trim_memory()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    @discardableResult
    public func loadSongyanGrammar(at url: URL) -> Bool {
        loadSongyanGrammarWithStatus(at: url) == .ok
    }

    @discardableResult
    public func loadSongyanGrammarWithStatus(at url: URL) -> SongyanLMRuntime.ModelLoadStatus {
        queue.sync {
            let loaded = url.path.withCString { rb_lm_load_grammar($0) != 0 }
            if loaded {
                return .ok
            }
            if let nativeStatus = Self.nativeLastGrammarStatusOnQueue(), nativeStatus.isFailure {
                return nativeStatus
            }
            return SongyanLMRuntime.diagnoseSygrFile(at: url)
        }
    }

    public func unloadSongyanGrammar() {
        queue.sync {
            rb_lm_unload_grammar()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    /// Sets a Rime context property on the active session (serialised on the engine queue).
    public func setProperty(_ property: String, value: String) {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired,
                let api = rime_get_api()
            else { return }
            property.withCString { propPtr in
                value.withCString { valPtr in
                    api.pointee.set_property(session, propPtr, valPtr)
                }
            }
        }
    }

    /// Arms one-shot on-demand Tier-3 reranking via `songyan_lm.tier3_trigger` when the live
    /// session is still composing `expectedInput`, and reads back the refreshed state atomically.
    public func triggerTier3IfComposing(expectedInput: String, nonce: UInt64) -> RimeState? {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired,
                !expectedInput.isEmpty,
                let api = rime_get_api(),
                let raw = api.pointee.get_input(session)
            else { return nil }
            guard String(cString: raw) == expectedInput else { return nil }
            let token = String(nonce)
            "songyan_lm.tier3_trigger".withCString { propPtr in
                token.withCString { valPtr in
                    api.pointee.set_property(session, propPtr, valPtr)
                }
            }
            return snapshotOnQueue()
        }
    }

    // MARK: - SongyanIME (native C++20 two-stage decoder middleware)

    /// True when the linked RimeKit binary exports the `rb_ime_*` native middleware symbols.
    public static var supportsNativeImeMiddleware: Bool { true }

    /// Lock-free atomic read of the active session's native IME generation. Safe to call on the
    /// main thread without waiting for `queue`.
    public func nativeImeCurrentGeneration() -> UInt64 {
        let sid = atomicSessionID.withLock { $0 }
        guard sid != 0 else { return 0 }
        return rb_ime_current_generation(sid)
    }

    /// Lock-free atomic generation bump callable directly on the main thread on keydown to abort
    /// any in-flight Stage 2 neural rescoring immediately.
    @discardableResult
    public func bumpNativeImeGenerationHint() -> UInt64 {
        let sid = atomicSessionID.withLock { $0 }
        guard sid != 0 else { return 0 }
        return rb_ime_bump_generation_hint(sid)
    }

    /// Binds (or rebinds) the native `songyan_ime` middleware to the live Rime session.
    /// Returns `false` (fail closed to librime) on non-Songyan schemas.
    @discardableResult
    public func bindNativeImeSession(isT9Layout: Bool) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return false }
            return rb_ime_bind_session(session, isT9Layout ? 1 : 0) != 0
        }
    }

    /// Refreshes live Rime context options (OpenCC script, emoji, csw, typo, date, privacy)
    /// inside the bound `songyan_ime` instance without clearing the active composition.
    @discardableResult
    public func nativeImeRefreshOptions() -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return false }
            return rb_ime_refresh_options(session) != 0
        }
    }

    public func isNativeImeActive() -> Bool {
        queue.sync {
            guard engine != nil, session != 0 else { return false }
            return rb_ime_is_active(session) != 0
        }
    }

    @discardableResult
    public func nativeImeProcessKey(_ asciiByte: UInt8, dx: Float = 0, dy: Float = 0) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return false }
            return rb_ime_process_key(session, CChar(bitPattern: asciiByte), dx, dy) != 0
        }
    }

    @discardableResult
    public func nativeImeBackspace() -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return false }
            return rb_ime_backspace(session) != 0
        }
    }

    public func nativeImeClear() {
        queue.sync {
            guard engine != nil, session != 0 else { return }
            rb_ime_clear(session)
        }
    }

    @discardableResult
    public func nativeImeMoveCursor(_ pos: Int) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired, pos >= 0 else { return false }
            return rb_ime_move_cursor(session, pos) != 0
        }
    }

    @discardableResult
    public func nativeImeLockSyllable(_ spelling: String, spanStart: Int, spanEnd: Int) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired,
                spanStart >= 0, spanEnd >= spanStart, spanEnd <= Int(UInt16.max)
            else { return false }
            return spelling.withCString { cStr in
                rb_ime_lock_syllable(session, cStr, UInt16(spanStart), UInt16(spanEnd)) != 0
            }
        }
    }

    @discardableResult
    public func nativeImeUnlockLast() -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return false }
            return rb_ime_unlock_last(session) != 0
        }
    }

    // Resolve the visible choice and act on it in the same queue turn. Cancelling
    // delivery of a rescore does not undo a sort the decoder has already finished.
    private func nativeImeIndexOnQueue(
        _ index: Int, displayed: NativeImeSnapshot?, pageOffset: Int
    ) -> Int? {
        guard let displayed, !displayed.lmRescored,
            displayed.candidates.indices.contains(index - pageOffset)
        else { return index }
        guard let page = nativeImePageOnQueue(offset: pageOffset, limit: displayed.candidates.count),
            page.generation == displayed.generation
        else { return nil }
        guard page.lmRescored else { return index }
        let choice = displayed.candidates[index - pageOffset]
        if let local = page.index(of: choice) { return pageOffset + local }
        // New full matches can push the last visible prefix onto the next page.
        guard page.totalLoaded > page.candidates.count else { return nil }
        return nativeImePageOnQueue(offset: 0, limit: page.totalLoaded)?.index(of: choice)
    }

    @discardableResult
    public func nativeImeSelectCandidate(
        at index: Int, displayed: NativeImeSnapshot? = nil, pageOffset: Int = 0
    ) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired, index >= 0,
                let target = nativeImeIndexOnQueue(index, displayed: displayed, pageOffset: pageOffset)
            else { return false }
            return rb_ime_select_candidate(session, target) != 0
        }
    }

    @discardableResult
    public func nativeImeDeleteCandidate(
        at index: Int, displayed: NativeImeSnapshot? = nil, pageOffset: Int = 0
    ) -> Bool {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired, index >= 0,
                let target = nativeImeIndexOnQueue(index, displayed: displayed, pageOffset: pageOffset)
            else { return false }
            return rb_ime_delete_candidate(session, target) != 0
        }
    }

    public func nativeImeSetContextLeft(_ contextLeft: String) {
        queue.sync {
            guard engine != nil, session != 0 else { return }
            Self.setNativeContextOnQueue(contextLeft, session: session)
        }
    }

    private static func setNativeContextOnQueue(_ text: String, session: UInt) {
        let suffix = String(text.suffix(96))
        suffix.withCString { rb_ime_set_context_left(session, $0) }
    }

    // A literal key can settle a pending batch synchronously. Enqueue field
    // changes on the same serial queue as the keys, without retaining the
    // engine on the queue used by its deinitializer.
    private func enqueueForSession(_ update: @escaping @Sendable (UInt) -> Void) {
        let target = atomicSessionID.withLock { $0 }
        guard target != 0 else { return }
        queue.async { [atomicSessionID] in
            guard atomicSessionID.withLock({ $0 }) == target else { return }
            update(target)
        }
    }

    public func enqueueNativeImeFieldUpdate(privacy: Bool? = nil, contextLeft: String? = nil) {
        enqueueForSession { target in
            if let privacy { rb_ime_set_privacy(target, privacy ? 1 : 0) }
            if let contextLeft { Self.setNativeContextOnQueue(contextLeft, session: target) }
        }
    }

    /// Stage 1: Fast lattice + lexicon + UserDB + CSW snapshot (zero neural LM wait).
    public func nativeImeSnapshotFast(offset: Int = 0, limit: Int = 24) -> NativeImeSnapshot? {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return nil }
            return nativeImePageOnQueue(offset: max(0, offset), limit: max(1, limit))
        }
    }

    private func nativeImePageOnQueue(offset: Int, limit: Int) -> NativeImeSnapshot? {
        var raw = rb_ime_snapshot()
        guard rb_ime_get_snapshot_fast(session, offset, limit, &raw) != 0 else { return nil }
        defer { rb_ime_snapshot_free(&raw) }
        return Self.convertNativeImeSnapshot(raw)
    }

    /// Stage 2: Generation-guarded neural LM rescore. Returns `nil` immediately if
    /// `expectedGeneration` has been superseded by a newer keystroke.
    public func nativeImeRescoreIfCurrent(
        expectedGeneration: UInt64,
        offset: Int = 0,
        limit: Int = 24
    ) -> NativeImeSnapshot? {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired else { return nil }
            var raw = rb_ime_snapshot()
            guard
                rb_ime_rescore_if_current(session, expectedGeneration, max(0, offset), max(1, limit), &raw) != 0
            else { return nil }
            defer { rb_ime_snapshot_free(&raw) }
            return Self.convertNativeImeSnapshot(raw)
        }
    }

    /// Resolves only this dictation excerpt. The engine owns candidate ordering.
    public func voiceChoicesJSON(_ text: String, start: Int, end: Int) -> Data? {
        queue.sync {
            guard engine != nil, session != 0, !snapshotRecoveryRequired,
                let lo = Int32(exactly: start), let hi = Int32(exactly: end),
                let json = rb_copy_ime_voice_choices_json(session, text, lo, hi, 8)
            else { return nil }
            return Data(bytesNoCopy: json, count: strlen(json), deallocator: .free)
        }
    }

    public func nativeImePredictNext(maxResults: Int = 8) -> [String] {
        queue.sync {
            guard engine != nil, session != 0, maxResults > 0 else { return [] }
            let capacity = 2048
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = buffer.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return rb_ime_predict_next(session, maxResults, base, capacity)
            }
            guard count > 0 else { return [] }
            let raw = buffer.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }
            return raw.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }
    }

    private static func convertNativeImeSnapshot(_ raw: rb_ime_snapshot) -> NativeImeSnapshot {
        var candidates: [NativeImeCandidate] = []
        if let ptr = raw.candidates, raw.candidate_count > 0 {
            candidates.reserveCapacity(raw.candidate_count)
            for i in 0..<raw.candidate_count {
                let c = ptr[i]
                candidates.append(
                    NativeImeCandidate(
                        text: c.text.map { String(cString: $0) } ?? "",
                        canonicalSyllables: c.canonical_syllables.map { String(cString: $0) } ?? "",
                        spanStart: Int(c.span_start),
                        spanEnd: Int(c.span_end),
                        score: c.score,
                        isSentence: c.is_sentence != 0,
                        isEnglish: c.is_english != 0,
                        isCodeSwitched: c.is_csw != 0,
                        isUserWord: c.is_user_word != 0,
                        isTypoRepaired: c.is_typo_repaired != 0
                    ))
            }
        }

        func convertRail(_ ptr: UnsafeMutablePointer<rb_ime_rail_item>?, count: Int) -> [NativeImeRailItem] {
            guard let ptr, count > 0 else { return [] }
            var items: [NativeImeRailItem] = []
            items.reserveCapacity(count)
            for i in 0..<count {
                let item = ptr[i]
                items.append(
                    NativeImeRailItem(
                        spelling: item.spelling.map { String(cString: $0) } ?? "",
                        syllableID: item.syllable_id,
                        spanStart: Int(item.span_start),
                        spanEnd: Int(item.span_end),
                        isExact: item.is_exact != 0,
                        isFuzzy: item.is_fuzzy != 0
                    ))
            }
            return items
        }

        return NativeImeSnapshot(
            generation: raw.generation,
            lmRescored: raw.lm_rescored != 0,
            preedit: raw.preedit.map { String(cString: $0) } ?? "",
            committedPrefix: raw.committed_prefix.map { String(cString: $0) } ?? "",
            rawInput: raw.raw_input.map { String(cString: $0) } ?? "",
            commitText: raw.commit_text.map { String(cString: $0) } ?? "",
            cursorPos: raw.cursor_pos,
            allowedPacksMask: raw.allowed_packs,
            hasMore: raw.has_more != 0,
            totalLoaded: raw.total_loaded,
            candidates: candidates,
            railLocked: convertRail(raw.rail_locked, count: raw.rail_locked_count),
            railOptions: convertRail(raw.rail_options, count: raw.rail_options_count)
        )
    }

    // MARK: - Private helpers (must run on `queue`)

    private func validatePrebuiltDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
            fm.fileExists(atPath: directory.appendingPathComponent("default.yaml").path)
        else {
            throw RimeEngineError.initializationFailed(
                "prebuilt build/default.yaml missing: \(directory.path); republish from the host App")
        }
        let schemas = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".schema.yaml") }
        guard !schemas.isEmpty else {
            throw RimeEngineError.initializationFailed("prebuilt directory has no compiled schemas: \(directory.path)")
        }
        // Only small YAML headers are read, never dictionary contents/userdb.
        // librime repeats its version marker on each compiled schema.
        for file in schemas {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let header = String(decoding: try handle.read(upToCount: 4096) ?? Data(), as: UTF8.self)
            guard header.contains("__build_info:"),
                header.range(of: #"(?m)^  rime_version: [\"']?1\.17\.0[\"']?\s*$"#, options: .regularExpression) != nil
            else {
                throw RimeEngineError.initializationFailed(
                    "prebuilt schema version mismatch (requires librime 1.17.0): \(file.lastPathComponent)")
            }
        }
    }
}

private func withOptionalCString<Result>(
    _ string: String?, _ body: (UnsafePointer<CChar>?) -> Result
) -> Result {
    guard let string else { return body(nil) }
    return string.withCString { body($0) }
}
