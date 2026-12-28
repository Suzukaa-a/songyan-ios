import Foundation
import KeyboardCore
import RimeBridge

#if DEBUG
    import OSLog
#endif

/// RimeBridge adapter: narrows the standalone `RimeBridge.RimeEngine` to the `KeyboardCore.EngineBackend`
/// protocol this app consumes.
///
/// Design notes:
///  - KeyboardCore does not depend on the bridge module; this file lives in Apps/SharedKeyboard and is
///    compiled only by the app and keyboard extension targets.
///  - Key mapping: a single character (a-z/2-9) → `RimeKey(character:)`; `\u{08}` → backspace,
///    `" "` → space, `"\n"` → return, `"Esc"` → Esc (librime key-code space, see RimeKey).
///  - librime `consumed=false` means the keyboard handles the key itself (space/return/ASCII on an empty
///    composition commits directly); the adapter returns the text to commit in `committed`, and the front
///    end inserts it into the document without committing twice.
///  - Candidates/paging: the engine returns 0-based in-page candidates and the page; `selectCandidate` may
///    commit immediately (returning RimeState.commitText), which the adapter passes through exactly once;
///    callers must not commit again.
///  - State is snapshotted after each action; `currentSnapshot()` only reads the latest snapshot and does
///    not query engine state, so an idle query cannot swallow a pending commit.
// Mutable state is guarded by `lock` / `hostSessionLock`; engine calls are serialized on EngineOpQueue.
/// Thread-safe FIFO buffer carrying normalized touch offsets `(dx, dy)` from UIKit keycaps to the
/// engine queue right before `processKey`/`feedKey`, avoiding any C/Swift ABI changes.
final class PendingTouchOffsets: @unchecked Sendable {
    static let shared = PendingTouchOffsets()
    private struct Entry {
        let seq: UInt64
        let letter: Character
        let dxPct: Int
        let dyPct: Int
        let uptime: TimeInterval
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextSeq: UInt64 = 0
    private var recordingEnabled = true

    static func setRecordingEnabled(_ enabled: Bool) {
        shared.setRecordingEnabledImpl(enabled)
    }

    static func clear() {
        shared.clearImpl()
    }

    static func record(letter: Character, dxPct: Int, dyPct: Int) {
        shared.recordImpl(letter: letter, dxPct: dxPct, dyPct: dyPct)
    }

    static func consumeNextProperty(for keyValue: String) -> String? {
        shared.consumeNextPropertyImpl(for: keyValue)
    }

    static func consumeNextOffset(for keyValue: String) -> (dx: Float, dy: Float) {
        shared.consumeNextOffsetImpl(for: keyValue)
    }

    private func setRecordingEnabledImpl(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        recordingEnabled = enabled
        if !enabled { entries.removeAll() }
    }

    private func clearImpl() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    private func recordImpl(letter: Character, dxPct: Int, dyPct: Int) {
        guard letter >= "a" && letter <= "z" else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard recordingEnabled else { return }
        nextSeq &+= 1
        if entries.count >= 32 { entries.removeFirst(entries.count - 16) }
        entries.append(Entry(seq: nextSeq, letter: letter, dxPct: dxPct, dyPct: dyPct, uptime: now))
    }

    private func consumeNextPropertyImpl(for keyValue: String) -> String? {
        guard keyValue.count == 1, let ch = keyValue.first, ch >= "a", ch <= "z" else { return nil }
        let cutoff = ProcessInfo.processInfo.systemUptime - 0.5
        lock.lock()
        defer { lock.unlock() }
        // Drop stale entries (e.g. English-mode taps or previous fields) before matching.
        while let first = entries.first, first.uptime < cutoff {
            entries.removeFirst()
        }
        var scanned = 0
        while !entries.isEmpty && scanned < 4 {
            let head = entries.removeFirst()
            scanned += 1
            if head.letter == ch {
                return "\(head.seq):\(head.letter):\(head.dxPct),\(head.dyPct)"
            }
        }
        return nil
    }

    private func consumeNextOffsetImpl(for keyValue: String) -> (dx: Float, dy: Float) {
        guard keyValue.count == 1, let ch = keyValue.first, ch >= "a", ch <= "z" else { return (0, 0) }
        let cutoff = ProcessInfo.processInfo.systemUptime - 0.5
        lock.lock()
        defer { lock.unlock() }
        while let first = entries.first, first.uptime < cutoff {
            entries.removeFirst()
        }
        var scanned = 0
        while !entries.isEmpty && scanned < 4 {
            let head = entries.removeFirst()
            scanned += 1
            if head.letter == ch {
                return (Float(head.dxPct) / 100.0, Float(head.dyPct) / 100.0)
            }
        }
        return (0, 0)
    }
}

public final class RimeBackend: EngineBackend, Tier3OnDemandTriggering, @unchecked Sendable {

    public let kind: EngineBackendKind = .rime

    public let sharedDirectory: URL
    public let userDirectory: URL
    /// Read-only compiled resource directory (non-nil = prebuilt start: skip deployment; missing resources or
    /// a version mismatch fail the start outright, never falling back to a full deploy). Learning data is still
    /// written to `userDirectory`.
    public let prebuiltDirectory: URL?

    /// One short-held lock for all mutable state except the host session below.
    private let lock = NSLock()
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
    /// Held across userdb resume/suspend so a queued resume is ordered against the
    /// synchronous host-loss close; kept apart so UI reads of state never wait on it.
    private let hostSessionLock = NSLock()
    private func hostLocked<T>(_ body: () -> T) -> T {
        hostSessionLock.lock()
        defer { hostSessionLock.unlock() }
        return body()
    }
    /// Set by `shutdown()`: late writers must not repopulate a closed backend.
    private var isShutDown = false
    private func update(_ body: () -> Void) { locked { if !isShutDown { body() } } }

    private var storedEngineVersion = "-"
    private var storedLastErrorText: String?
    /// librime version (valid after a successful start).
    public private(set) var engineVersion: String {
        get { locked { storedEngineVersion } }
        set { update { storedEngineVersion = newValue } }
    }
    /// Most recent error text (for UI/self-check display).
    public private(set) var lastErrorText: String? {
        get { locked { storedLastErrorText } }
        set { update { storedLastErrorText = newValue } }
    }
    private var storedInputUnavailableReason: String?
    public private(set) var inputUnavailableReason: String? {
        get {
            locked { storedInputUnavailableReason }
                ?? (rime?.requiresSnapshotRecovery == true
                    ? RimeEngineError.snapshotUnavailable.localizedDescription : nil)
        }
        set { locked { storedInputUnavailableReason = newValue } }
    }

    private var storedRime: RimeEngine?
    private var rime: RimeEngine? {
        get { locked { storedRime } }
        set { locked { storedRime = newValue } }
    }
    private var hostAppearanceToken: UUID?
    private var hostSessionReady = true
    private var hostSessionSuspended = false
    private var pendingHostRestoreState: RimeState?
    public var hostInputIsReady: Bool { hostLocked { hostSessionReady } }
    private var storedEnabledSchemas: [KeyboardSchemaDescriptor] = []
    private var enabledSchemas: [KeyboardSchemaDescriptor] {
        get { locked { storedEnabledSchemas } }
        set { update { storedEnabledSchemas = newValue } }
    }
    private let allowedSchemaIDs: Set<String>?
    private var storedLastState: RimeState = .empty
    private var storedActiveSchema = ""
    private var storedNeuralModelLoaded = false
    private var storedTier3OnDemandActive = false
    private var storedNeuralEnabled = true
    private var storedUseNativeImeMiddleware = true
    private var storedNativeImeBound = false
    private var storedNativeImeIsT9 = false
    private var storedNativePageIndex = 0
    private var storedNativeOptionsDirty = false
    private var storedLastNativeSnapshot: NativeImeSnapshot?
    private var storedNativePredictions: [String] = []
    private var storedNativeContextLeft = ""
    private var storedNativePrivacyGuard = false
    private var storedNativePredictionEnabled = true
    private static let maxNativeContextCharacters = 64
    private static let nativeImePageSize = 24
    private static let stage2DebounceIdleMs = 110
    // Let the rescore reach the bar before a quick Space. New keys still
    // cancel queued and in-flight work, and single-key lookups can wait.
    private static let stage2DebounceBurstMs = 50
    private static let stage2DebounceInteractiveMs = 30
    private static let stage2BurstWindowSeconds: TimeInterval = 0.38
    private enum Stage2SettleKind {
        case typing
        case interactive
    }
    private let nativeImeScheduler = NativeImeTwoStageScheduler()
    private var storedPendingStage2Work: DispatchWorkItem?
    private var storedIdleRequest: UInt64 = 0
    private var storedOnNativePrediction: (@MainActor @Sendable () -> Void)?
    private var storedLastStage1KeystrokeUptime: TimeInterval = 0
    private var storedOnNativeImeRescored: (@MainActor @Sendable (NativeImeSnapshot) -> Void)?
    private var storedInBatchRemaining = 0
    private var storedTrailingPendingKeys = 0
    private var storedOptionDescriptors: [EngineOptionDescriptor] = []
    private var optionDescriptorCache: [String: [EngineOptionDescriptor]] = [:]
    private var sourceSchemaIDs: [String: String] = [:]
    /// `speller/alphabet` of each generated adapter. A host-added keyboard's adapter
    /// lives only in build/, never in schema_list, so `availableSchemas` lacks it.
    private var adapterAlphabets: [String: String] = [:]
    private var lastState: RimeState {
        get { locked { storedLastState } }
        set { publishState(newValue) }
    }
    private func publishState(_ state: RimeState) {
        update {
            storedLastState = state
            if !state.schemaID.isEmpty, state.schemaID != storedActiveSchema {
                storedActiveSchema = state.schemaID
                storedOptionDescriptors = optionDescriptorCache[state.schemaID] ?? []
            }
        }
    }
    private var activeSchema: String { locked { storedActiveSchema } }
    private let resourceID: String
    private let optionPreferences: OptionPreferenceCache?
    private var persistenceErrors: [OptionPreferenceKey: Error] = [:]
    public var optionPersistenceError: Error? { locked { persistenceErrors.values.first } }
    /// Delivered on the main actor after each option save finishes.
    public var onOptionPersistenceCompleted: (@MainActor (Error?) -> Void)?
    private let runtimeGrammarReceiptContext: GrammarRuntimeReceiptStore.Context?
    /// False while the shared container is read-only (a keyboard without Full Access):
    /// option choices then stay in memory and no receipt is written.
    private let sharedWritesAllowed: @Sendable () -> Bool
    private var optionDescriptors: [EngineOptionDescriptor] { locked { storedOptionDescriptors } }
    private func sourceSchemaID(_ id: String) -> String {
        locked { sourceSchemaIDs[id] ?? id }
    }
    private func cachedOptionDescriptors(for schemaID: String) -> [EngineOptionDescriptor] {
        locked { optionDescriptorCache[schemaID] ?? [] }
    }

    public init(
        sharedDirectory: URL, userDirectory: URL, prebuiltDirectory: URL? = nil,
        resourceID: String = "", optionStore: OptionStore? = nil,
        allowedSchemaIDs: Set<String>? = nil,
        runtimeGrammarReceiptContext: GrammarRuntimeReceiptStore.Context? = nil,
        sharedWritesAllowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.allowedSchemaIDs = allowedSchemaIDs
        self.sharedDirectory = sharedDirectory
        self.userDirectory = userDirectory
        self.prebuiltDirectory = prebuiltDirectory
        self.resourceID = resourceID
        self.optionPreferences = optionStore.map {
            OptionPreferenceCache(store: $0, persists: $0.persists(sharedWritesAllowed: sharedWritesAllowed))
        }
        self.runtimeGrammarReceiptContext = runtimeGrammarReceiptContext
        self.sharedWritesAllowed = sharedWritesAllowed
    }

    public func startIfNeeded() throws {
        guard rime == nil else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: sharedDirectory.path) else {
            throw EngineBackendError.setupFailed(String(localized: "方案资源目录不存在：\(sharedDirectory.path)"))
        }
        // Missing prebuilt resources fail explicitly here (the engine-side check would also catch it; failing early
        // gives a clearer error), never silently degrading to a full deploy.
        if let prebuilt = prebuiltDirectory {
            guard fm.fileExists(atPath: prebuilt.appendingPathComponent("default.yaml").path) else {
                throw EngineBackendError.setupFailed(
                    String(localized: "缺少已编译的方案资源：\(prebuilt.path)，请打开「松烟」App 重新构建方案"))
            }
        }
        do {
            try fm.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        } catch {
            throw EngineBackendError.setupFailed(String(localized: "无法创建用户词库存储目录：\(String(describing: error))"))
        }

        let engine = RimeEngine(
            configuration: .init(
                sharedDirectory: sharedDirectory,
                userDirectory: userDirectory,
                appName: "rime.songyan",
                prebuiltDirectory: prebuiltDirectory
            ))
        locked { isShutDown = false }
        do {
            try engine.start()
        } catch {
            lastErrorText = "\(error)"
            throw EngineBackendError.setupFailed("\(error)")
        }
        let directory = prebuiltDirectory ?? userDirectory.appendingPathComponent("build")
        let adapters = KeyboardResourceSet.readEncodingAdapters(build: directory)
        let mapping = Dictionary(
            adapters.map { ($0.schemaID, $0.sourceSchemaID) }, uniquingKeysWith: { first, _ in first })
        let alphabets = Dictionary(
            adapters.map { ($0.schemaID, engine.schemaValue($0.schemaID, key: "speller/alphabet") ?? "") },
            uniquingKeysWith: { first, _ in first })
        let schemas = engine.schemas().filter { (try? engine.validateSchemaPrerequisites(schemaID: $0.id)) != nil }
            .map {
                KeyboardSchemaDescriptor(
                    id: $0.id, name: $0.name,
                    alphabet: engine.schemaValue($0.id, key: "speller/alphabet") ?? "")
            }
        let state: RimeState
        do { state = try Self.verifiedState(from: engine) } catch {
            engine.shutdown()
            throw error
        }
        let descriptorIDs = Set(schemas.map(\.id)).union(adapters.map(\.schemaID)).union([state.schemaID])
        var descriptors: [String: [EngineOptionDescriptor]] = [:]
        if !resourceID.isEmpty {
            // Adapters share their source schema's file; parse each file once.
            var bySource: [String: [EngineOptionDescriptor]] = [:]
            for id in descriptorIDs where !id.isEmpty {
                let source = mapping[id] ?? id
                if let read = bySource[source] {
                    descriptors[id] = read
                    continue
                }
                let read = SchemaOptionCapabilities.read(
                    resourceID: resourceID, schemaID: source,
                    compiledDirectory: directory, sharedDirectory: sharedDirectory)
                bySource[source] = read
                descriptors[id] = read
            }
        }
        optionPreferences?.preload(descriptors.values.flatMap { $0 })
        locked {
            sourceSchemaIDs = mapping
            adapterAlphabets = alphabets
            optionDescriptorCache = descriptors
            storedActiveSchema = ""
            storedOptionDescriptors = []
            storedLastState = .empty
        }
        rime = engine
        syncNeuralModel(on: engine)
        // A composition display request may have been installed by `InputSession` before start; install it here too.
        engine.spellingDemand = spellingDemand
        enabledSchemas = schemas
        engineVersion = engine.engineVersion
        lastState = state
        _ = bindNativeImeMiddleware(isT9Layout: Self.isT9SchemaID(state.schemaID))
        hostLocked {
            hostSessionSuspended = false
            pendingHostRestoreState = nil
            hostSessionReady = true
        }
    }

    /// Claim the host before scheduling a resume, invalidating older controllers.
    public func beginHostAppearance() -> UUID {
        hostLocked {
            let token = UUID()
            hostAppearanceToken = token
            hostSessionReady = !hostSessionSuspended && pendingHostRestoreState == nil
            return token
        }
    }

    private func acceptHostResume(_ token: UUID, state: RimeState?) -> Bool {
        hostLocked {
            guard hostAppearanceToken == token else { return false }
            if state != nil { pendingHostRestoreState = nil }
            hostSessionReady = state != nil || !hostSessionSuspended
            return true
        }
    }

    /// EngineOpQueue orders this against boot/shutdown. The lock also orders it
    /// against the synchronous host-loss close, including a queued stale request.
    @MainActor
    @discardableResult
    public func resumeSessionForHostAppearance(token: UUID) async -> Bool {
        do {
            let descriptors = locked { optionDescriptorCache.values.flatMap { $0 } }
            if let refresh = optionPreferences?.beginRefresh(descriptors) { try await refresh.value }
            let state: RimeState? = try await EngineOpQueue.async { [self] in
                hostSessionLock.lock()
                defer { hostSessionLock.unlock() }
                guard hostAppearanceToken == token else { return nil }
                guard let rime else { return nil }
                if pendingHostRestoreState == nil {
                    guard hostSessionSuspended else { return nil }
                    guard try rime.resumeSession() else {
                        if rime.isRunning { hostSessionSuspended = false }
                        return nil
                    }
                    hostSessionSuspended = false
                }
                // Recreating the Rime session destroys the old decoder binding.
                // A synchronous first key must not reach an unbound session.
                if optionPreferences != nil { restoreCachedOptions(on: rime) }
                let state = try Self.verifiedState(from: rime)
                #if SONGYAN_TEST_FAILPOINTS
                    if let gate = holdAfterResumeForTesting { EngineOpQueue.enqueue { gate.wait() } }
                #endif
                _ = bindNativeImeMiddleware(isT9Layout: Self.isT9SchemaID(state.schemaID))
                pendingHostRestoreState = state
                return state
            }
            guard acceptHostResume(token, state: state) else { return false }
            if let state {
                lastState = state
                inputUnavailableReason = nil
                if optionPreferences == nil { lastErrorText = nil }
                return true
            }
            // A live session may still need the host's latest option values.
            guard optionPreferences != nil, let engine = rime, hostInputIsReady else { return false }
            restoreCachedOptions(on: engine)
            lastState = try Self.verifiedState(from: engine)
            return true
        } catch {
            guard acceptHostResume(token, state: nil) else { return false }
            let reason = String(localized: "用户词库恢复失败：\(String(describing: error))")
            inputUnavailableReason = reason
            lastErrorText = reason
            lastState = .empty
            return false
        }
    }

    /// The userdb LOCK must be released before the disappear callback returns.
    /// An unawaited async suspend would leave it held across iOS suspension.
    @discardableResult
    public func suspendSessionForHostDisappearance() -> Bool {
        hostSessionLock.lock()
        defer { hostSessionLock.unlock() }
        hostAppearanceToken = nil
        hostSessionReady = false
        let suspended = rime?.suspendSession() ?? false
        hostSessionSuspended = hostSessionSuspended || suspended
        pendingHostRestoreState = nil
        lastState = .empty
        return suspended
    }

    // MARK: EngineBackend

    public func setup(sharedDirectory: URL, userDirectory: URL) throws {
        try startIfNeeded()
    }

    public func selectSchema(_ schemaID: String) throws {
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        try requireEnabled(schemaID)
        let previousSchema = engine.currentSchemaID
        let previousOptions = optionDescriptors.map { ($0.name, engine.option($0.name)) }
        do {
            // Dependency closure, registry components and grammar prerequisites, then select and confirm the
            // live grammar instance. It can fail before or after the select, so both paths restore the previous schema.
            try engine.validateSchemaForActivation(schemaID: schemaID)
        } catch {
            var detail = error.localizedDescription
            do {
                guard let previousSchema else {
                    throw EngineBackendError.operationFailed(String(localized: "没有可恢复的上一方案"))
                }
                // A select Bool alone does not establish a live grammar instance.
                try engine.validateSchemaForActivation(schemaID: previousSchema)
                recordRuntimeGrammarReceipt(engine: engine, schemaID: previousSchema)
                for (name, value) in previousOptions {
                    engine.setOption(name, value: value)
                }
                inputUnavailableReason = nil
            } catch {
                let currentSchema = engine.currentSchemaID ?? String(localized: "未知")
                detail += String(
                    localized: "；恢复上一输入方案失败：\(error.localizedDescription)；当前输入方案为 \(currentSchema)，输入功能已停用，请重试以恢复输入")
                inputUnavailableReason = detail
            }
            lastState = engine.state()
            lastErrorText = detail
            throw EngineBackendError.operationFailed(detail)
        }
        inputUnavailableReason = nil
        update { storedActiveSchema = schemaID }
        syncNeuralModel(on: engine)
        recordRuntimeGrammarReceipt(engine: engine, schemaID: schemaID)
        let descriptors = cachedOptionDescriptors(for: schemaID)
        update { storedOptionDescriptors = descriptors }
        // Restoration errors are reported without pretending the schema selection failed.
        // The controller exposes this message while keeping the real active schema.
        restoreCachedOptions(on: engine)
        lastState = try Self.verifiedState(from: engine)
        _ = bindNativeImeMiddleware(isT9Layout: Self.isT9SchemaID(schemaID))
    }

    private func applyChoice(_ descriptor: EngineOptionDescriptor, on engine: RimeEngine) {
        // Match librime key_binder radio_select_option, including schema order.
        for name in descriptor.choiceGroup {
            let selected = name == descriptor.name
            if engine.option(name) != selected { engine.setOption(name, value: selected) }
        }
    }

    private func restoreCachedOptions(on engine: RimeEngine) {
        lastErrorText = nil
        do {
            for descriptor in optionDescriptors {
                if let value = try optionPreferences?.value(for: descriptor) {
                    if descriptor.choiceGroup.isEmpty {
                        engine.setOption(descriptor.name, value: value)
                    } else if value {
                        applyChoice(descriptor, on: engine)
                    }
                }
            }
        } catch { lastErrorText = String(localized: "选项恢复失败：\(String(describing: error))") }
    }

    private func recordRuntimeGrammarReceipt(engine: RimeEngine, schemaID: String) {
        guard let context = runtimeGrammarReceiptContext, sharedWritesAllowed() else { return }
        // Activation already rejected a configured-but-unloaded model. Re-read the exact live
        // association to obtain its language; a receipt write is diagnostic and must not make a
        // working keyboard fail if the App Group becomes unavailable after startup.
        let language: String?
        do { language = try engine.loadedGrammarLanguage(schemaID: schemaID) } catch { return }
        let sourceID = sourceSchemaID(schemaID)
        _ = OptionPersistenceIO.enqueue {
            try? GrammarRuntimeReceiptStore.record(
                context: context,
                sourceSchemaID: sourceID, runtimeSchemaID: schemaID,
                loadedLanguage: language)
        }
    }

    private func requireEnabled(_ schemaID: String) throws {
        let sourceID = sourceSchemaID(schemaID)
        guard enabledSchemas.contains(where: { $0.id == sourceID }),
            allowedSchemaIDs?.contains(sourceID) != false
        else {
            throw EngineBackendError.unsupportedSchema(String(localized: "输入方案 \(schemaID) 不在当前已启用的列表中，已保留当前输入。"))
        }
    }

    /// Read-only pre-check for menus; selecting does its own check once.
    public func validateSchema(_ schemaID: String) throws {
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        try requireEnabled(schemaID)
        try engine.validateSchemaPrerequisites(schemaID: schemaID)
    }

    public var availableSchemas: [KeyboardSchemaDescriptor] {
        rime == nil ? [] : enabledSchemas
    }

    /// The running schema's `speller/alphabet`, generated adapters included; read at start.
    public func spellerAlphabet(schemaID: String) -> String? {
        guard rime != nil else { return nil }
        return locked { adapterAlphabets[schemaID] } ?? enabledSchemas.first { $0.id == schemaID }?.alphabet
    }

    public func optionStates() throws -> [EngineOptionState] {
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        var seen = Set<[String]>()
        for descriptor in optionDescriptors
        where !descriptor.choiceGroup.isEmpty && seen.insert(descriptor.choiceGroup).inserted {
            let selected = descriptor.choiceGroup.first(where: { engine.option($0) }) ?? descriptor.choiceGroup[0]
            if let choice = optionDescriptors.first(where: { $0.name == selected }) { applyChoice(choice, on: engine) }
        }
        return optionDescriptors.map { .init(descriptor: $0, value: engine.option($0.name)) }
    }

    public func setOption(_ name: String, value: Bool) throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        guard let descriptor = optionDescriptors.first(where: { $0.name == name }) else {
            throw EngineBackendError.operationFailed(String(localized: "当前输入方案不支持选项 \(name)"))
        }
        if descriptor.choiceGroup.isEmpty {
            engine.setOption(name, value: value)
        } else {
            guard value else { throw EngineBackendError.operationFailed(String(localized: "请选择一种字形")) }
            applyChoice(descriptor, on: engine)
        }
        // librime's option notification refreshes the context without synthetic keys.
        lastState = try Self.verifiedState(from: engine)
        if isNativeImeMiddlewareActive {
            if name == "ascii_mode", value {
                nativeImeClear()
                update {
                    storedLastNativeSnapshot = nil
                    storedNativePredictions = []
                    storedNativePageIndex = 0
                    storedNativeOptionsDirty = false
                }
            } else if ["zht", "zh_tw", "zh_hk", "simplification", "traditionalization", "emoji"].contains(name) {
                if engine.nativeImeRefreshOptions() {
                    update { storedNativeOptionsDirty = false }
                    let (composing, pageIndex) = locked {
                        (storedLastNativeSnapshot?.isComposing == true, storedNativePageIndex)
                    }
                    if composing,
                        let snap = engine.nativeImeSnapshotFast(
                            offset: pageIndex * Self.nativeImePageSize, limit: Self.nativeImePageSize),
                        let published = publishNativeStage1(
                            snap, limit: Self.nativeImePageSize, settleKind: .interactive)
                    {
                        update { storedLastNativeSnapshot = published.isComposing ? published : nil }
                    }
                } else {
                    let composing = locked { storedLastNativeSnapshot?.isComposing == true }
                    if composing {
                        update { storedNativeOptionsDirty = true }
                    } else {
                        _ = bindNativeImeMiddleware(isT9Layout: locked { storedNativeImeIsT9 })
                    }
                }
            }
        }
        guard let optionPreferences else {
            throw EngineBackendError.operationFailed(String(localized: "选项已生效，但未设置存储目录，无法保存"))
        }
        let key = OptionPreferenceKey(descriptor)
        let saving = optionPreferences.beginSave(value, for: descriptor)
        locked { persistenceErrors[key] = nil }
        Task { @MainActor [weak self] in
            guard let outcome = try? await saving.value, outcome.isCurrent, let self,
                !self.locked({ self.isShutDown })
            else { return }
            let error: Error?
            if case .failure(let failure) = outcome.result { error = failure } else { error = nil }
            self.locked { self.persistenceErrors[key] = error }
            self.lastErrorText = error.map { String(localized: "选项已生效，但保存失败：\($0.localizedDescription)") }
            self.onOptionPersistenceCompleted?(error)
        }
        lastErrorText = nil
        return currentSnapshot()
    }

    public func processKey(_ keyValue: String) throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            return processNativeSingleKey(keyValue, on: engine)
        }
        guard let key = Self.rimeKey(for: keyValue) else {
            return currentSnapshot()
        }
        // Post-commit prediction is not a composition: every key first closes it, then
        // runs with idle semantics (space inserts a space, digits never pick a word).
        if Self.isPrediction(lastState), keyValue != "Esc" {
            try dismissPredictionOnEngine(engine)
        }
        let result: RimeActionResult
        do {
            if movesCaretDirectly(keyValue) {
                let feed = try engine.feedCaretMove(by: keyValue == "Left" ? -1 : 1)
                result = RimeActionResult(consumed: feed.consumed, state: try engine.actionState())
            } else {
                if let touchProp = PendingTouchOffsets.consumeNextProperty(for: keyValue) {
                    engine.setProperty("songyan_lm.touch", value: touchProp)
                }
                result = try engine.processKey(key)
            }
        } catch {
            lastErrorText = error.localizedDescription
            throw error
        }
        try requireAvailableInput()
        let state = keyValue == " " ? try commitFullyConfirmedZhuyin(result.state, on: engine) : result.state
        publishState(state)

        var snap = Self.snapshot(from: state)
        applyDisplay(&snap, from: state)
        if !state.commitText.isEmpty {
            // A capital the speller refused: the editor confirmed the composition and handed
            // the letter back, so it is typed right after what was confirmed.
            if !result.consumed && !state.isComposing, Self.isCapital(keyValue) {
                snap.committed += keyValue
            }
            return snap  // the commit is already in the commit text, exactly once
        }
        // librime did not consume the key: the keyboard handles it.
        if !result.consumed && !state.isComposing {
            if let literal = Self.literalForUnconsumed(keyValue) {
                snap.committed = literal
            }
        }
        return snap
    }

    // The UI and the engine queue update different parts of the same hint.
    // Publish the atomic store under the lock so an older nonzero value can
    // never overtake the last key's zero. Only the live owner may publish.
    private func publishPendingKeysLocked() {
        guard storedRime != nil else { return }
        RimeEngine.setNeuralPendingKeys(storedInBatchRemaining + storedTrailingPendingKeys)
    }

    public func setPendingKeyCount(_ count: Int) {
        update {
            storedTrailingPendingKeys = max(0, count)
            publishPendingKeysLocked()
        }
    }

    private func setRemainingInBatch(_ count: Int) {
        update {
            storedInBatchRemaining = count
            publishPendingKeysLocked()
        }
    }

    /// Only the final key needs a full snapshot. Consume commits on each
    /// keystroke so literals and converted text keep their original order.
    public func processKeys(_ keys: [String], gate: any EngineKeyGate) -> EngineKeyBatch {
        if shouldRouteToNativeIme() {
            return processNativeKeysBatch(keys, gate: gate)
        }
        var batch = EngineKeyBatch()
        var committed = ""
        var committedBeforeLastKey = ""
        var predicting: Bool?
        var fed = false
        defer { setRemainingInBatch(0) }
        for (index, keyValue) in keys.enumerated() {
            do {
                let remainingInBatch = keys.count - 1 - index
                let admitted = try gate.admit {
                    setRemainingInBatch(remainingInBatch)
                    committedBeforeLastKey = committed
                    try requireAvailableInput()
                    guard let engine = rime else { throw EngineBackendError.engineNotStarted }
                    guard let key = Self.rimeKey(for: keyValue) else { return }
                    if predicting ?? Self.isPrediction(lastState), keyValue != "Esc" {
                        try closePrediction(on: engine)
                    }
                    let result: RimeKeyFeed
                    do {
                        if movesCaretDirectly(keyValue) {
                            result = try engine.feedCaretMove(by: keyValue == "Left" ? -1 : 1)
                        } else {
                            if let touchProp = PendingTouchOffsets.consumeNextProperty(for: keyValue) {
                                engine.setProperty("songyan_lm.touch", value: touchProp)
                            }
                            result = try engine.feedKey(key)
                        }
                    } catch {
                        lastErrorText = error.localizedDescription
                        throw error
                    }
                    fed = true
                    try requireAvailableInput()
                    predicting = result.isComposing && !result.hasInput
                    if !result.commitText.isEmpty {
                        committed += result.commitText
                    } else if !result.consumed && !result.isComposing, let literal = Self.literalForUnconsumed(keyValue)
                    {
                        committed += literal
                    }
                }
                guard admitted else { break }
                batch.processed += 1
            } catch {
                batch.error = error
                break
            }
        }
        guard batch.processed > 0 else { return batch }
        gate.settle {
            // After a failure no state was read past the last one published.
            var snap = currentSnapshot()
            if batch.error == nil, fed, let engine = rime {
                do {
                    let state = try engine.actionState()
                    publishState(state)
                    snap = Self.snapshot(from: state)
                    applyDisplay(&snap, from: state)
                } catch {
                    // As when the last key's own read fails: that key and its commit are not delivered.
                    lastErrorText = error.localizedDescription
                    batch.error = error
                    batch.processed -= 1
                    committed = committedBeforeLastKey
                }
            }
            snap.committed = committed + snap.committed
            batch.snapshot = batch.processed > 0 ? snap : nil
        }
        return batch
    }

    /// A caret move inside a composition sets the caret: librime's Left / Right keys jump by
    /// syllable and wrap round, so a space-bar drag bounced between the ends of the spelling. A
    /// kana composition keeps the keys: its input is romaji and its caret moves by kana.
    private func movesCaretDirectly(_ keyValue: String) -> Bool {
        guard keyValue == "Left" || keyValue == "Right" else { return false }
        let schemaID = lastState.schemaID
        return InputLayoutPolicy.family(schemaID: schemaID, alphabet: spellerAlphabet(schemaID: schemaID) ?? "")
            != .japanese
    }

    private func commitFullyConfirmedZhuyin(_ state: RimeState, on engine: RimeEngine) throws -> RimeState {
        guard state.commitText.isEmpty, !state.isAsciiMode,
            InputLayoutPolicy.family(
                schemaID: state.schemaID, alphabet: spellerAlphabet(schemaID: state.schemaID) ?? "") == .zhuyin,
            Self.snapshot(from: state).isFullyConfirmedComposition
        else { return state }
        // Another Space reopens a confirmed selection in fluency_editor.
        return try engine.commitComposition().state
    }

    public func selectCandidate(_ index: Int, matching text: String, absolute: Bool) throws -> EngineSnapshot? {
        // Native selection already binds the displayed word, span and reading.
        guard !shouldRouteToNativeIme(), isNeuralModelActive else {
            return try absolute ? selectCandidateAbsolute(index) : selectCandidate(index)
        }
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        guard let state = try engine.selectCandidate(index, matching: text, absolute: absolute) else { return nil }
        return try finishCandidateSelection(state, on: engine)
    }

    private func finishCandidateSelection(_ state: RimeState, on engine: RimeEngine) throws -> EngineSnapshot {
        let finalized = try commitFullyConfirmedZhuyin(state, on: engine)
        lastState = finalized
        var snap = Self.snapshot(from: finalized)
        applyDisplay(&snap, from: finalized)
        return snap
    }

    public func selectCandidate(_ index: Int) throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            let (isPrediction, pageIndex) = locked {
                (
                    storedLastNativeSnapshot?.isComposing != true && !storedNativePredictions.isEmpty,
                    storedNativePageIndex
                )
            }
            let absoluteIndex = isPrediction ? index : pageIndex * Self.nativeImePageSize + index
            guard let nativeSnap = selectNativeCandidate(at: absoluteIndex, on: engine) else {
                lastErrorText = String(localized: "选择候选字词失败（索引 \(index) 返回空）")
                throw EngineBackendError.operationFailed(String(localized: "选择候选字词失败（索引 \(index)）"))
            }
            return nativeSnap
        }
        guard let state = engine.selectCandidate(index) else {
            lastErrorText = String(localized: "选择候选字词失败（索引 \(index) 返回空）")
            throw EngineBackendError.operationFailed(String(localized: "选择候选字词失败（索引 \(index)）"))
        }
        return try finishCandidateSelection(state, on: engine)
    }

    /// Selects by cross-page absolute index (0-based, global). After the front end shows multi-page candidates
    /// continuously, it commits precisely through this: it goes straight to librime's `select_candidate`, is not
    /// limited to the current page, and never mistakes a concatenated index for an in-page one. No need to turn
    /// the page first.
    public func selectCandidateAbsolute(_ index: Int) throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            guard let nativeSnap = selectNativeCandidate(at: index, on: engine) else {
                lastErrorText = String(localized: "绝对索引选择候选字词失败（索引 \(index) 返回空）")
                throw EngineBackendError.operationFailed(String(localized: "绝对索引选择候选字词失败（索引 \(index)）"))
            }
            return nativeSnap
        }
        guard let state = engine.selectCandidateAbsolute(index) else {
            lastErrorText = String(localized: "绝对索引选择候选字词失败（索引 \(index) 返回空）")
            throw EngineBackendError.operationFailed(String(localized: "绝对索引选择候选字词失败（索引 \(index)）"))
        }
        return try finishCandidateSelection(state, on: engine)
    }

    /// The real engine supports read-only cross-page candidate fetch (the candidate-list iterator works by offset, without changing page/highlight).
    public var supportsReadOnlyBrowsing: Bool { true }

    /// Reads a range of candidates read-only (absolute index offset). The returned `Candidate.index` is the
    /// in-page ordinal (0-based), consistent with `selectCandidateAbsolute(pageIndex*pageSize + index)`.
    /// It does not modify `lastState`, produce a commit, or trigger marked.
    ///
    /// Errors and EOF are kept apart: an unavailable engine or a failed read → `throw` (retryable, never an
    /// empty page); a successful empty/short page = real EOF, a normal end.
    public func readCandidates(fromIndex: Int, count: Int) throws -> [Candidate] {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        guard fromIndex >= 0, count > 0 else {
            throw EngineBackendError.operationFailed(
                String(localized: "候选读取请求参数无效 fromIndex=\(fromIndex) count=\(count)"))
        }
        if shouldRouteToNativeIme(), locked({ storedLastNativeSnapshot?.isComposing == true }) {
            guard let page = engine.nativeImeSnapshotFast(offset: fromIndex, limit: count) else { return [] }
            return page.candidates.enumerated().map {
                Candidate(index: $0.offset, text: $0.element.text, comment: "")
            }
        }
        return try engine.readCandidatePage(fromIndex: fromIndex, count: count)
            .enumerated().map {
                Candidate(
                    index: $0.offset, text: $0.element.text,
                    comment: $0.element.comment ?? "",
                    selectKey: $0.element.selectKey, selectLabel: $0.element.selectLabel)
            }
    }

    public func wordCompletionSchemas(sourceSchemaID: String) throws -> [String] {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        return engine.wordCompletionSchemas(sourceSchemaID: sourceSchemaID)
    }

    public func releaseWordCompletions() { rime?.releaseWordCompletions() }

    public func wordCompletions(prefix: String, schemaID: String, limit: Int) throws -> [String]? {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        return engine.wordCompletions(prefix: prefix, schemaID: schemaID, limit: limit)
    }

    public func readCandidatesWithReadings(fromIndex: Int, count: Int) throws -> [ReadingCandidate]? {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            guard locked({ storedLastNativeSnapshot?.isComposing == true }), fromIndex >= 0, count > 0 else {
                return []
            }
            guard let page = engine.nativeImeSnapshotFast(offset: fromIndex, limit: count) else { return nil }
            return page.candidates.enumerated().map { offset, cand in
                let syllables = cand.canonicalSyllables.split(separator: " ").map(String.init)
                return ReadingCandidate(
                    index: fromIndex + offset,
                    text: cand.text,
                    readingPaths: syllables.isEmpty ? nil : [syllables],
                    readingsComplete: !syllables.isEmpty,
                    comment: "")
            }
        }
        return try engine.readCandidatePage(fromIndex: fromIndex, count: count, includeReadings: true)
            .enumerated().map {
                ReadingCandidate(
                    index: fromIndex + $0.offset, text: $0.element.text,
                    readingPaths: $0.element.readingPaths,
                    readingsComplete: $0.element.readingsComplete,
                    comment: $0.element.comment ?? "",
                    selectKey: $0.element.selectKey,
                    selectLabel: $0.element.selectLabel)
            }
    }

    public func verifiedHighlightedReading(
        absoluteIndex: Int, expectedText: String,
        physicalLayoutEligible: Bool
    ) throws -> String? {
        guard physicalLayoutEligible else { return nil }
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() { return nil }
        let reading = engine.verifiedHighlightedReading(
            absoluteIndex: absoluteIndex, expectedText: expectedText,
            physicalLayoutEligible: physicalLayoutEligible)
        #if DEBUG
            if reading == nil {
                engine.debugExplainReadingRefusal(absoluteIndex: absoluteIndex, expectedText: expectedText)
            }
        #endif
        return reading
    }

    public func nextPage() throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            let (lastNative, currentPage) = locked { (storedLastNativeSnapshot, storedNativePageIndex) }
            guard let lastNative, lastNative.isComposing, lastNative.hasMore else {
                return currentNativeEngineSnapshot()
            }
            let nextPageIndex = currentPage + 1
            guard
                let snap = engine.nativeImeSnapshotFast(
                    offset: nextPageIndex * Self.nativeImePageSize, limit: Self.nativeImePageSize),
                !snap.candidates.isEmpty
            else {
                return currentNativeEngineSnapshot()
            }
            update {
                storedNativePageIndex = nextPageIndex
                storedLastNativeSnapshot = snap
            }
            return currentNativeEngineSnapshot()
        }
        if let state = engine.pageForward() {
            lastState = state
            var snap = Self.snapshot(from: state)
            applyDisplay(&snap, from: state)
            return snap
        }
        try requireAvailableInput()
        return currentSnapshot()
    }

    public func previousPage() throws -> EngineSnapshot {
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            let (lastNative, currentPage) = locked { (storedLastNativeSnapshot, storedNativePageIndex) }
            guard let lastNative, lastNative.isComposing, currentPage > 0 else {
                return currentNativeEngineSnapshot()
            }
            let prevPageIndex = currentPage - 1
            guard
                let snap = engine.nativeImeSnapshotFast(
                    offset: prevPageIndex * Self.nativeImePageSize, limit: Self.nativeImePageSize),
                !snap.candidates.isEmpty
            else {
                return currentNativeEngineSnapshot()
            }
            update {
                storedNativePageIndex = prevPageIndex
                storedLastNativeSnapshot = snap
            }
            return currentNativeEngineSnapshot()
        }
        if let state = engine.pageBackward() {
            lastState = state
            var snap = Self.snapshot(from: state)
            applyDisplay(&snap, from: state)
            return snap
        }
        try requireAvailableInput()
        return currentSnapshot()
    }

    public func currentSnapshot() -> EngineSnapshot {
        if shouldRouteToNativeIme() {
            return currentNativeEngineSnapshot()
        }
        // commitText is a one-shot description: only the action snapshot that produced it (processKey/selectCandidate)
        // passes it up; any later state query must not carry that commit again (it would commit twice).
        let state = lastState
        var snap = Self.snapshot(from: state)
        applyDisplay(&snap, from: state)
        snap.committed = ""
        return snap
    }

    /// Dismisses post-commit prediction: Esc goes to the schema (librime-predict's predictor dismisses on Esc and
    /// does not immediately predict again); only if the schema does not handle it, falls back to an unconditional
    /// clear. Produces no commit.
    public func dismissPrediction() throws -> EngineSnapshot {
        cancelPendingStage2Work()
        try requireAvailableInput()
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            update { storedNativePredictions = [] }
            return currentNativeEngineSnapshot()
        }
        try dismissPredictionOnEngine(engine)
        var snapshot = currentSnapshot()
        snapshot.committed = ""
        return snapshot
    }

    private func dismissPredictionOnEngine(_ engine: RimeEngine) throws {
        guard Self.isPrediction(lastState) else { return }
        try closePrediction(on: engine)
    }

    private func closePrediction(on engine: RimeEngine) throws {
        var state = try engine.processKey(RimeKey(keycode: RimeKeyCode.keyEscape)).state
        if Self.isPrediction(state) { state = try engine.cancelComposition() }
        lastState = state
        guard !state.isComposing else {
            throw EngineBackendError.operationFailed(String(localized: "未能收起联想候选"))
        }
    }

    /// librime reports a composition whose input is empty only for placeholder
    /// segments such as librime-predict's post-commit prediction.
    static func isPrediction(_ state: RimeState) -> Bool {
        state.isComposing && state.input.isEmpty
    }

    /// Cancels the current composition (without committing). Public so self-checks/upper layers can clear at a safe point.
    public func clearComposition() {
        PendingTouchOffsets.clear()
        guard let engine = rime else { return }
        if isNativeImeMiddlewareActive {
            nativeImeClear()
            update {
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
                storedNativePageIndex = 0
            }
        }
        if !engine.requiresSnapshotRecovery && Self.isPrediction(lastState) {
            // Suggestions that will not close are not worth blocking input over: fall back to the
            // native clear below and only record why.
            do {
                try closePrediction(on: engine)
            } catch {
                lastErrorText = error.localizedDescription
            }
        }
        engine.clearComposition()
        lastState = engine.state()
    }

    /// `EngineBackend.cancelComposition()`: goes through librime's dedicated `clear_composition`,
    /// （`Session::ClearComposition` → `Context::AbortComposition` → `Context::Clear`），
    /// which clears typed composition without committing. Predictions are dismissed with Escape first,
    /// since a direct clear would let the predictor recreate them. Unlike a synthesized `Esc`, the clear API is not
    /// affected by schema editor semantics: librime `Editor::CancelComposition`, when a previous segment exists
    /// (remaining syllables keep composing after a partial commit), only rolls back that segment
    /// (`ClearPreviousSegment` in `context.cc`) and the composition survives.
    ///
    /// Must use the throwing `RimeEngine.cancelComposition()`: it performs the clear and the post-state read in
    /// one serial owner step, and throws whenever the session/api is unavailable or the read fails, never
    /// substituting `.empty` for success. `lastState` is updated only after a successful read; on a throw it
    /// keeps the last trusted state, and the returned snapshot has `committed` emptied so callers keep the
    /// "cancel never commits" guarantee.
    public func cancelComposition() throws -> EngineSnapshot {
        guard hostInputIsReady else { throw EngineBackendError.notReady }
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        if shouldRouteToNativeIme() {
            try requireAvailableInput()
            nativeImeClear()
            update {
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
                storedNativePageIndex = 0
            }
            lastErrorText = nil
            return currentNativeEngineSnapshot()
        }
        // Cancellation is the explicit recovery path; the unread-snapshot gate
        // must block ordinary input, not the action that drains its pending commit.
        if !engine.requiresSnapshotRecovery {
            try requireAvailableInput()
            // A direct clear lets the predictor recreate suggestions from commit history.
            if Self.isPrediction(lastState) { return try dismissPrediction() }
        }
        let state = try engine.cancelComposition()
        lastState = state
        lastErrorText = nil
        var snapshot = Self.snapshot(from: state)
        applyDisplay(&snapshot, from: state)
        snapshot.committed = ""
        return snapshot
    }

    public func setRawInput(_ input: String) throws -> EngineSnapshot? {
        guard hostInputIsReady else { throw EngineBackendError.notReady }
        guard let engine = rime else { throw EngineBackendError.engineNotStarted }
        try requireAvailableInput()
        if shouldRouteToNativeIme() {
            nativeImeClear()
            update {
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
                storedNativePageIndex = 0
            }
            guard !input.isEmpty else {
                lastErrorText = nil
                return currentNativeEngineSnapshot()
            }
            var fedAny = false
            for byte in input.utf8 where engine.nativeImeProcessKey(byte, dx: 0, dy: 0) {
                fedAny = true
            }
            guard fedAny else {
                lastErrorText = nil
                return currentNativeEngineSnapshot()
            }
            guard let rawSnap = engine.nativeImeSnapshotFast(offset: 0, limit: Self.nativeImePageSize) else {
                return nil
            }
            let published = publishNativeStage1(rawSnap, limit: Self.nativeImePageSize) ?? rawSnap
            lastErrorText = nil
            return finalizeNativeSnapshot(published, allowPrediction: false, on: engine)
        }
        if Self.isPrediction(lastState) {
            _ = try dismissPrediction()
        }
        guard let state = try engine.setRawInput(input) else { return nil }
        lastState = state
        lastErrorText = nil
        var snapshot = Self.snapshot(from: state)
        applyDisplay(&snapshot, from: state)
        return snapshot
    }

    #if SONGYAN_TEST_FAILPOINTS
        var holdAfterResumeForTesting: DispatchSemaphore?
        var onBindingForTesting: (@Sendable () -> Void)?

        /// Test-only bridge (macOS real-engine harness): force the next post-clear
        /// state read to fail. Never compiled into app targets.
        public func armCancelSnapshotFailureForTesting() {
            rime?.armCancelSnapshotFailureForTesting()
        }
        public func armSnapshotFailureForTesting() {
            rime?.armSnapshotFailureForTesting()
        }
    #endif

    public func shutdown() {
        hostLocked {
            hostAppearanceToken = nil
            hostSessionReady = false
            hostSessionSuspended = false
            pendingHostRestoreState = nil
        }
        let engine: RimeEngine? = locked {
            isShutDown = true
            storedEnabledSchemas = []
            storedLastState = .empty
            storedActiveSchema = ""
            storedNeuralModelLoaded = false
            storedTier3OnDemandActive = false
            storedNeuralEnabled = true
            storedNativeImeBound = false
            storedNativeImeIsT9 = false
            storedNativePageIndex = 0
            storedNativeOptionsDirty = false
            storedLastNativeSnapshot = nil
            storedNativePredictions = []
            storedNativePrivacyGuard = false
            storedPendingStage2Work?.cancel()
            storedPendingStage2Work = nil
            storedLastStage1KeystrokeUptime = 0
            storedOnNativeImeRescored = nil
            storedOnNativePrediction = nil
            storedInBatchRemaining = 0
            storedTrailingPendingKeys = 0
            publishPendingKeysLocked()
            storedOptionDescriptors = []
            optionDescriptorCache = [:]
            sourceSchemaIDs = [:]
            adapterAlphabets = [:]
            persistenceErrors = [:]
            storedEngineVersion = "-"
            storedLastErrorText = nil
            return storedRime
        }
        engine?.shutdown()
        nativeImeScheduler.resetForNewSession()
        locked {
            storedRime = nil
            storedInputUnavailableReason = nil
        }
    }

    private func requireAvailableInput() throws {
        guard hostInputIsReady else { throw EngineBackendError.notReady }
        if let inputUnavailableReason { throw EngineBackendError.operationFailed(inputUnavailableReason) }
    }

    /// state() can return an old observation after a failed native read. Never
    /// publish that fallback as the successful result of an action or activation.
    private static func verifiedState(from engine: RimeEngine) throws -> RimeState {
        let state = engine.state()
        guard !engine.requiresSnapshotRecovery else { throw RimeEngineError.snapshotUnavailable }
        return state
    }

    public var statusSummary: String {
        "RimeBridge(RimeEngine) librime=\(engineVersion) schema=\(activeSchema.isEmpty ? "?" : activeSchema) user=\(userDirectory.lastPathComponent)"
    }

    // MARK: - SongyanLM (.sylm) runtime sync

    /// True whenever a `.sylm` model is loaded and neural scoring is enabled (including Lite tier).
    public var isNeuralModelActive: Bool {
        locked { storedNeuralModelLoaded && storedNeuralEnabled }
    }

    /// True only when a `.sylm` model is loaded, neural scoring is enabled (not a password field),
    /// native middleware is not handling composition, and the active schema enables on-demand Tier-3.
    public var isTier3OnDemandActive: Bool {
        !isNativeImeMiddlewareActive && locked { storedTier3OnDemandActive && storedNeuralEnabled }
    }

    private func syncNeuralModel(on engine: RimeEngine) {
        // The process-wide filter survives a session and also serves typo
        // repair without a model. Restore this keyboard's policy in both cases.
        let current = locked {
            guard !isShutDown, storedRime === engine else { return false }
            publishPendingKeysLocked()
            PendingTouchOffsets.setRecordingEnabled(storedNeuralEnabled)
            engine.enqueueNeuralEnabled(storedNeuralEnabled)
            return true
        }
        guard current else { return }
        #if SONGYAN_TEST_FAILPOINTS
            onBindingForTesting?()
        #endif
        let dir = RimePaths.neuralModelsDirectory()
        let settings = SongyanLMRuntime.loadSettings(in: dir)
        engine.setNeuralPredictionEnabled(settings.predictionEnabled)
        update { storedNativePredictionEnabled = settings.predictionEnabled }

        let runningSchema = engine.currentSchemaID ?? activeSchema
        let sourceSchema = runningSchema.isEmpty ? "" : sourceSchemaID(runningSchema)
        let declaredModel =
            schemaString(engine: engine, running: runningSchema, source: sourceSchema, key: "songyan_lm/model")

        var loaded = false
        var loadedURL: URL?
        // Prefer the user's explicit selection in `settings.activeModel` (which covers both
        // managed tiers and manually imported `.sylm` models even when the tier is `.off`),
        // falling back to a schema-declared `songyan_lm/model` when no active model is stored.
        if let active = settings.activeModel,
            settings.models.contains(where: { $0.name == active })
        {
            let file = dir.appendingPathComponent(active)
            if FileManager.default.fileExists(atPath: file.path) {
                loaded = engine.loadNeuralModel(at: file)
                if loaded { loadedURL = file }
            } else {
                engine.unloadNeuralModel()
            }
        } else if let declaredModel {
            let trimmed = declaredModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                engine.unloadNeuralModel()
            } else if let resolved = resolveNeuralModelURL(named: trimmed, in: dir, settings: settings) {
                loaded = engine.loadNeuralModel(at: resolved)
                if loaded { loadedURL = resolved }
            } else {
                engine.unloadNeuralModel()
            }
        } else {
            engine.unloadNeuralModel()
        }

        let tier3 =
            schemaBool(engine: engine, running: runningSchema, source: sourceSchema, key: "songyan_lm/tier3") ?? false
        let onDemand =
            schemaBool(
                engine: engine, running: runningSchema, source: sourceSchema, key: "songyan_lm/tier3_on_demand")
            ?? false
        update {
            storedNeuralModelLoaded = loaded
            storedTier3OnDemandActive = loaded && tier3 && onDemand
        }
        #if DEBUG
            let loadedName = loadedURL?.lastPathComponent ?? "none"
            Logger.keyboardLifecycle.info(
                "neuralModel.sync loaded=\(loaded ? 1 : 0, privacy: .public) tier3=\(tier3 ? 1 : 0, privacy: .public) onDemand=\(onDemand ? 1 : 0, privacy: .public) model=\(loadedName, privacy: .public) schema=\(runningSchema, privacy: .public)"
            )
        #endif
    }

    private func schemaString(engine: RimeEngine, running: String, source: String, key: String) -> String? {
        if !running.isEmpty, let val = engine.schemaValue(running, key: key) { return val }
        if !source.isEmpty, source != running, let val = engine.schemaValue(source, key: key) { return val }
        return nil
    }

    private func schemaBool(engine: RimeEngine, running: String, source: String, key: String) -> Bool? {
        if !running.isEmpty, let val = engine.schemaBool(running, key: key) { return val }
        if !source.isEmpty, source != running, let val = engine.schemaBool(source, key: key) { return val }
        return nil
    }

    private func resolveNeuralModelURL(
        named fileName: String, in neuralDir: URL, settings: SongyanLMRuntime.Settings
    ) -> URL? {
        let fm = FileManager.default
        let lower = fileName.lowercased()
        if let stored = settings.models.first(where: {
            $0.displayName.lowercased() == lower || $0.name.lowercased() == lower
        }) {
            let candidate = neuralDir.appendingPathComponent(stored.name)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        for directory in [neuralDir, userDirectory, sharedDirectory] {
            let candidate = directory.appendingPathComponent(fileName)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Runs one-shot on-demand Tier-3 reranking (or flushes a post-rapid-backspace LM skip when
    /// `force` is true) on the serial engine queue while still composing `expectedInput`, updating
    /// cached state and returning the refreshed snapshot (never commits).
    public func triggerTier3OnDemand(
        expectedInput: String, nonce: UInt64, force: Bool = false
    ) -> EngineSnapshot? {
        guard hostInputIsReady, !isNativeImeMiddlewareActive,
            isTier3OnDemandActive || (force && isNeuralModelActive),
            inputUnavailableReason == nil,
            let engine = rime
        else { return nil }
        guard let state = engine.triggerTier3IfComposing(expectedInput: expectedInput, nonce: nonce),
            state.isComposing, state.input == expectedInput, state.commitText.isEmpty
        else { return nil }
        publishState(state)
        var snap = Self.snapshot(from: state)
        applyDisplay(&snap, from: state)
        snap.committed = ""
        return snap
    }

    public func setNeuralEnabled(_ enabled: Bool) {
        update {
            storedNeuralEnabled = enabled
            guard let storedRime else { return }
            PendingTouchOffsets.setRecordingEnabled(enabled)
            storedRime.enqueueNeuralEnabled(enabled)
        }
    }

    public func setNeuralContext(_ textBeforeCursor: String) {
        let next = locked { () -> String in
            let value = storedNativePrivacyGuard ? "" : Self.trimNativeContext(textBeforeCursor)
            storedNativeContextLeft = value
            return value
        }
        rime?.enqueueNeuralContext(next)
    }

    // The native browser keeps its candidates and reading locks outside
    // the scorer. The Rime fallback owns its own context and must keep it.
    func setBrowsing(_ browsing: Bool) {
        EngineOpQueue.enqueue { [weak self] in
            guard let self, hostInputIsReady, isNativeImeMiddlewareActive, isNeuralModelActive,
                let engine = rime
            else { return }
            if browsing {
                engine.releaseNeuralWorkspace()
            } else {
                restoreNeuralContext(engine)
            }
        }
    }

    private func restoreNeuralContext(_ engine: RimeEngine) {
        // The selection or a quick phrase may already have moved the cursor.
        engine.setNeuralContext(locked { storedNativePrivacyGuard ? "" : storedNativeContextLeft })
    }

    func voiceChoicesJSON(_ text: String, start: Int, end: Int) async -> Data? {
        let appearance = hostLocked { hostAppearanceToken }
        return await withCheckedContinuation { continuation in
            EngineOpQueue.enqueue { [weak self] in
                guard let self,
                    self.hostLocked({ self.hostSessionReady && self.hostAppearanceToken == appearance }),
                    self.locked({ !self.isShutDown && !self.storedNativePrivacyGuard }),
                    let engine = self.rime
                else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: engine.voiceChoicesJSON(text, start: start, end: end))
            }
        }
    }

    func pauseForDictation() {
        // A queued prediction must not recreate the typing workspace during speech.
        cancelPendingStage2Work()
        guard let engine = rime else { return }
        EngineOpQueue.enqueue { engine.releaseNeuralWorkspace() }
    }

    /// For a host that hides the text before the caret: the stored context is the best one left.
    func resumeAfterDictation() {
        guard let engine = rime else { return }
        EngineOpQueue.enqueue { [weak self] in self?.restoreNeuralContext(engine) }
    }

    public func trimNeuralMemory() {
        PendingTouchOffsets.clear()
        guard let engine = rime else { return }
        EngineOpQueue.enqueue { engine.trimNeuralMemory() }
    }

    public func reloadNeuralSettings() {
        guard let engine = rime else { return }
        EngineOpQueue.enqueue { [weak self] in self?.syncNeuralModel(on: engine) }
    }

    // MARK: - SongyanIME native two-stage middleware

    /// Feature gate for routing Songyan schemas through the native C++20 two-stage middleware.
    /// Enabled by default (always fails closed to librime on non-Songyan schemas).
    public var useNativeImeMiddleware: Bool {
        get { locked { storedUseNativeImeMiddleware } }
        set {
            let disabled = locked { () -> Bool in
                storedUseNativeImeMiddleware = newValue
                if !newValue {
                    storedNativeImeBound = false
                    storedNativePageIndex = 0
                    storedNativeOptionsDirty = false
                    storedLastNativeSnapshot = nil
                    storedNativePredictions = []
                }
                return !newValue
            }
            if disabled { nativeImeScheduler.resetForNewSession() }
        }
    }

    /// True only when the feature flag is enabled, the linked RimeKit exports `rb_ime_*`, and
    /// the current session is bound to a native Songyan schema.
    public var isNativeImeMiddlewareActive: Bool {
        RimeEngine.supportsNativeImeMiddleware && locked { storedUseNativeImeMiddleware && storedNativeImeBound }
    }

    /// Latest Stage 1 or Stage 2 native snapshot while composing (carries T9 rail items).
    public var lastNativeImeSnapshot: NativeImeSnapshot? {
        locked { storedLastNativeSnapshot }
    }

    private static func isT9SchemaID(_ schemaID: String) -> Bool {
        schemaID.hasPrefix("keyboard_") && schemaID.hasSuffix("_9")
    }

    private func shouldRouteToNativeIme() -> Bool {
        isNativeImeMiddlewareActive && !lastState.isAsciiMode
    }

    /// Adopts a validated Stage 2 rescored snapshot as the cached native state for `currentSnapshot()`.
    @discardableResult
    public func acceptRescoredNativeSnapshot(_ rescored: NativeImeSnapshot) -> EngineSnapshot {
        let pageIndex = locked { () -> Int in
            storedLastNativeSnapshot = rescored.isComposing ? rescored : nil
            return storedNativePageIndex
        }
        var snap = Self.engineSnapshot(from: rescored, schemaID: activeSchema, pageIndex: pageIndex)
        snap.isAsciiMode = lastState.isAsciiMode
        snap.isAsciiPunct = lastState.isAsciiPunct
        snap.committed = ""
        return snap
    }

    /// Main-actor callback invoked when a coalesced Stage 2 neural rescore finishes while still
    /// matching the generation displayed on screen.
    public var onNativeImeRescored: (@MainActor @Sendable (NativeImeSnapshot) -> Void)? {
        get { locked { storedOnNativeImeRescored } }
        set { update { storedOnNativeImeRescored = newValue } }
    }

    public var onNativePrediction: (@MainActor @Sendable () -> Void)? {
        get { locked { storedOnNativePrediction } }
        set { update { storedOnNativePrediction = newValue } }
    }

    private func cancelPendingStage2Work() {
        let pending: DispatchWorkItem? = locked {
            storedIdleRequest &+= 1
            let existing = storedPendingStage2Work
            storedPendingStage2Work = nil
            return existing
        }
        pending?.cancel()
    }

    /// Lock-free main-thread generation bump on keydown. Never waits on `EngineOpQueue` or
    /// `RimeEngine.queue`, immediately invalidating any queued or in-flight Stage 2 rescore.
    @discardableResult
    public func bumpNativeImeGenerationHint() -> UInt64 {
        cancelPendingStage2Work()
        let nativeGen = rime?.bumpNativeImeGenerationHint() ?? 0
        return nativeImeScheduler.bumpGenerationFromMainThread(nativeGeneration: nativeGen)
    }

    /// Binds a user tap (candidate selection, Space, Backspace, or rail lock) deterministically
    /// to the exact generation currently displayed on screen and cancels any in-flight Stage 2.
    public func bindUserActionToDisplayedNativeGeneration() -> UInt64 {
        cancelPendingStage2Work()
        let nativeGen = rime?.bumpNativeImeGenerationHint() ?? 0
        return nativeImeScheduler.bindUserActionToDisplayedGeneration(nativeGeneration: nativeGen)
    }

    /// Binds (or rebinds) the native middleware to the active Rime session on the engine queue.
    @discardableResult
    public func bindNativeImeMiddleware(isT9Layout: Bool) -> Bool {
        cancelPendingStage2Work()
        update { storedLastStage1KeystrokeUptime = 0 }
        // Queue the field policy while reading it. A field change during
        // binding must never be followed by a stale write from this session.
        let (wasBound, owner) = locked {
            storedRime?.enqueueNativeImeFieldUpdate(privacy: storedNativePrivacyGuard)
            return (storedNativeImeBound, storedRime)
        }
        #if SONGYAN_TEST_FAILPOINTS
            onBindingForTesting?()
        #endif
        guard useNativeImeMiddleware, RimeEngine.supportsNativeImeMiddleware, let engine = owner else {
            if wasBound, let engine = owner {
                engine.nativeImeClear()
            }
            update {
                storedNativeImeBound = false
                storedNativeImeIsT9 = false
                storedNativePageIndex = 0
                storedNativeOptionsDirty = false
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
            }
            nativeImeScheduler.resetForNewSession()
            return false
        }
        if wasBound, locked({ storedLastNativeSnapshot?.isComposing == true }) {
            engine.nativeImeClear()
        }
        let bound = engine.bindNativeImeSession(isT9Layout: isT9Layout)
        if bound {
            locked {
                engine.enqueueNativeImeFieldUpdate(contextLeft: storedNativePrivacyGuard ? "" : storedNativeContextLeft)
            }
        }
        let initialGen = bound ? engine.nativeImeCurrentGeneration() : 0
        nativeImeScheduler.resetForNewSession(initialGeneration: initialGen)
        update {
            storedNativeImeBound = bound
            storedNativeImeIsT9 = bound && isT9Layout
            storedNativePageIndex = 0
            storedNativeOptionsDirty = false
            storedLastNativeSnapshot = nil
            storedNativePredictions = []
        }
        #if DEBUG
            let schema = engine.currentSchemaID ?? activeSchema
            Logger.keyboardLifecycle.info(
                "nativeIme.bind bound=\(bound ? 1 : 0, privacy: .public) t9=\(isT9Layout ? 1 : 0, privacy: .public) schema=\(schema, privacy: .public)"
            )
        #endif
        return bound
    }

    /// Stage 1 keystroke processing: mutates native engine, publishes fast snapshot immediately,
    /// and schedules at most one coalesced Stage 2 neural rescore on `EngineOpQueue`.
    public func processNativeImeKey(
        _ asciiByte: UInt8, dx: Float = 0, dy: Float = 0, limit: Int = 24
    ) -> NativeImeSnapshot? {
        guard isNativeImeMiddlewareActive, let engine = rime else { return nil }
        guard engine.nativeImeProcessKey(asciiByte, dx: dx, dy: dy) else { return nil }
        return publishProcessedKey(on: engine, limit: limit)
    }

    // The native decoder checks the active scheme's date shortcut setting.
    // Once it accepted the byte, a delayed snapshot must not insert it again.
    func consumeAmountKey(_ byte: UInt8) -> Bool {
        guard inputUnavailableReason == nil, shouldRouteToNativeIme(), let engine = rime,
            let current = lastNativeImeSnapshot, current.committedPrefix.isEmpty,
            current.rawInput.hasPrefix("rmb"),
            current.rawInput.utf8.dropFirst(3).allSatisfy({ $0 == 46 || (48...57).contains($0) }),
            engine.nativeImeProcessKey(byte)
        else { return false }
        if let next = publishProcessedKey(on: engine, limit: Self.nativeImePageSize) {
            _ = finalizeNativeSnapshot(next, on: engine)
        }
        return true
    }

    private func publishProcessedKey(on engine: RimeEngine, limit: Int) -> NativeImeSnapshot? {
        update { storedNativePageIndex = 0 }
        guard let snap = engine.nativeImeSnapshotFast(offset: 0, limit: limit) else { return nil }
        return publishNativeStage1(snap, limit: limit)
    }

    public func nativeImeBackspace(limit: Int = 24) -> NativeImeSnapshot? {
        guard isNativeImeMiddlewareActive, let engine = rime else { return nil }
        guard engine.nativeImeBackspace() else { return nil }
        update { storedNativePageIndex = 0 }
        guard let snap = engine.nativeImeSnapshotFast(offset: 0, limit: limit) else { return nil }
        return publishNativeStage1(snap, limit: limit)
    }

    public func nativeImeClear() {
        cancelPendingStage2Work()
        update {
            storedNativePageIndex = 0
            storedLastStage1KeystrokeUptime = 0
        }
        guard let engine = rime else { return }
        engine.nativeImeClear()
        let gen = engine.nativeImeCurrentGeneration()
        nativeImeScheduler.resetForNewSession(initialGeneration: gen)
    }

    public func nativeImeLockSyllable(
        _ spelling: String, spanStart: Int, spanEnd: Int, limit: Int = 24
    ) -> NativeImeSnapshot? {
        guard isNativeImeMiddlewareActive, let engine = rime else { return nil }
        guard engine.nativeImeLockSyllable(spelling, spanStart: spanStart, spanEnd: spanEnd) else { return nil }
        update { storedNativePageIndex = 0 }
        guard let snap = engine.nativeImeSnapshotFast(offset: 0, limit: limit),
            let published = publishNativeStage1(snap, limit: limit, settleKind: .interactive)
        else { return nil }
        update {
            storedLastNativeSnapshot = published.isComposing ? published : nil
            storedNativePredictions = []
        }
        return published
    }

    public func nativeImeUnlockLast(limit: Int = 24) -> NativeImeSnapshot? {
        guard isNativeImeMiddlewareActive, let engine = rime else { return nil }
        guard engine.nativeImeUnlockLast() else { return nil }
        update { storedNativePageIndex = 0 }
        guard let snap = engine.nativeImeSnapshotFast(offset: 0, limit: limit),
            let published = publishNativeStage1(snap, limit: limit, settleKind: .interactive)
        else { return nil }
        update {
            storedLastNativeSnapshot = published.isComposing ? published : nil
            storedNativePredictions = []
        }
        return published
    }

    public func nativeImeSelectCandidate(
        at index: Int, expectedGeneration: UInt64? = nil, limit: Int = 24
    ) -> NativeImeSnapshot? {
        guard isNativeImeMiddlewareActive, let engine = rime else { return nil }
        if let expectedGeneration, nativeImeScheduler.displayedGeneration != expectedGeneration {
            return nil
        }
        let (displayed, offset) = locked { (storedLastNativeSnapshot, storedNativePageIndex * Self.nativeImePageSize) }
        guard engine.nativeImeSelectCandidate(at: index, displayed: displayed, pageOffset: offset) else { return nil }
        update { storedNativePageIndex = 0 }
        guard let snap = engine.nativeImeSnapshotFast(offset: 0, limit: limit) else { return nil }
        return publishNativeStage1(snap, limit: limit, settleKind: .interactive)
    }

    @discardableResult
    public func deleteNativeCandidate(at index: Int) -> EngineSnapshot? {
        guard shouldRouteToNativeIme(), let engine = rime, index >= 0 else { return nil }
        let (displayed, pageIndex) = locked { (storedLastNativeSnapshot, storedNativePageIndex) }
        guard let displayed, displayed.isComposing else { return nil }
        let offset = pageIndex * Self.nativeImePageSize
        guard engine.nativeImeDeleteCandidate(at: offset + index, displayed: displayed, pageOffset: offset),
            let snap = engine.nativeImeSnapshotFast(
                offset: pageIndex * Self.nativeImePageSize, limit: Self.nativeImePageSize),
            let published = publishNativeStage1(snap, limit: Self.nativeImePageSize, settleKind: .interactive)
        else { return nil }
        return finalizeNativeSnapshot(published, on: engine)
    }

    public func setNativeImePrivacy(_ enabled: Bool) {
        if enabled { cancelPendingStage2Work() }
        update {
            storedNativePrivacyGuard = enabled
            if enabled {
                storedNativeContextLeft = ""
                storedNativePredictions = []
            }
        }
        guard let engine = rime else { return }
        engine.enqueueNativeImeFieldUpdate(privacy: enabled, contextLeft: enabled ? "" : nil)
    }

    private static func trimNativeContext(_ text: String) -> String {
        guard text.count > maxNativeContextCharacters else { return text }
        return String(text.suffix(maxNativeContextCharacters))
    }

    @discardableResult
    private func recordNativeCommittedText(_ text: String) -> String {
        locked {
            guard !storedNativePrivacyGuard else {
                storedNativeContextLeft = ""
                return ""
            }
            guard !text.isEmpty else { return storedNativeContextLeft }
            let updated = Self.trimNativeContext(storedNativeContextLeft + text)
            storedNativeContextLeft = updated
            return updated
        }
    }

    private func currentNativeEngineSnapshot() -> EngineSnapshot {
        let (native, preds, pageIndex) = locked {
            (storedLastNativeSnapshot, storedNativePredictions, storedNativePageIndex)
        }
        if let native, native.isComposing {
            var snap = Self.engineSnapshot(from: native, schemaID: activeSchema, pageIndex: pageIndex)
            snap.isAsciiMode = lastState.isAsciiMode
            snap.isAsciiPunct = lastState.isAsciiPunct
            snap.committed = ""
            return snap
        }
        if !preds.isEmpty {
            return makeNativePredictionSnapshot(preds, committed: "")
        }
        var empty = EngineSnapshot(
            committed: "", candidates: [], preedit: "", rawInput: "",
            isComposing: false, highlightedIndex: -1, pageIndex: 0, pageSize: 0, isLastPage: true)
        empty.schemaID = activeSchema
        empty.isAsciiMode = lastState.isAsciiMode
        empty.isAsciiPunct = lastState.isAsciiPunct
        return empty
    }

    private func makeNativePredictionSnapshot(_ predictions: [String], committed: String) -> EngineSnapshot {
        let cands = predictions.enumerated().map { Candidate(index: $0.offset, text: $0.element, comment: "") }
        var snap = EngineSnapshot(
            committed: committed, candidates: cands, preedit: "", rawInput: "",
            isComposing: false, highlightedIndex: cands.isEmpty ? -1 : 0,
            pageIndex: 0, pageSize: cands.count, isLastPage: true)
        snap.schemaID = activeSchema
        snap.isAsciiMode = lastState.isAsciiMode
        snap.isAsciiPunct = lastState.isAsciiPunct
        snap.isPrediction = !cands.isEmpty
        return snap
    }

    private func finalizeNativeSnapshot(
        _ native: NativeImeSnapshot,
        committedPrefix: String = "",
        committedSuffix: String = "",
        overrideCommit: String? = nil,
        allowPrediction: Bool = true,
        on engine: RimeEngine
    ) -> EngineSnapshot {
        let totalCommit = overrideCommit ?? (committedPrefix + native.commitText + committedSuffix)
        let updatedContext = recordNativeCommittedText(totalCommit)
        if !native.isComposing {
            let needsRebind = locked { () -> (Bool, Bool) in
                let dirty = storedNativeOptionsDirty
                if dirty { storedNativeOptionsDirty = false }
                storedNativePageIndex = 0
                return (dirty, storedNativeImeIsT9)
            }
            if needsRebind.0, isNativeImeMiddlewareActive {
                let rebound = engine.bindNativeImeSession(isT9Layout: needsRebind.1)
                if rebound {
                    locked {
                        engine.enqueueNativeImeFieldUpdate(
                            privacy: storedNativePrivacyGuard,
                            contextLeft: storedNativePrivacyGuard ? "" : storedNativeContextLeft)
                    }
                    nativeImeScheduler.resetForNewSession(initialGeneration: engine.nativeImeCurrentGeneration())
                }
            }
        }
        let pageIndex = locked { storedNativePageIndex }
        update {
            storedLastNativeSnapshot = native.isComposing ? native : nil
            storedNativePredictions = []
        }
        if !native.isComposing, !totalCommit.isEmpty, allowPrediction, committedSuffix.isEmpty {
            scheduleNativePrediction(context: updatedContext)
        }
        var snap = Self.engineSnapshot(from: native, schemaID: activeSchema, pageIndex: pageIndex)
        snap.committed = totalCommit
        snap.isAsciiMode = lastState.isAsciiMode
        snap.isAsciiPunct = lastState.isAsciiPunct
        return snap
    }

    // Shared Rime and the model must stay on the engine queue. Give the next
    // keystroke priority over an optional post-commit beam search.
    private func scheduleNativePrediction(context: String) {
        cancelPendingStage2Work()
        let request = locked { storedIdleRequest }
        let epoch = nativeImeScheduler.sessionEpoch
        let hint = nativeImeScheduler.latestHintGeneration
        guard canPredict(request: request, context: context, epoch: epoch, hint: hint) else { return }
        let work = DispatchWorkItem { [weak self] in
            EngineOpQueue.enqueue { [weak self] in
                guard let self,
                    self.canPredict(request: request, context: context, epoch: epoch, hint: hint),
                    let engine = self.rime
                else { return }
                engine.nativeImeSetContextLeft(context)
                let words = engine.nativeImePredictNext(maxResults: 8)
                guard !words.isEmpty else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                        self.canPredict(request: request, context: context, epoch: epoch, hint: hint)
                    else { return }
                    let ready = self.locked { () -> (@MainActor @Sendable () -> Void)? in
                        guard request == self.storedIdleRequest, !self.isShutDown,
                            !self.storedNativePrivacyGuard, let callback = self.storedOnNativePrediction
                        else { return nil }
                        self.storedNativePredictions = words
                        return callback
                    }
                    ready?()
                }
            }
        }
        let scheduled = locked {
            guard storedIdleRequest == request else { return false }
            storedPendingStage2Work = work
            return true
        }
        if scheduled {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(32), execute: work)
        }
    }

    private func canPredict(request: UInt64, context: String, epoch: UInt64, hint: UInt64) -> Bool {
        guard !context.isEmpty, nativeImeScheduler.sessionEpoch == epoch,
            nativeImeScheduler.latestHintGeneration == hint
        else { return false }
        return locked {
            !isShutDown && storedIdleRequest == request && storedOnNativePrediction != nil
                && storedNeuralModelLoaded && storedNeuralEnabled && storedNativePredictionEnabled
                && storedUseNativeImeMiddleware && storedNativeImeBound && !storedNativePrivacyGuard
                && !storedLastState.isAsciiMode && storedNativeContextLeft == context
                && storedLastNativeSnapshot == nil && storedInBatchRemaining == 0 && storedTrailingPendingKeys == 0
        }
    }

    private func selectNativeCandidate(at index: Int, on engine: RimeEngine) -> EngineSnapshot? {
        let (composing, preds) = locked { (storedLastNativeSnapshot?.isComposing == true, storedNativePredictions) }
        if !composing, !preds.isEmpty {
            guard index >= 0, index < preds.count else { return nil }
            let chosen = preds[index]
            let updatedContext = recordNativeCommittedText(chosen)
            update { storedNativePredictions = [] }
            engine.nativeImeSetContextLeft(updatedContext)
            scheduleNativePrediction(context: updatedContext)
            var snap = currentNativeEngineSnapshot()
            snap.committed = chosen
            return snap
        }
        guard composing, let snap = nativeImeSelectCandidate(at: index, limit: 24) else { return nil }
        return finalizeNativeSnapshot(snap, on: engine)
    }

    private func processNativeSingleKey(_ keyValue: String, on engine: RimeEngine) -> EngineSnapshot {
        if keyValue != "Esc" {
            update { storedNativePredictions = [] }
        }
        let isComposing = locked { storedLastNativeSnapshot?.isComposing == true }
        switch keyValue {
        case "Esc":
            nativeImeClear()
            update {
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
            }
            return currentNativeEngineSnapshot()
        case "\u{08}":
            guard isComposing, let snap = nativeImeBackspace(limit: 24) else {
                return currentNativeEngineSnapshot()
            }
            return finalizeNativeSnapshot(snap, on: engine)
        case " ":
            if isComposing {
                guard let snap = nativeImeSelectCandidate(at: 0, limit: 24) else {
                    return currentNativeEngineSnapshot()
                }
                return finalizeNativeSnapshot(snap, on: engine)
            }
            let updatedContext = recordNativeCommittedText(" ")
            engine.nativeImeSetContextLeft(updatedContext)
            var idle = currentNativeEngineSnapshot()
            idle.committed = " "
            return idle
        case "\n":
            if isComposing {
                if locked({ storedNativeImeIsT9 }) {
                    guard let snap = nativeImeSelectCandidate(at: 0, limit: 24) else {
                        return currentNativeEngineSnapshot()
                    }
                    return finalizeNativeSnapshot(snap, on: engine)
                } else {
                    let raw = locked {
                        let prefix = storedLastNativeSnapshot?.committedPrefix ?? ""
                        let input = storedLastNativeSnapshot?.rawInput ?? ""
                        return prefix + input
                    }
                    nativeImeClear()
                    let updatedContext = recordNativeCommittedText(raw)
                    engine.nativeImeSetContextLeft(updatedContext)
                    update {
                        storedLastNativeSnapshot = nil
                        storedNativePredictions = []
                        storedNativePageIndex = 0
                    }
                    var committed = currentNativeEngineSnapshot()
                    committed.committed = raw
                    return committed
                }
            }
            let updatedContext = recordNativeCommittedText("\n")
            engine.nativeImeSetContextLeft(updatedContext)
            var idle = currentNativeEngineSnapshot()
            idle.committed = "\n"
            return idle
        case "Left", "Right":
            guard isComposing else { return currentNativeEngineSnapshot() }
            let (curPos, rawLen, pageIndex) = locked {
                (
                    storedLastNativeSnapshot?.cursorPos ?? 0,
                    storedLastNativeSnapshot?.rawInput.utf8.count ?? 0,
                    storedNativePageIndex
                )
            }
            let targetPos = keyValue == "Left" ? max(0, curPos - 1) : min(rawLen, curPos + 1)
            if targetPos != curPos, engine.nativeImeMoveCursor(targetPos),
                let snap = engine.nativeImeSnapshotFast(
                    offset: pageIndex * Self.nativeImePageSize, limit: Self.nativeImePageSize),
                let published = publishNativeStage1(snap, limit: Self.nativeImePageSize)
            {
                return finalizeNativeSnapshot(published, on: engine)
            }
            return currentNativeEngineSnapshot()
        default:
            if keyValue.utf8.count == 1, let byte = keyValue.utf8.first {
                let (dx, dy) = PendingTouchOffsets.consumeNextOffset(for: keyValue)
                if let snap = processNativeImeKey(byte, dx: dx, dy: dy, limit: Self.nativeImePageSize) {
                    return finalizeNativeSnapshot(snap, on: engine)
                }
            }
            guard let literal = Self.literalForUnconsumed(keyValue) else { return currentNativeEngineSnapshot() }
            guard let combined = commitNativeLiteral(literal, on: engine, useDisplayed: true) else {
                // An earlier choice may have confirmed only part of the input.
                guard let fast = engine.nativeImeSnapshotFast(offset: 0, limit: Self.nativeImePageSize) else {
                    return currentNativeEngineSnapshot()
                }
                let published = publishNativeStage1(fast, limit: Self.nativeImePageSize) ?? fast
                return finalizeNativeSnapshot(published, overrideCommit: "", on: engine)
            }
            let updatedContext = recordNativeCommittedText(combined)
            engine.nativeImeSetContextLeft(updatedContext)
            update {
                storedLastNativeSnapshot = nil
                storedNativePredictions = []
                storedNativePageIndex = 0
            }
            var idle = currentNativeEngineSnapshot()
            idle.committed = combined
            return idle
        }
    }

    private func commitNativeLiteral(_ literal: String, on engine: RimeEngine, useDisplayed: Bool) -> String? {
        let initial: NativeImeSnapshot
        var pageOffset = 0
        if useDisplayed {
            let (displayed, page) = locked { (storedLastNativeSnapshot, storedNativePageIndex) }
            guard let displayed else { return literal }
            initial = displayed
            pageOffset = page * Self.nativeImePageSize
        } else {
            guard let latest = engine.nativeImeSnapshotFast(offset: 0, limit: 1) else { return nil }
            initial = latest
        }
        return initial.committingLiteral(literal) { snapshot in
            guard engine.nativeImeSelectCandidate(at: pageOffset, displayed: snapshot, pageOffset: pageOffset) else {
                return nil
            }
            pageOffset = 0
            update { storedNativePageIndex = 0 }
            return engine.nativeImeSnapshotFast(offset: 0, limit: 1)
        }
    }

    private func processNativeKeysBatch(_ keys: [String], gate: any EngineKeyGate) -> EngineKeyBatch {
        var batch = EngineKeyBatch()
        var committed = ""
        var mutated = false
        var endedWithLiteral = false
        for keyValue in keys {
            do {
                let admitted = try gate.admit {
                    try requireAvailableInput()
                    guard let engine = rime else { throw EngineBackendError.engineNotStarted }
                    if keyValue != "Esc" {
                        update { storedNativePredictions = [] }
                    }
                    switch keyValue {
                    case "Esc":
                        engine.nativeImeClear()
                        mutated = true
                        endedWithLiteral = false
                    case "\u{08}":
                        if engine.nativeImeBackspace() {
                            mutated = true
                        }
                        endedWithLiteral = false
                    case " ":
                        if engine.nativeImeSelectCandidate(at: 0),
                            let s = engine.nativeImeSnapshotFast(offset: 0, limit: 1)
                        {
                            committed += s.commitText
                            mutated = true
                            endedWithLiteral = false
                        } else if engine.nativeImeSnapshotFast(offset: 0, limit: 1)?.isComposing == false {
                            committed += " "
                            endedWithLiteral = true
                        }
                    case "\n":
                        if let s = engine.nativeImeSnapshotFast(offset: 0, limit: 1), s.isComposing {
                            if locked({ storedNativeImeIsT9 }) {
                                if engine.nativeImeSelectCandidate(at: 0),
                                    let done = engine.nativeImeSnapshotFast(offset: 0, limit: 1)
                                {
                                    committed += done.commitText
                                    mutated = true
                                    endedWithLiteral = false
                                }
                            } else {
                                committed += s.committedPrefix + s.rawInput
                                engine.nativeImeClear()
                                mutated = true
                                endedWithLiteral = true
                            }
                        } else {
                            committed += "\n"
                            endedWithLiteral = true
                        }
                    case "Left", "Right":
                        if let cur = engine.nativeImeSnapshotFast(offset: 0, limit: 1), cur.isComposing {
                            let rawLen = cur.rawInput.utf8.count
                            let targetPos =
                                keyValue == "Left" ? max(0, cur.cursorPos - 1) : min(rawLen, cur.cursorPos + 1)
                            if targetPos != cur.cursorPos, engine.nativeImeMoveCursor(targetPos) {
                                mutated = true
                                endedWithLiteral = false
                            }
                        }
                    default:
                        if keyValue.utf8.count == 1, let byte = keyValue.utf8.first {
                            let (dx, dy) = PendingTouchOffsets.consumeNextOffset(for: keyValue)
                            if engine.nativeImeProcessKey(byte, dx: dx, dy: dy) {
                                mutated = true
                                endedWithLiteral = false
                                return
                            }
                        }
                        guard let literal = Self.literalForUnconsumed(keyValue) else { return }
                        guard let text = commitNativeLiteral(literal, on: engine, useDisplayed: !mutated) else {
                            mutated = true
                            return
                        }
                        committed += text
                        mutated = mutated || text != literal
                        endedWithLiteral = true
                    }
                }
                guard admitted else { break }
                batch.processed += 1
            } catch {
                batch.error = error
                break
            }
        }
        guard batch.processed > 0 else { return batch }
        gate.settle {
            if batch.error == nil, mutated, let engine = rime,
                let fast = engine.nativeImeSnapshotFast(offset: 0, limit: 24)
            {
                let published = publishNativeStage1(fast, limit: 24) ?? fast
                // `committed` already captured every commit inside the batch loop; override
                // `published.commitText` so the engine's retained `last_commit_text_` is not emitted twice.
                batch.snapshot = finalizeNativeSnapshot(
                    published,
                    overrideCommit: committed,
                    allowPrediction: !endedWithLiteral,
                    on: engine)
            } else {
                let updatedContext = recordNativeCommittedText(committed)
                if !committed.isEmpty {
                    rime?.nativeImeSetContextLeft(updatedContext)
                }
                var snap = currentNativeEngineSnapshot()
                snap.committed = committed
                batch.snapshot = snap
            }
        }
        return batch
    }

    public func setNativeImeContextLeft(_ textBeforeCursor: String) {
        let next = locked { () -> String in
            let value = storedNativePrivacyGuard ? "" : Self.trimNativeContext(textBeforeCursor)
            storedNativeContextLeft = value
            return value
        }
        guard let engine = rime else { return }
        engine.enqueueNativeImeFieldUpdate(contextLeft: next)
    }

    /// Converts a `NativeImeSnapshot` into a `KeyboardCore.EngineSnapshot` for UI rendering.
    public static func engineSnapshot(
        from native: NativeImeSnapshot, schemaID: String, pageIndex: Int = 0
    ) -> EngineSnapshot {
        var candidates: [Candidate] = []
        candidates.reserveCapacity(native.candidates.count)
        for (i, c) in native.candidates.enumerated() {
            candidates.append(Candidate(index: i, text: c.text, comment: ""))
        }
        let preedit = native.preedit.isEmpty ? native.rawInput : native.preedit
        var snap = EngineSnapshot(
            committed: native.commitText,
            candidates: candidates,
            preedit: preedit,
            rawInput: native.rawInput,
            isComposing: native.isComposing,
            highlightedIndex: candidates.isEmpty ? -1 : 0,
            pageIndex: native.isComposing ? pageIndex : 0,
            pageSize: Self.nativeImePageSize,
            isLastPage: !native.hasMore
        )
        snap.schemaID = schemaID
        snap.preeditCaretByte = min(max(0, native.cursorPos), preedit.utf8.count)
        return snap
    }

    private func computeStage2SettleDelayMs(
        for snapshot: NativeImeSnapshot, settleKind: Stage2SettleKind
    ) -> Int {
        if settleKind == .interactive {
            return Self.stage2DebounceInteractiveMs
        }
        let now = ProcessInfo.processInfo.systemUptime
        let gap = locked { () -> TimeInterval in
            let prev = storedLastStage1KeystrokeUptime
            storedLastStage1KeystrokeUptime = now
            return prev > 0 ? max(0, now - prev) : .greatestFiniteMagnitude
        }
        let inBurst = snapshot.rawInput.count > 1 && gap < Self.stage2BurstWindowSeconds
        return inBurst ? Self.stage2DebounceBurstMs : Self.stage2DebounceIdleMs
    }

    private static func hasVisibleStage2Diff(
        previous: NativeImeSnapshot?, rescored: NativeImeSnapshot
    ) -> Bool {
        guard let previous else { return true }
        if previous.preedit != rescored.preedit
            || previous.cursorPos != rescored.cursorPos
            || previous.hasMore != rescored.hasMore
            || previous.railLocked != rescored.railLocked
            || previous.railOptions != rescored.railOptions
            || previous.candidates.count != rescored.candidates.count
        {
            return true
        }
        for (a, b) in zip(previous.candidates, rescored.candidates) where a.text != b.text {
            return true
        }
        return false
    }

    private func publishNativeStage1(
        _ snapshot: NativeImeSnapshot, limit: Int, settleKind: Stage2SettleKind = .typing
    ) -> NativeImeSnapshot? {
        let epoch = nativeImeScheduler.sessionEpoch
        let decision = nativeImeScheduler.acceptStage1(
            snapshot, epoch: epoch, allowStage2: isNeuralModelActive)
        guard decision.shouldPublish else { return nil }
        if !snapshot.isComposing {
            cancelPendingStage2Work()
            update { storedLastStage1KeystrokeUptime = 0 }
        }
        if let scheduledGen = decision.rescoreGeneration {
            let delayMs = computeStage2SettleDelayMs(for: snapshot, settleKind: settleKind)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.nativeImeScheduler.isStage2Current(scheduledGen, epoch: epoch) else { return }
                EngineOpQueue.enqueue { [weak self] in
                    guard let self else { return }
                    guard let targetGen = self.nativeImeScheduler.beginPendingStage2(expectedEpoch: epoch) else {
                        return
                    }
                    guard self.isNativeImeMiddlewareActive, let engine = self.rime else {
                        self.nativeImeScheduler.finishStage2Dropped(targetGen, epoch: epoch)
                        return
                    }
                    let targetPage = self.locked { self.storedNativePageIndex }
                    guard
                        let rescored = engine.nativeImeRescoreIfCurrent(
                            expectedGeneration: targetGen,
                            offset: targetPage * Self.nativeImePageSize,
                            limit: limit)
                    else {
                        self.nativeImeScheduler.finishStage2Dropped(targetGen, epoch: epoch)
                        return
                    }
                    guard self.nativeImeScheduler.acceptStage2(rescored, epoch: epoch) else { return }
                    guard let callback = self.onNativeImeRescored else { return }
                    Task { @MainActor [weak self] in
                        guard let self,
                            self.nativeImeScheduler.isStillValidForMainThreadDelivery(
                                rescored.generation, epoch: epoch)
                        else { return }
                        let shouldNotify = self.locked { () -> Bool in
                            guard self.storedNativePageIndex == targetPage else { return false }
                            let changed = Self.hasVisibleStage2Diff(
                                previous: self.storedLastNativeSnapshot, rescored: rescored)
                            self.storedLastNativeSnapshot = rescored.isComposing ? rescored : nil
                            return changed
                        }
                        if shouldNotify {
                            callback(rescored)
                        }
                    }
                }
            }
            let previous: DispatchWorkItem? = locked {
                let old = storedPendingStage2Work
                storedPendingStage2Work = work
                return old
            }
            previous?.cancel()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .milliseconds(delayMs), execute: work)
        }
        return snapshot
    }

    // MARK: Internal

    private static func rimeKey(for value: String) -> RimeKey? {
        switch value {
        case "\u{08}": return .backspace
        case "\n": return .return
        case "Esc": return RimeKey(keycode: RimeKeyCode.keyEscape)
        // Kana12 queues a composition caret move through the same code-key batch, so a
        // replacement typed after it can never overtake it.
        case "Left": return RimeKey(keycode: RimeKeyCode.keyLeft)
        case "Right": return RimeKey(keycode: RimeKeyCode.keyRight)
        case " ": return .space
        default:
            guard value.count == 1, let ch = value.first else { return nil }
            // A capital is the capital key with Shift held, as a hardware keyboard sends it:
            // a schema that reads capitals (rime_ice's `V` symbol input) matches on it.
            if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, (0x41...0x5A).contains(scalar.value)
            {
                return RimeKey(keycode: Int32(scalar.value), modifiers: .shift)
            }
            return RimeKey(character: ch)
        }
    }

    private static func isCapital(_ keyValue: String) -> Bool {
        keyValue.count == 1 && keyValue.unicodeScalars.allSatisfy { (0x41...0x5A).contains($0.value) }
    }

    private static func literalForUnconsumed(_ keyValue: String) -> String? {
        switch keyValue {
        case " ": return " "
        case "\n": return "\n"
        case "Esc": return nil
        default:
            // Single ASCII character (e.g. letters/digits typed directly on an empty composition)
            guard keyValue.count == 1 else { return nil }
            return keyValue
        }
    }

    static func snapshot(from state: RimeState) -> EngineSnapshot {
        var candidates: [Candidate] = []
        candidates.reserveCapacity(state.candidates.count)
        for (i, c) in state.candidates.enumerated() {
            candidates.append(
                Candidate(
                    index: i, text: c.text, comment: c.comment ?? "",
                    selectKey: c.selectKey, selectLabel: c.selectLabel))
        }
        let prediction = isPrediction(state)
        let preedit = prediction ? "" : (state.preedit.isEmpty ? state.input : state.preedit)
        var snapshot = EngineSnapshot(
            committed: state.commitText,
            candidates: candidates,
            preedit: preedit,
            rawInput: state.input,
            isComposing: state.isComposing && !prediction,
            highlightedIndex: state.highlightedIndex,
            pageIndex: state.pageIndex,
            pageSize: state.pageSize,
            isLastPage: state.isLastPage
        )
        snapshot.schemaID = state.schemaID
        snapshot.isPrediction = prediction && !candidates.isEmpty
        snapshot.commitTextPreview = state.commitTextPreview
        snapshot.isAsciiMode = state.isAsciiMode
        // A schema that DECLARES the 9-key `canonical` capability encodes its preedit
        // as an internal numeric transport code. Mark it here, independently of the
        // authorization/demand gate, so a not-yet-authorized or not-yet-demanded
        // snapshot can never echo that code as the user's composition
        // (`CompositionDisplayPolicy.applied` ORs in the authorized case).
        snapshot.hidesNumericTransportCode = state.declaredDisplayMode == .canonical
        snapshot.isFullShape = state.isFullShape
        snapshot.isAsciiPunct = state.isAsciiPunct
        snapshot.preeditSelStart = state.preeditSelStart
        snapshot.preeditSelEnd = state.preeditSelEnd
        snapshot.preeditCaretByte = state.preeditCursor
        snapshot.highlightedSpelling = state.highlightedSpelling
        snapshot.displayMode = Self.mapDisplayMode(state.displayMode)
        let byteOffset =
            state.preedit.isEmpty ? preedit.utf8.count : min(max(0, state.preeditCursor), preedit.utf8.count)
        var prefixBytes = Array(preedit.utf8.prefix(byteOffset))
        while !prefixBytes.isEmpty && String(bytes: prefixBytes, encoding: .utf8) == nil { prefixBytes.removeLast() }
        let prefix = String(bytes: prefixBytes, encoding: .utf8) ?? ""
        snapshot.preeditSelection = NSRange(location: min(prefix.utf16.count, preedit.utf16.count), length: 0)
        return snapshot
    }

    /// Resolves the highlighted-segment display through the ACTIVE schema's
    /// capability. RimeEngine already made the single authorization decision
    /// (strict version/mode/source/producer agreement, before any
    /// decode); this applies the production `CompositionDisplayPolicy` (missing /
    /// ambiguous token -> native) and returns the exact outcome. Used by the
    /// runtime and by the installer's display verification, so both share one
    /// path. Never touches `rawInput`/`preedit`/`sel`.
    struct ResolvedDisplay {
        let snapshot: EngineSnapshot
        let outcome: CompositionDisplayOutcome
        let capability: SchemaDisplayCapability?
    }

    static func resolvedDisplay(base: EngineSnapshot, from state: RimeState) -> ResolvedDisplay {
        let capability: SchemaDisplayCapability? = {
            guard state.displayMode != .native,
                let cap = state.displayCapability.flatMap({ SchemaDisplayCapability(wire: $0.wireDictionary) }),
                cap.mode == Self.mapDisplayMode(state.displayMode)
            else { return nil }
            return cap
        }()
        let applied = CompositionDisplayPolicy.applied(
            to: base,
            canonicalSyllables: state.highlightedSyllables,
            capability: capability,
            hasCapability: state.hasDisplayCapability)
        return ResolvedDisplay(
            snapshot: applied.snapshot, outcome: applied.outcome,
            capability: capability)
    }

    private func applyDisplay(_ snapshot: inout EngineSnapshot, from state: RimeState) {
        snapshot = Self.resolvedDisplay(base: snapshot, from: state).snapshot
    }

    private static func mapDisplayMode(_ mode: RimeDisplayMode) -> CompositionDisplayMode {
        switch mode {
        case .native: return .native
        case .canonical: return .canonical
        case .sourceCode: return .sourceCode
        case .sourceRendered: return .sourceRendered
        }
    }

    /// Composition display request: forwarded to the engine and evaluated on the serial queue against the actual
    /// layout, so candidates and spelling are produced together and the failure fallback also uses the actual
    /// layout. `InputSession` installs it for the actual layout; held until start and installed then. Default nil =
    /// a plain 26 layout produces no candidate probing/decoding.
    public var spellingDemand: (@Sendable () -> Bool)? {
        didSet { rime?.spellingDemand = spellingDemand }
    }

    // MARK: Composition spelling disambiguation (RimeBridge report/outcome → KeyboardCore value types)

    public func ambiguitySpellings() throws -> AmbiguitySpellingsReport? {
        guard let rime else { throw EngineBackendError.notReady }
        if shouldRouteToNativeIme() { return nil }
        guard let report = rime.ambiguitySpellings() else { return nil }
        let mode: AmbiguityLockMode = {
            switch report.lockMode {
            case .none: return .none
            case .tokenAlias: return .tokenAlias
            case .directToken: return .directToken
            case .prefixToken: return .prefixToken
            }
        }()
        return AmbiguitySpellingsReport(
            revisionInput: report.revisionInput,
            segment: report.segment.start..<report.segment.end,
            options: report.lockable,
            allSpellings: report.spellings,
            lockMode: mode,
            isComplete: report.complete,
            prefixOptions: report.prefixOptions,
            optionSemantics: report.optionSemantics,
            leadingOptions: report.leadingSpellings.compactMap { entry in
                entry.lockable
                    ? AmbiguitySpellingsReport.LeadingOption(spelling: entry.spelling, spanEnd: entry.spanEnd) : nil
            },
            continuationDelimiter: report.continuationDelimiter)
    }

    public func applyAmbiguitySpelling(
        expectedInput: String, segment: Range<Int>,
        option: String
    ) throws -> AmbiguityApplyOutcome {
        try requireAvailableInput()
        guard let rime else { throw EngineBackendError.notReady }
        let result = rime.applyAmbiguitySpelling(
            expectedInput: expectedInput, segmentStart: segment.lowerBound,
            segmentEnd: segment.upperBound, spelling: option)
        // Refresh the cached engine state so a following currentSnapshot() reflects
        // the rewrite (mirrors processKey; never commits).
        lastState = try Self.verifiedState(from: rime)
        return Self.mapOutcome(result)
    }

    public func restoreAmbiguitySpelling(
        expectedInput: String, segment: Range<Int>,
        expectedOption: String,
        reducedCode: String
    ) throws -> AmbiguityApplyOutcome {
        try requireAvailableInput()
        guard let rime else { throw EngineBackendError.notReady }
        let result = rime.restoreAmbiguitySpelling(
            expectedInput: expectedInput, segmentStart: segment.lowerBound,
            segmentEnd: segment.upperBound, expectedSpelling: expectedOption,
            reducedCode: reducedCode)
        lastState = try Self.verifiedState(from: rime)
        return Self.mapOutcome(result)
    }

    static func mapOutcome(_ result: RimeAmbiguityApplyResult) -> AmbiguityApplyOutcome {
        switch result {
        case .applied: return .applied
        case .stale: return .stale
        case .unsupported: return .unsupported
        case .invalid: return .invalid
        case .failed: return .failed
        case .failedRollbackUnverified: return .failedRollbackUnverified
        }
    }
}
