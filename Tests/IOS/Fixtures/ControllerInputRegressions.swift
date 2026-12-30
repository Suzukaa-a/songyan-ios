import CandidateKit
import Foundation
import KeyboardCore
import LayoutKit
import OSLog

// Compile the unmodified controller body outside UIKit. These enums contain only
// the host traits it reads; neither input state nor controller behavior is stubbed.
public enum UIKeyboardType {
    case `default`, asciiCapable, numbersAndPunctuation, URL, emailAddress, numberPad, decimalPad,
        asciiCapableNumberPad, phonePad, namePhonePad, twitter, webSearch
}
public enum UIReturnKeyType {
    case `default`, go, google, yahoo, search, join, next, route, send, done, emergencyCall, `continue`
}
public enum UIKeyboardAppearance { case `default`, dark, light }
public enum UITextAutocapitalizationType { case none, words, sentences, allCharacters }
enum KeyboardLifecycleDiagnostics { static func emit(_ event: String, _ values: [String: String]) {} }
enum KeyboardStallReport { static func begin(_ kind: String) -> () -> Void { {} } }
extension Logger {
    static let keyboardController = Logger(subsystem: "app.songyan.ime", category: "KeyboardController")
}

// The controller downcasts to the iOS backend to reach native-only operations.
// ProbeEngine drives the real InputSession without activating that middleware.
class RimeBackend: EngineBackend {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var lastErrorText: String?
    var optionPersistenceError: Error?
    var onOptionPersistenceCompleted: (@MainActor (Error?) -> Void)?
    var onNativePrediction: (@MainActor @Sendable () -> Void)?
    let isNativeImeMiddlewareActive = false
    func consumeAmountKey(_ byte: UInt8) -> Bool { false }
    let lastNativeImeSnapshot: NativeImeSnapshot? = nil
    let availableSchemas: [KeyboardSchemaDescriptor] = []
    func setNativeImeContextLeft(_ text: String) {}
    func setNativeImePrivacy(_ enabled: Bool) {}
    @discardableResult func bumpNativeImeGenerationHint() -> UInt64 { 0 }
    @discardableResult func bindUserActionToDisplayedNativeGeneration() -> UInt64 { 0 }
    func nativeImeLockSyllable(_ spelling: String, spanStart: Int, spanEnd: Int) -> NativeImeSnapshot? { nil }
    var statusSummary: String { "fixture" }
    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws {}
    func processKey(_ keyValue: String) throws -> EngineSnapshot { EngineSnapshot() }
    func selectCandidate(_ index: Int) throws -> EngineSnapshot { EngineSnapshot() }
    func nextPage() throws -> EngineSnapshot { EngineSnapshot() }
    func previousPage() throws -> EngineSnapshot { EngineSnapshot() }
    func currentSnapshot() -> EngineSnapshot { EngineSnapshot() }
    func shutdown() {}
}

final class ProbeEngine: EngineBackend {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var statusSummary: String { "fixture" }
    var state = EngineSnapshot()
    var selectedAbsolute: Int?
    var probeGate: DispatchSemaphore?
    private let lock = NSLock()
    private var didStartProbe = false
    private var queriedPrefixes: [String] = []
    var probeStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didStartProbe
    }
    var prefixes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return queriedPrefixes
    }
    var supportsReadOnlyBrowsing: Bool { true }
    /// Puts this code key into a real composing state (default nil = every key commits directly, leaving other cases unaffected).
    var composingCode: String?
    /// When set, a composition started by `composingCode` offers this one candidate.
    var composingCandidate: String?
    /// When set, this code key is committed directly by the schema and never composes.
    var directCommitCode: String?
    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws { state.schemaID = schemaID }
    func processKey(_ keyValue: String) throws -> EngineSnapshot {
        if keyValue == "Esc" {
            state.isPrediction = false
            state.candidates = []
            return state
        }
        // Real engine semantics: confirm (newline) ends the composition and commits its content. Without this,
        // `commitComposition` would correctly refuse later direct input because "the composition is still open" -
        // which is an incomplete fixture, not a production defect.
        if keyValue == "\n", state.isComposing {
            var confirmed = EngineSnapshot(committed: state.preedit)
            confirmed.schemaID = state.schemaID
            var cleared = EngineSnapshot()
            cleared.schemaID = state.schemaID
            state = cleared
            return confirmed
        }
        if let composingCode, keyValue == composingCode {
            var composing = state
            composing.isComposing = true
            composing.preedit = keyValue
            composing.rawInput = keyValue
            composing.committed = ""
            if let composingCandidate {
                composing.candidates = [Candidate(index: 0, text: composingCandidate)]
                composing.highlightedIndex = 0
                composing.pageSize = 1
            }
            state = composing
            return composing
        }
        // A schema may commit an ordinary letter itself instead of starting a composition.
        if let directCommitCode, keyValue == directCommitCode {
            var confirmed = EngineSnapshot(committed: keyValue)
            confirmed.schemaID = state.schemaID
            var cleared = EngineSnapshot()
            cleared.schemaID = state.schemaID
            state = cleared
            return confirmed
        }
        // Engine backspace deletes the composition's last code; it never deletes host text.
        if keyValue == "\u{08}" {
            var result = state
            if result.isComposing {
                result.preedit = String(result.preedit.dropLast())
                result.rawInput = result.preedit
                result.candidates = result.preedit.isEmpty ? [] : [Candidate(index: 0, text: result.preedit)]
                result.highlightedIndex = result.preedit.isEmpty ? -1 : 0
                result.isComposing = !result.preedit.isEmpty
                if !result.isComposing {
                    result.pageSize = 0
                }
            }
            result.committed = ""
            state = result
            return result
        }
        var result = state
        result.committed = keyValue
        return result
    }

    /// A real engine clears the composition unconditionally; the demo default would leave this
    /// fixture's state composing.
    func cancelComposition() throws -> EngineSnapshot {
        let schema = state.schemaID
        state = EngineSnapshot()
        state.schemaID = schema
        return state
    }
    func selectCandidate(_ index: Int) throws -> EngineSnapshot { try selectCandidateAbsolute(index) }
    func selectCandidateAbsolute(_ index: Int) throws -> EngineSnapshot {
        selectedAbsolute = index
        var result = EngineSnapshot(committed: "c\(index)")
        result.schemaID = state.schemaID
        state = EngineSnapshot()
        return result
    }
    func readCandidates(fromIndex: Int, count: Int) throws -> [Candidate] {
        Array(fromIndex..<min(5, fromIndex + count)).enumerated().map {
            Candidate(index: $0.offset, text: "c\($0.element)")
        }
    }
    func wordCompletionSchemas(sourceSchemaID: String) throws -> [String] {
        lock.lock()
        didStartProbe = true
        lock.unlock()
        if let probeGate { precondition(probeGate.wait(timeout: .now() + 5) == .success) }
        return ["english"]
    }
    func wordCompletions(prefix: String, schemaID: String, limit: Int) throws -> [String]? {
        lock.lock()
        queriedPrefixes.append(prefix)
        lock.unlock()
        return prefix == "th" ? ["the", "this"] : [prefix + "word", prefix + "words"]
    }
    func nextPage() throws -> EngineSnapshot { state }
    func previousPage() throws -> EngineSnapshot { state }
    func currentSnapshot() -> EngineSnapshot { state }
    func shutdown() {}
}

/// A keypad composition with no schema display value: the field shows the engine-proven
/// reading of the highlighted candidate, which this engine counts.
final class KeypadReadingEngine: EngineBackend, @unchecked Sendable {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var statusSummary: String { "fixture" }
    private let lock = NSLock()
    private var input = ""
    private var reads: [String] = []
    var readCount: Int { lock.withLock { reads.count } }
    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws {}
    func processKey(_ keyValue: String) throws -> EngineSnapshot {
        lock.withLock { input += keyValue }
        return currentSnapshot()
    }
    func selectCandidate(_ index: Int) throws -> EngineSnapshot { currentSnapshot() }
    func nextPage() throws -> EngineSnapshot { currentSnapshot() }
    func previousPage() throws -> EngineSnapshot { currentSnapshot() }
    func currentSnapshot() -> EngineSnapshot {
        let input = lock.withLock { self.input }
        return EngineSnapshot(
            candidates: [Candidate(index: 0, text: "字\(input.count)")], preedit: input, rawInput: input,
            isComposing: !input.isEmpty, highlightedIndex: 0)
    }
    func verifiedHighlightedReading(
        absoluteIndex: Int, expectedText: String, physicalLayoutEligible: Bool
    ) throws -> String? {
        lock.withLock { reads.append(expectedText) }
        return "zi" + String(expectedText.dropFirst())
    }
    func shutdown() {}
}

/// Configurable fake engine for exercising English typo fallback hops on EngineOpQueue.
final class TypoProbeEngine: EngineBackend, @unchecked Sendable {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var statusSummary: String { "fixture" }
    var state = EngineSnapshot()
    private let lock = NSLock()
    var exactResponses: [String: [String]] = [:]
    var bucketResponses: [String: [String]] = [:]
    var pauseOnQueryIndex: Int?
    var queryReleaseGate: DispatchSemaphore?
    var perQueryDelaySeconds: TimeInterval = 0
    private var pausedAtQuery = false
    private var recordedPrefixes: [String] = []

    var prefixes: [String] { lock.withLock { recordedPrefixes } }
    var queryCount: Int { lock.withLock { recordedPrefixes.count } }
    var queryPaused: Bool { lock.withLock { pausedAtQuery } }

    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws { state.schemaID = schemaID }
    func processKey(_ keyValue: String) throws -> EngineSnapshot { state }
    func selectCandidate(_ index: Int) throws -> EngineSnapshot { state }
    func nextPage() throws -> EngineSnapshot { state }
    func previousPage() throws -> EngineSnapshot { state }
    func currentSnapshot() -> EngineSnapshot { state }
    func wordCompletionSchemas(sourceSchemaID: String) throws -> [String] { ["english"] }
    func wordCompletions(prefix: String, schemaID: String, limit: Int) throws -> [String]? {
        if prefix == "th" {
            let custom = lock.withLock { exactResponses["th"] }
            if custom == nil { return ["the", "this"] }
        }
        let (shouldPause, releaseGate, delay, response):
            (
                Bool, DispatchSemaphore?, TimeInterval, [String]
            ) = lock.withLock {
                recordedPrefixes.append(prefix)
                let idx = recordedPrefixes.count
                let pause = pauseOnQueryIndex == idx
                if pause { pausedAtQuery = true }
                let result: [String]
                if let exact = exactResponses[prefix] {
                    result = exact
                } else if limit == EnglishTypoSuggestions.prefixBucketLimit, let bucket = bucketResponses[prefix] {
                    result = bucket
                } else {
                    result = []
                }
                return (pause, queryReleaseGate, perQueryDelaySeconds, result)
            }
        if shouldPause, let releaseGate {
            precondition(releaseGate.wait(timeout: .now() + 5) == .success, "timed out waiting for release gate")
        }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        return response
    }
    func shutdown() {}
}

/// Commits exactly the candidate text the front end renders at that index. ProbeEngine answers
/// every selection with a synthetic "c<index>", so it cannot show whether a stale tap commits a
/// word the user never saw.
final class SelectionEngine: EngineBackend {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var statusSummary: String { "fixture" }
    private var candidates: [String]
    private let pageSize: Int
    private var pageIndex = 0
    private var rawInput = "x"
    private var state = EngineSnapshot()
    var nextCandidatesOnCode: [String]?

    init(candidates: [String], pageSize: Int = 2) {
        self.candidates = candidates
        self.pageSize = pageSize
        publish()
    }

    /// A new engine result for the running composition. The front end has not re-rendered yet.
    func replaceCandidates(_ texts: [String]) {
        candidates = texts
        pageIndex = 0
        publish()
    }

    var visibleTexts: [String] { state.candidates.map(\.text) }

    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws {}
    func processKey(_ keyValue: String) throws -> EngineSnapshot {
        rawInput += keyValue
        if let nextCandidatesOnCode { candidates = nextCandidatesOnCode }
        publish()
        return state
    }

    func selectCandidate(_ index: Int) throws -> EngineSnapshot {
        try commit(absolute: pageIndex * pageSize + index)
    }

    func selectCandidateAbsolute(_ index: Int) throws -> EngineSnapshot { try commit(absolute: index) }

    func nextPage() throws -> EngineSnapshot {
        let next = pageIndex + 1
        guard next * pageSize < candidates.count else { return state }
        pageIndex = next
        publish()
        return state
    }

    func previousPage() throws -> EngineSnapshot {
        guard pageIndex > 0 else { return state }
        pageIndex -= 1
        publish()
        return state
    }

    func currentSnapshot() -> EngineSnapshot { state }
    var supportsReadOnlyBrowsing: Bool { true }

    /// Read by offset like the real engine: never moves the page or the highlight.
    func readCandidates(fromIndex: Int, count: Int) throws -> [Candidate] {
        guard fromIndex < candidates.count else { return [] }
        return (fromIndex..<min(candidates.count, fromIndex + count)).map {
            Candidate(index: $0 - fromIndex, text: candidates[$0])
        }
    }

    func shutdown() {}

    private func publish() {
        let start = pageIndex * pageSize
        let page = start < candidates.count ? Array(candidates[start..<min(candidates.count, start + pageSize)]) : []
        state = EngineSnapshot(
            candidates: page.enumerated().map { Candidate(index: $0.offset, text: $0.element) },
            preedit: rawInput, rawInput: rawInput, isComposing: !page.isEmpty,
            highlightedIndex: page.isEmpty ? -1 : 0,
            pageIndex: pageIndex, pageSize: pageSize,
            isLastPage: start + pageSize >= candidates.count)
    }

    /// Real engine semantics: the chosen candidate commits its own text and the composition ends.
    /// The stored snapshot must not keep that commit, or a later refresh would deliver it again.
    private func commit(absolute index: Int) throws -> EngineSnapshot {
        guard candidates.indices.contains(index) else {
            throw EngineBackendError.operationFailed("no candidate at \(index)")
        }
        let committed = candidates[index]
        candidates = []
        pageIndex = 0
        state = EngineSnapshot()
        return EngineSnapshot(committed: committed)
    }
}

/// Holds code-key work until the test runs it: a deterministic stand-in for the production
/// engine queue, so a first key is provably still decoding while the next action is handled.
/// Appends letters and deletes the last one, like the engine at the end of a composition.
final class LetterEngine: EngineBackend {
    let kind: EngineBackendKind = .demoSimulator("controller-regression")
    var statusSummary: String { "fixture" }
    private(set) var input = ""
    var caretAtEnd = true
    private var schemaID = "songyan_quanpin"
    func setup(sharedDirectory: URL, userDirectory: URL) throws {}
    func selectSchema(_ schemaID: String) throws { self.schemaID = schemaID }
    func processKey(_ keyValue: String) throws -> EngineSnapshot {
        if keyValue == "\u{08}" { input = String(input.dropLast()) } else { input += keyValue }
        return currentSnapshot()
    }
    func selectCandidate(_ index: Int) throws -> EngineSnapshot { currentSnapshot() }
    func nextPage() throws -> EngineSnapshot { currentSnapshot() }
    func previousPage() throws -> EngineSnapshot { currentSnapshot() }
    func currentSnapshot() -> EngineSnapshot {
        var state = EngineSnapshot(preedit: input, rawInput: input, isComposing: !input.isEmpty)
        state.schemaID = schemaID
        state.preeditCaretByte = caretAtEnd ? input.utf8.count : 0
        return state
    }
    func shutdown() {}
}

final class ManualQueue: EngineWorkQueue {
    private(set) var queued: [@Sendable () -> Void] = []
    func async(_ work: @escaping @Sendable () -> Void) { queued.append(work) }
    func runAll() {
        while !queued.isEmpty { queued.removeFirst()() }
    }
}

@main struct ControllerInputChecks {
    @MainActor static func eventually(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<500 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        preconditionFailure(message)
    }

    /// The first ordinary letter of a plain composition decodes on the engine queue: the tap
    /// returns before the backend runs, the field echoes the letter, and every non-code action
    /// settles the key first so it acts on the real state. A schema may also commit the letter
    /// directly (no composition at all), which the same actions must handle.
    @MainActor static func firstKeyDeferred() async {
        // 1. The schema starts a composition with one candidate: space confirms it, no literal space.
        do {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            engine.composingCandidate = "你"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            var marks: [MarkedComposition?] = []
            controller.onMarkedComposition = { marks.append($0) }

            controller.handle(.code("n"))
            precondition(controller.session.pendingCodes == ["n"], "the first key must still be decoding")
            precondition(!controller.snapshot.isComposing, "no engine result is applied before the queue runs")
            await eventually("the pending first key was never echoed") { marks.last??.text == "n" }

            controller.handle(.space)
            precondition(commits == ["c0"], "space must confirm the candidate, not type a space: \(commits)")
            queue.runAll()
            await eventually("the stopped batch must not apply twice") { commits == ["c0"] }
            controller.retire()
        }

        // 2. Return on a plain composition commits the raw composition, never a newline.
        do {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            engine.composingCandidate = "你"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            controller.handle(.enter)
            precondition(commits == ["n"], "return commits the raw composition, never a newline: \(commits)")
            queue.runAll()
            await eventually("the stopped batch must not apply twice") { commits == ["n"] }
            controller.retire()
        }

        // 3. Backspace on a decoding first letter deletes the composition in the engine, never host text.
        do {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var hostDeletes = 0
            controller.onRequestDeleteBackward = { hostDeletes += 1 }
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            controller.handle(.backspace)
            precondition(hostDeletes == 0, "a decoding first letter must not delete host text")
            precondition(commits.isEmpty)
            precondition(!controller.snapshot.isComposing)
            queue.runAll()
            await eventually("the stopped batch must not apply") { !controller.snapshot.isComposing }
            controller.retire()
        }

        // 4. A schema that commits the letter directly: space appends a real space, backspace
        //    deletes the committed character from the host, Return types a newline, toggle commits
        //    nothing extra.
        do {
            let engine = ProbeEngine()
            engine.directCommitCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            precondition(controller.session.pendingCodes == ["n"], "the first key must still be decoding")
            controller.handle(.space)
            precondition(commits == ["n", " "], "a directly committed first letter still gets a space: \(commits)")
            queue.runAll()
            controller.retire()
        }
        do {
            let engine = ProbeEngine()
            engine.directCommitCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var hostDeletes = 0
            controller.onRequestDeleteBackward = { hostDeletes += 1 }
            controller.handle(.code("n"))
            controller.handle(.backspace)
            precondition(hostDeletes == 1, "the directly committed letter must be deleted from the host")
            precondition(!controller.snapshot.isComposing, "an idle engine must not be asked to compose")
            queue.runAll()
            controller.retire()
        }
        do {
            let engine = ProbeEngine()
            engine.directCommitCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            controller.handle(.enter)
            precondition(
                commits == ["n", "\n"], "return types a newline after a directly committed letter: \(commits)")
            queue.runAll()
            controller.retire()
        }
        do {
            let engine = ProbeEngine()
            engine.directCommitCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            controller.toggleInputMode()
            precondition(
                commits == ["n"], "toggle must not confirm or re-commit a directly committed letter: \(commits)")
            precondition(controller.inputMode == .english)
            queue.runAll()
            controller.retire()
        }

        // 5. Cancelling pending keys clears their echo; a real composition echo survives it.
        do {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var marks: [MarkedComposition?] = []
            controller.onMarkedComposition = { marks.append($0) }
            var commits: [String] = []
            controller.onDispatchCommit = {
                commits.append($0)
                return true
            }
            controller.handle(.code("n"))
            await eventually("the pending first key was never echoed") { marks.last??.text == "n" }
            controller.session.cancelPendingCodes()
            await eventually("cancelling must clear the pending-only echo") { marks.last! == nil }
            queue.runAll()
            precondition(commits.isEmpty, "a cancelled first key never commits")
            precondition(controller.snapshot.rawInput.isEmpty && !controller.snapshot.isComposing)
            controller.retire()
        }
        do {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var marks: [MarkedComposition?] = []
            controller.onMarkedComposition = { marks.append($0) }
            controller.handle(.code("n"))
            queue.runAll()
            await eventually("the first key did not land as a composition") { controller.snapshot.isComposing }
            controller.handle(.code("i"))
            precondition(controller.session.pendingCodes == ["i"])
            controller.session.cancelPendingCodes()
            await eventually("the composition echo must survive the cancel") {
                marks.last??.text == "n" && controller.snapshot.isComposing
            }
            controller.retire()
        }
    }

    /// Delete inside a landed composition goes to the engine queue; the decision between an
    /// engine and a host delete is the same as with a synchronous engine, also mid-burst.
    @MainActor static func compositionDeleteOffMain() async {
        func composing() async -> (KeyboardController, ManualQueue, () -> Int) {
            let engine = ProbeEngine()
            engine.composingCode = "n"
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var hostDeletes = 0
            controller.onRequestDeleteBackward = { hostDeletes += 1 }
            controller.handle(.code("n"))
            queue.runAll()
            await eventually("the first key did not land as a composition") { controller.snapshot.isComposing }
            return (controller, queue, { hostDeletes })
        }
        do {
            let (controller, queue, hostDeletes) = await composing()
            controller.handle(.backspace)
            precondition(controller.snapshot.isComposing, "the engine delete runs on the engine queue")
            precondition(hostDeletes() == 0, "a composition delete never deletes host text")
            queue.runAll()
            await eventually("the queued delete must land") { !controller.snapshot.isComposing }
            precondition(hostDeletes() == 0)
            controller.handle(.backspace)
            precondition(hostDeletes() == 1, "with the composition gone the host deletes")
            controller.retire()
        }
        do {
            let (controller, queue, hostDeletes) = await composing()
            controller.handle(.backspace)
            controller.handle(.backspace)
            precondition(!controller.snapshot.isComposing, "the second press settles the first delete")
            precondition(hostDeletes() == 1, "the second press deletes host text once: \(hostDeletes())")
            queue.runAll()
            try? await Task.sleep(nanoseconds: 20_000_000)
            precondition(hostDeletes() == 1 && !controller.snapshot.isComposing, "nothing lands twice")
            controller.retire()
        }
    }

    /// A key batch reads the highlighted reading in its own engine hop, so the field gets the
    /// reading with the decoded composition, without a second engine hop per key.
    @MainActor static func keypadReadingInTheBatchHop() async {
        let engine = KeypadReadingEngine()
        let controller = KeyboardController(engine: engine)
        controller.session.compactSpellingLayout = true
        let queue = ManualQueue()
        controller.session.codeKeyQueue = queue
        controller.session.codeBatchReadsHighlightedReading = true
        var marks: [MarkedComposition?] = []
        controller.onMarkedComposition = { marks.append($0) }
        controller.handle(.code("6"))
        await eventually("the first key's reading must land") { controller.highlightedReading == "zi1" }
        precondition(engine.readCount == 1)
        controller.handle(.code("4"))
        precondition(controller.session.pendingCodes == ["4"])
        queue.runAll()
        precondition(engine.readCount == 2, "the batch reads the reading with its decode")
        await eventually("the batch must land with its reading") { controller.highlightedReading == "zi2" }
        precondition(controller.highlightedReadInFlight == nil, "nothing is left to read")
        precondition(marks.last??.text.isEmpty == false, "the field shows the composition at once")
        try? await Task.sleep(nanoseconds: 50_000_000)
        precondition(engine.readCount == 2, "no second engine hop for the same snapshot: \(engine.readCount)")
        controller.retire()
    }

    @MainActor static func markedEchoIsNotCommittedContext() async {
        final class ContextBackend: RimeBackend {
            var left = ""
            let probe = ProbeEngine()
            override func setNativeImeContextLeft(_ text: String) { left = text }
            override func processKey(_ keyValue: String) throws -> EngineSnapshot {
                try probe.processKey(keyValue)
            }
            override func currentSnapshot() -> EngineSnapshot { probe.state }
        }

        let engine = ContextBackend()
        engine.probe.composingCode = "n"
        let controller = KeyboardController(engine: engine)
        let queue = ManualQueue()
        controller.session.codeKeyQueue = queue
        var marked: MarkedComposition?
        controller.onMarkedComposition = { marked = $0 }
        func refresh(_ text: String, secure: Bool = false) {
            controller.updateHostTraits(
                keyboardType: .default, returnKeyType: .default, keyboardAppearance: .default,
                beforeCursor: text, isSecureTextEntry: secure)
        }

        let prefix = "今天开会。"
        refresh(prefix)
        controller.handle(.code("n"))
        await eventually("the pending spelling must reach the host") { marked?.text == "n" }
        refresh(prefix + "n")
        precondition(engine.left == prefix, "a pending mark must not change the candidate context")
        queue.runAll()
        await eventually("the first key must finish decoding") { controller.snapshot.isComposing }
        refresh(prefix)
        refresh(prefix + "n")
        precondition(engine.left == prefix, "an active mark must not change the candidate context")
        refresh("", secure: true)
        precondition(engine.left.isEmpty, "secure fields must clear context even while composing")
        controller.retire()
    }

    @MainActor static func changingPrivacyClearsInput() {
        let engine = ProbeEngine()
        engine.composingCode = "n"
        let controller = KeyboardController(engine: engine)
        defer { controller.retire() }
        let queue = ManualQueue()
        controller.session.codeKeyQueue = queue
        func setSecure(_ enabled: Bool) {
            controller.updateHostTraits(
                keyboardType: .default, returnKeyType: .default, keyboardAppearance: .default,
                beforeCursor: "", isSecureTextEntry: enabled)
        }
        controller.handle(.code("n"))
        setSecure(true)
        queue.runAll()
        controller.session.settlePendingCodes()
        precondition(!controller.snapshot.isComposing, "queued letters belong to the previous field")
        controller.handle(.code("n"))
        controller.session.settlePendingCodes()
        setSecure(true)
        precondition(controller.snapshot.isComposing, "refreshing the same field preserves the spelling")
        setSecure(false)
        precondition(!controller.snapshot.isComposing, "a private spelling must not outlive the field")
    }

    @MainActor static func pendingFirstKeyFallback() async {
        let engine = ProbeEngine()
        engine.composingCode = "n"
        let controller = KeyboardController(engine: engine)
        let queue = ManualQueue()
        controller.session.codeKeyQueue = queue
        controller.updateHostTraits(
            keyboardType: .default, returnKeyType: .search, keyboardAppearance: .default,
            enablesReturnKeyAutomatically: true, documentIsEmpty: true)
        precondition(!controller.isReturnKeyEnabled)
        controller.handle(.code("n"))
        precondition(controller.isReturnKeyEnabled, "a pending first letter enables confirmation")
        await eventually("the keyboard must show a pending first letter without a host outlet") {
            controller.keyboardCompositionFallback?.text == "n"
        }
        controller.session.cancelPendingCodes()
        precondition(!controller.isReturnKeyEnabled, "cancelling the pending letter disables empty-field Search")
        precondition(controller.keyboardCompositionFallback == nil, "cancel must remove the fallback echo")
        queue.runAll()
        controller.retire()
    }

    @MainActor static func letters(ascii: Bool) {
        let engine = ProbeEngine()
        engine.state.isAsciiMode = ascii
        let controller = KeyboardController(engine: engine)
        if !ascii { controller.setInputMode(.english) }
        var commits: [String] = []
        var accepts = true
        controller.onDispatchCommit = { text in
            if accepts { commits.append(text) }
            return accepts
        }
        controller.handleShiftTap()
        controller.handle(.letterVariant("á"))
        precondition(commits == ["Á"] && controller.shiftState == .off, "variant must consume once")
        controller.handle(.code("b"))
        precondition(commits.last == "b")
        controller.handleShiftDoubleTap()
        controller.handle(.letterVariant("é"))
        precondition(commits.last == "É" && controller.shiftState == .locked)
        controller.handleShiftTap()
        controller.handleShiftTap()
        accepts = false
        controller.handle(.letterVariant("á"))
        precondition(controller.shiftState == .once, "refused variant must keep shift")
        controller.handle(.code("a"))
        precondition(controller.shiftState == .once, "refused ordinary letter must keep shift")
        accepts = true
        controller.handle(.literal("á"))
        precondition(commits.last == "á" && controller.shiftState == .once, "DIY literal stays verbatim")
        controller.handle(.letterVariant("1"))
        precondition(controller.shiftState == .once)
        controller.handle(.letterVariant("á"))
        precondition(commits.last == "Á" && controller.shiftState == .off)
        controller.updateHostTraits(
            keyboardType: .default, returnKeyType: .default,
            keyboardAppearance: .default, autocapitalizationType: .allCharacters, beforeCursor: "word")
        controller.handle(.letterVariant("é"))
        controller.handle(.code("b"))
        precondition(
            commits.suffix(2) == ["É", "B"] && controller.shiftState == .once,
            "allCharacters re-arms after both input routes")
        controller.retire()
    }

    /// Repeated taps of the idle first key rotate through symbols (nine-key, "item 4 onward").
    ///
    /// Real contract (everything goes through production `cycleT9Punctuation(symbols:)`; its logic is not copied):
    /// 1. On an empty field the first tap inserts item 1;
    /// 2. A second tap within 0.8 s with the document context unchanged -> **replaces** the previous item with the next, cycling back to item 1;
    /// 3. While composing, the call returns false (the first key is still a segment delimiter, not taken over by rotation);
    /// 4. After retirement it returns false (no more document writes).
    @MainActor static func punctuationCycle() {
        let engine = ProbeEngine()
        let controller = KeyboardController(engine: engine)
        var document = ""
        var commits: [String] = []
        // Host semantics: an accepted commit really enters the document, so the context read-back sees it.
        controller.onDispatchCommit = { text in
            commits.append(text)
            document += text
            return true
        }
        controller.onReadDocumentContext = { document }
        controller.onReplaceLiteralSuffix = { expected, old, new in
            // Production semantics: replacement is allowed only while the document suffix still equals expected.
            guard document.hasSuffix(expected), document.hasSuffix(old) else { return false }
            document.removeLast(old.count)
            document += new
            return true
        }
        let symbols = ["！", "、", "…"]

        precondition(controller.cycleT9Punctuation(symbols: symbols), "empty field must insert the first symbol")
        precondition(document == "！" && commits == ["！"], "first tap inserts symbols[0]")

        precondition(controller.cycleT9Punctuation(symbols: symbols), "second tap must advance")
        precondition(document == "、", "second tap must replace, not append: \(document)")
        precondition(controller.cycleT9Punctuation(symbols: symbols), "third tap must advance")
        precondition(document == "…", "third tap: \(document)")
        precondition(controller.cycleT9Punctuation(symbols: symbols), "fourth tap must wrap")
        precondition(document == "！", "cycle must wrap to the first symbol: \(document)")

        // Empty order: nothing may be inserted, and it must not crash.
        precondition(!controller.cycleT9Punctuation(symbols: []), "empty order must be refused")
        precondition(document == "！")

        // While composing: the first key is still a delimiter and rotation must not take over (enter composing via the real engine, without changing controller visibility).
        engine.composingCode = "n"
        controller.handle(.code("n"))
        precondition(controller.snapshot.isComposing, "fixture must be composing")
        precondition(!controller.cycleT9Punctuation(symbols: symbols), "composing must refuse the cycle")
        precondition(document == "！", "composing must not write the document")
        engine.composingCode = nil

        controller.retire()
        precondition(!controller.cycleT9Punctuation(symbols: symbols), "retired controller must refuse")
    }

    /// The "1" selected by long-pressing the first key goes through a **plain literal action** and does not take part in rotation.
    ///
    /// The panel branches on the selected cap (rotation only when `selected == cap`), so what actually runs when the finger lifts after a long-press on 1
    /// is `handleDefinitionAction(.literal("1"))` -> `handleKey` -> one ordinary commit.
    /// This pins that semantics with a real controller:
    /// 1. Idle long-press 1 = insert `1`, and does **not** replace/advance any rotation item;
    /// 2. The rotation pointer is unaffected by the long-press: a short tap right after still starts from item 1;
    /// 3. Long-press 1 while composing = commit the composition first, then insert `1` (existing commit semantics; not a delimiter, not rotation).
    @MainActor static func firstKeyLongPressInsertsOne() {
        let engine = ProbeEngine()
        let controller = KeyboardController(engine: engine)
        var document = ""
        var commits: [String] = []
        controller.onDispatchCommit = { text in
            commits.append(text)
            document += text
            return true
        }
        controller.onReadDocumentContext = { document }
        controller.onReplaceLiteralSuffix = { expected, old, new in
            guard document.hasSuffix(expected), document.hasSuffix(old) else { return false }
            document.removeLast(old.count)
            document += new
            return true
        }
        let symbols = ["！", "、", "…"]

        // Long-press 1: plain literal commit.
        controller.handle(.literal("1"))
        precondition(document == "1", "long press 1 must insert the digit: \(document)")
        precondition(commits == ["1"], "exactly one commit: \(commits)")

        // The rotation pointer is unaffected by the long-press: a short tap right after is still item 1 (replace, not advance).
        precondition(controller.cycleT9Punctuation(symbols: symbols), "cycle after long press")
        precondition(
            document == "1！", "a short tap inserts from item 1 and does not continue the long-press: \(document)")
        precondition(controller.cycleT9Punctuation(symbols: symbols), "second short tap advances")
        precondition(document == "1、", "second short tap replaces: \(document)")

        // Long-press 1 while composing: commit the composition first (existing semantics), then insert 1; no delimiter, no rotation.
        let engine2 = ProbeEngine()
        engine2.composingCode = "n"
        let composing = KeyboardController(engine: engine2)
        var composingDocument = ""
        composing.onDispatchCommit = { text in
            composingDocument += text
            return true
        }
        composing.onReadDocumentContext = { composingDocument }
        composing.onReplaceLiteralSuffix = { expected, old, new in
            guard composingDocument.hasSuffix(expected), composingDocument.hasSuffix(old) else { return false }
            composingDocument.removeLast(old.count)
            composingDocument += new
            return true
        }
        composing.handle(.code("n"))
        precondition(composing.snapshot.isComposing, "fixture must be composing")
        let beforeDigits = composingDocument
        precondition(
            !composing.cycleT9Punctuation(symbols: symbols),
            "a short tap while composing is still a delimiter: rotation must refuse")
        precondition(composingDocument == beforeDigits, "rotation while composing must not write the document")
        composing.handle(.literal("1"))
        precondition(
            composingDocument.hasSuffix("1"),
            "long-press 1 while composing must still insert the digit: \(composingDocument)")
        precondition(
            !composingDocument.hasSuffix("'"),
            "long-press 1 must never be treated as a delimiter: \(composingDocument)")
        composing.retire()
        controller.retire()
    }

    @MainActor static func probeWhileTyping() async {
        let engine = ProbeEngine()
        engine.state.schemaID = "source"
        let gate = DispatchSemaphore(value: 0)
        engine.probeGate = gate
        let controller = KeyboardController(engine: engine)
        controller.onDispatchCommit = { _ in true }
        controller.setInputMode(.english)
        await eventually("probe never started") { engine.probeStarted }
        controller.handle(.code("h"))
        controller.handle(.code("e"))
        precondition(controller.englishSuggestions.isEmpty)
        gate.signal()
        await eventually("probe completion did not query the current word") {
            controller.englishSuggestions == ["heword", "hewords"]
        }
        precondition(engine.prefixes == ["th", "he"], "query the current word once")
        controller.retire()
    }

    @MainActor static func probeAfterLeavingABC() async {
        let engine = ProbeEngine()
        engine.state.schemaID = "source"
        let gate = DispatchSemaphore(value: 0)
        engine.probeGate = gate
        let controller = KeyboardController(engine: engine)
        controller.onDispatchCommit = { _ in true }
        controller.setInputMode(.english)
        await eventually("probe never started") { engine.probeStarted }
        controller.handle(.code("h"))
        controller.setInputMode(.chinese)
        gate.signal()
        await eventually("probe did not finish") { controller.englishSuggestionsSupported == true }
        precondition(
            controller.englishSuggestions.isEmpty && engine.prefixes == ["th"],
            "late probe must not query the abandoned word")
        controller.retire()
    }

    @MainActor static func englishTypoCooperativeHopsAndInterleaving() async {
        let engine = TypoProbeEngine()
        engine.state.schemaID = "source"
        engine.perQueryDelaySeconds = 0.002
        let controller = KeyboardController(engine: engine)
        controller.onDispatchCommit = { _ in true }
        controller.setInputMode(.english)
        await eventually("typo probe capability check did not finish") {
            controller.englishSuggestionsSupported == true
        }

        // Baseline: a single uninterruptible 30-query block on EngineOpQueue.
        final class WaitMetrics: @unchecked Sendable {
            private let lock = NSLock()
            private var monolithicWait: TimeInterval = 0
            private var cooperativeWait: TimeInterval = 0
            private var queriesAtInteractive = 0

            func setMonolithicWait(_ value: TimeInterval) {
                lock.withLock { monolithicWait = value }
            }

            func recordCooperative(queries: Int, wait: TimeInterval) {
                lock.withLock {
                    queriesAtInteractive = queries
                    cooperativeWait = wait
                }
            }

            func snapshot() -> (queries: Int, cooperativeWait: TimeInterval, monolithicWait: TimeInterval) {
                lock.withLock { (queriesAtInteractive, cooperativeWait, monolithicWait) }
            }
        }
        let metrics = WaitMetrics()
        await withCheckedContinuation { (baselineStarted: CheckedContinuation<Void, Never>) in
            EngineOpQueue.enqueue {
                baselineStarted.resume()
                for _ in 0..<29 {
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
        }
        let monolithicStart = CFAbsoluteTimeGetCurrent()
        await withCheckedContinuation { (baselineDone: CheckedContinuation<Void, Never>) in
            EngineOpQueue.enqueue {
                metrics.setMonolithicWait(CFAbsoluteTimeGetCurrent() - monolithicStart)
                baselineDone.resume()
            }
        }

        // Cooperative hops: pause on query #2 (first exact-edit probe in hop 1),
        // schedule an interactive EngineOpQueue.enqueue task, then release.
        let releaseGate = DispatchSemaphore(value: 0)
        engine.pauseOnQueryIndex = 2
        engine.queryReleaseGate = releaseGate
        for ch in "zxqvwk" {
            controller.handle(.code(String(ch)))
        }
        await eventually("typo probe hop never started") { engine.queryPaused }

        let cooperativeStart = CFAbsoluteTimeGetCurrent()
        await withCheckedContinuation { (interactiveDone: CheckedContinuation<Void, Never>) in
            EngineOpQueue.enqueue {
                metrics.recordCooperative(
                    queries: engine.queryCount,
                    wait: CFAbsoluteTimeGetCurrent() - cooperativeStart)
                interactiveDone.resume()
            }
            releaseGate.signal()
        }

        let measured = metrics.snapshot()
        precondition(
            measured.queries <= 3,
            "interactive task waited behind \(measured.queries) queries instead of interleaving between hops"
        )
        precondition(
            measured.cooperativeWait < measured.monolithicWait,
            "cooperative wait \(measured.cooperativeWait)s was not faster than monolithic \(measured.monolithicWait)s"
        )
        let expectedTotal = 1 + EnglishTypoSuggestions.exactEditProbes(for: "zxqvwk").count + 1
        await eventually("cooperative typo hops did not complete") { engine.queryCount == expectedTotal }
        controller.retire()
    }

    @MainActor static func englishTypoMidBatchCancellation() async {
        // 1. Superseding keystroke aborts remaining hops before the next probe runs.
        do {
            let engine = TypoProbeEngine()
            engine.state.schemaID = "source"
            engine.exactResponses["zxqvwka"] = ["zxqvwka"]
            let controller = KeyboardController(engine: engine)
            controller.onDispatchCommit = { _ in true }
            controller.setInputMode(.english)
            await eventually("capability probe did not finish") { controller.englishSuggestionsSupported == true }
            let releaseGate = DispatchSemaphore(value: 0)
            engine.pauseOnQueryIndex = 2
            engine.queryReleaseGate = releaseGate
            for ch in "zxqvwk" {
                controller.handle(.code(String(ch)))
            }
            await eventually("first typo probe did not start") { engine.queryPaused }
            controller.handle(.code("a"))
            releaseGate.signal()
            await eventually("replacement word did not publish") {
                controller.englishSuggestions == ["zxqvwka"]
            }
            precondition(
                engine.queryCount == 3 && engine.prefixes.last == "zxqvwka",
                "superseding keystroke must abort remaining typo probes: \(engine.prefixes)")
            controller.retire()
        }

        // 2. Switching to Chinese mode (releaseWordSession) aborts remaining hops immediately.
        do {
            let engine = TypoProbeEngine()
            engine.state.schemaID = "source"
            let controller = KeyboardController(engine: engine)
            controller.onDispatchCommit = { _ in true }
            controller.setInputMode(.english)
            await eventually("capability probe did not finish") { controller.englishSuggestionsSupported == true }
            let releaseGate = DispatchSemaphore(value: 0)
            engine.pauseOnQueryIndex = 2
            engine.queryReleaseGate = releaseGate
            for ch in "zxqvwk" {
                controller.handle(.code(String(ch)))
            }
            await eventually("first typo probe did not start") { engine.queryPaused }
            controller.setInputMode(.chinese)
            releaseGate.signal()
            try? await EngineOpQueue.async {}
            try? await Task.sleep(nanoseconds: 50_000_000)
            precondition(
                engine.queryCount == 2,
                "mode switch must abort remaining typo probes before the next probe runs: \(engine.prefixes)")
            controller.retire()
        }

        // 3. resetEnglishWord aborts remaining hops immediately.
        do {
            let engine = TypoProbeEngine()
            engine.state.schemaID = "source"
            let controller = KeyboardController(engine: engine)
            controller.onDispatchCommit = { _ in true }
            controller.setInputMode(.english)
            await eventually("capability probe did not finish") { controller.englishSuggestionsSupported == true }
            let releaseGate = DispatchSemaphore(value: 0)
            engine.pauseOnQueryIndex = 2
            engine.queryReleaseGate = releaseGate
            for ch in "zxqvwk" {
                controller.handle(.code(String(ch)))
            }
            await eventually("first typo probe did not start") { engine.queryPaused }
            controller.resetEnglishWord()
            releaseGate.signal()
            try? await EngineOpQueue.async {}
            try? await Task.sleep(nanoseconds: 50_000_000)
            precondition(
                engine.queryCount == 2,
                "resetEnglishWord must abort remaining typo probes before the next probe runs: \(engine.prefixes)")
            controller.retire()
        }
    }

    @MainActor static func englishTypoSuggestionsPreservedInSingleUpdate() async {
        let engine = TypoProbeEngine()
        engine.state.schemaID = "source"
        engine.exactResponses["because"] = ["because"]
        engine.exactResponses["world"] = ["world"]
        engine.bucketResponses["hel"] = ["hezo", "hello", "healed", "hell"]
        let controller = KeyboardController(engine: engine)
        controller.onDispatchCommit = { _ in true }
        controller.setInputMode(.english)
        await eventually("capability probe did not finish") { controller.englishSuggestionsSupported == true }

        // Pause mid-fallback on "helo" to confirm no partial intermediate suggestions publish.
        let releaseGate = DispatchSemaphore(value: 0)
        engine.pauseOnQueryIndex = 2
        engine.queryReleaseGate = releaseGate
        for ch in "helo" {
            controller.handle(.code(String(ch)))
        }
        await eventually("first typo probe for helo did not start") { engine.queryPaused }
        precondition(
            controller.englishSuggestions.isEmpty,
            "partial intermediate typo results must not publish while hops are running")
        releaseGate.signal()
        await eventually("bucket typo repairs did not publish") {
            controller.englishSuggestions == ["helo", "hell", "hello"]
        }

        engine.pauseOnQueryIndex = nil
        engine.queryReleaseGate = nil
        controller.resetEnglishWord()
        for ch in "becuase" {
            controller.handle(.code(String(ch)))
        }
        await eventually("transposition typo repair did not publish") {
            controller.englishSuggestions == ["becuase", "because"]
        }

        controller.resetEnglishWord()
        controller.handle(.literal("W"))
        for ch in "prld" {
            controller.handle(.code(String(ch)))
        }
        await eventually("capitalized neighbor typo repair did not publish") {
            controller.englishSuggestions == ["Wprld", "World"]
        }
        controller.retire()
    }

    @MainActor static func predictionPaging() async {
        let engine = ProbeEngine()
        engine.state = EngineSnapshot(
            candidates: [Candidate(index: 0, text: "c0"), Candidate(index: 1, text: "c1")],
            pageSize: 2, isLastPage: false)
        engine.state.isPrediction = true
        let controller = KeyboardController(engine: engine)
        var commits: [String] = []
        var nonnilMarks = 0
        controller.onDispatchCommit = {
            commits.append($0)
            return true
        }
        controller.onMarkedComposition = { if $0 != nil { nonnilMarks += 1 } }
        precondition(!controller.snapshot.isComposing && controller.candidateBrowser.hasMore)
        controller.loadMoreCandidates()
        await eventually("prediction next pages were not loaded") { controller.candidateBrowser.count == 5 }
        precondition(!controller.candidateBrowser.hasMore && nonnilMarks == 0 && commits.isEmpty)
        controller.selectCandidate(pageIndex: 2, pageLocalIndex: 0)
        precondition(engine.selectedAbsolute == 4 && commits == ["c4"])
        precondition(controller.candidateBrowser.isEmpty && nonnilMarks == 0)
        controller.retire()
    }

    /// A renderer action captured by one render can arrive after the engine published a new
    /// result but before SwiftUI rebuilds the view. Physical presses bind their word
    /// at touch-down; legacy immediate callbacks retain the original revision guard.
    @MainActor static func staleCandidateSink() async {
        // A harmless refresh can land between touch-down and touch-up. The rendered
        // candidate still exists, so its selection must reach the document.
        let refreshed = KeyboardController(engine: SelectionEngine(candidates: ["alpha", "beta"]))
        var refreshedDocument = ""
        refreshed.onDispatchCommit = { text in
            refreshedDocument += text
            return true
        }
        let refreshedSink = CandidateAreaActionSink.live(controller: refreshed, onExpand: {}, onCollapse: {})
        guard let refreshedRelease = refreshedSink.prepare(.select(1)) else {
            preconditionFailure("a current press must bind its candidate")
        }
        refreshed.session.refresh()
        precondition(refreshedRelease())
        precondition(refreshedDocument == "beta", "a refresh must not swallow a visible candidate tap")
        refreshed.retire()

        let engine = SelectionEngine(candidates: ["alpha", "beta", "gamma", "delta"])
        let controller = KeyboardController(engine: engine)
        var document = ""
        controller.onDispatchCommit = { text in
            document += text
            return true
        }
        precondition(
            controller.snapshot.candidates.map(\.text) == ["alpha", "beta"],
            "fixture must show the first page")
        let staleSink = CandidateAreaActionSink.live(controller: controller, onExpand: {}, onCollapse: {})

        // The engine result is published through the real session; the view has not rebuilt, so the
        // sink above is still what a tap under the user's finger would call.
        engine.replaceCandidates(["gamma", "delta", "epsilon", "zeta"])
        controller.session.refresh()
        precondition(
            controller.snapshot.candidates.map(\.text) == ["gamma", "delta"],
            "fixture must publish the changed list: \(controller.snapshot.candidates.map(\.text))")

        staleSink.perform(.select(0))
        precondition(
            document.isEmpty,
            "a tap from the previous render must not commit the newly published candidate: \(document)")
        staleSink.perform(.selectOnPage(page: 0, index: 1))
        precondition(
            document.isEmpty,
            "a cross-page tap from the previous render must not commit: \(document)")

        // Paging reads the engine's current state instead of an index from the old render, so it
        // must keep working from a sink created before the result was published.
        staleSink.perform(.pageForward)
        precondition(
            controller.snapshot.pageIndex == 1
                && controller.snapshot.candidates.map(\.text) == ["epsilon", "zeta"],
            "paging from an older render must not be swallowed: \(controller.snapshot.candidates.map(\.text))")
        controller.retire()

        // A sink created for the render that shows the current list selects the word the user sees.
        let current = KeyboardController(engine: SelectionEngine(candidates: ["gamma", "delta"]))
        var currentDocument = ""
        current.onDispatchCommit = { text in
            currentDocument += text
            return true
        }
        let currentSink = CandidateAreaActionSink.live(controller: current, onExpand: {}, onCollapse: {})
        currentSink.perform(.select(1))
        precondition(
            currentDocument == "delta",
            "a current sink must commit the tapped candidate: \(currentDocument)")
        current.retire()

        // The same for a candidate from a browsed page: read-only loading does not change the
        // composition revision, so a sink created before it must still select.
        let browsed = KeyboardController(engine: SelectionEngine(candidates: ["one", "two", "three", "four"]))
        var browsedDocument = ""
        browsed.onDispatchCommit = { text in
            browsedDocument += text
            return true
        }
        let browsedSink = CandidateAreaActionSink.live(controller: browsed, onExpand: {}, onCollapse: {})
        browsed.loadMoreCandidates()
        await eventually("the read-only second page did not land") { browsed.candidateBrowser.count == 4 }
        browsedSink.perform(.selectOnPage(page: 1, index: 0))
        precondition(
            browsedDocument == "three",
            "a read-only append keeps the same revision, so the older sink must still select: \(browsedDocument)")
        browsed.retire()
    }

    /// A letter typed at its press leaves the composition exactly as it was when the press turns into
    /// another gesture, whether the engine has seen the letter yet or not.
    @MainActor static func lettersTypedAtThePress() async {
        // Phase 0 takes the letter back before the queue ran it, phase 1 while its result is on the way
        // to the main thread, phase 2 after it landed.
        for phase in 0...2 {
            let engine = LetterEngine()
            let controller = KeyboardController(engine: engine)
            precondition(controller.selectedSchemaID.hasPrefix("songyan_"), "fixture must run a Songyan scheme")
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            precondition(!controller.typesOnPress(.code("n")), "the first letter waits for the release")
            controller.handle(.code("n"))
            controller.session.settlePendingCodes()
            precondition(controller.typesOnPress(.code("i")), "a letter joins the open composition at the press")
            precondition(!controller.typesOnPress(.literal("1")), "only letters type at the press")
            controller.typeOnPress { controller.handle(.code("i")) }
            if phase > 0 { queue.runAll() }
            if phase > 1 { await eventually("the letter did not land") { controller.snapshot.rawInput == "ni" } }
            controller.takeBackPress()
            controller.takeBackPress()
            queue.runAll()
            await eventually("phase \(phase) left \(engine.input)") {
                controller.snapshot.rawInput == "n" && controller.session.pendingCodes.isEmpty
            }
            precondition(engine.input == "n", "phase \(phase) left \(engine.input)")

            // A letter typed right behind a queued Backspace is still the one taken back.
            controller.handle(.code("i"))
            controller.session.settlePendingCodes()
            controller.handle(.backspace)
            controller.typeOnPress { controller.handle(.code("h")) }
            controller.takeBackPress()
            queue.runAll()
            await eventually("after a backspace: \(engine.input)") {
                engine.input == "n" && controller.session.pendingCodes.isEmpty
            }

            // A composition that changed meanwhile keeps what it holds.
            controller.typeOnPress { controller.handle(.code("i")) }
            controller.handle(.code("h"))
            controller.takeBackPress()
            controller.session.settlePendingCodes()
            precondition(engine.input == "nih", "a later letter must not be deleted: \(engine.input)")

            engine.caretAtEnd = false
            controller.session.refresh()
            precondition(!controller.typesOnPress(.code("a")), "a letter inside the composition waits")
            controller.retire()
            queue.runAll()
        }
    }

    @MainActor static func candidateSinkDuringDecode() async {
        // Two fingers overlap: the last letter is still held when the candidate
        // goes down. The real rollover coordinator must feed it to the real
        // preparation bridge first; preparing alone never selects a candidate.
        final class HeldLetter: KeyboardRolloverPress {
            var calls = 0
            let type: () -> Void
            init(type: @escaping () -> Void) { self.type = type }
            func commitRolloverPress() {
                calls += 1
                type()
            }
        }
        do {
            let engine = SelectionEngine(candidates: ["旧A", "另A"])
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var document = ""
            controller.onDispatchCommit = {
                document += $0
                return true
            }
            engine.nextCandidatesOnCode = ["目标B", "另B"]
            let key = HeldLetter { controller.handle(.code("o")) }
            KeyRollover.hold(key)
            let sink = CandidateAreaActionSink.live(
                controller: controller, onExpand: {}, onCollapse: {},
                onPrepareSelection: { KeyRollover.commitPendingPress() })
            guard let release = sink.prepare(.selectOnPage(page: 0, index: 0)) else {
                preconditionFailure("held final letter must be processed before binding the candidate")
            }
            precondition(key.calls == 1 && document.isEmpty, "a held letter precedes selection without committing")
            KeyRollover.commitPendingPress()
            precondition(key.calls == 1, "the previous finger must not type its letter twice")
            precondition(release(), "successful selection must acknowledge the UI")
            precondition(document == "目标B", "a candidate following a held final letter must select B")
            controller.retire()
            queue.runAll()
        }
        // The UI retains an A render while the final letter completely replaces
        // its menu with B. Binding a fresh press must use B at every completion
        // timing, but preparing a press alone must not commit (it may be a drag).
        for phase in 0...2 {
            let engine = SelectionEngine(candidates: ["旧A", "另A"])
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var document = ""
            controller.onDispatchCommit = {
                document += $0
                return true
            }
            let sink = CandidateAreaActionSink.live(controller: controller, onExpand: {}, onCollapse: {})
            engine.nextCandidatesOnCode = ["目标B", "另B"]
            controller.session.tap(.code("o"))
            if phase >= 1 { queue.runAll() }
            if phase == 2 {
                await eventually("the B menu did not land") { controller.session.pendingCodes.isEmpty }
            }
            guard let release = sink.prepare(.selectOnPage(page: 0, index: 0)) else {
                preconditionFailure("a fresh press from the retained render must bind the B candidate")
            }
            precondition(document.isEmpty, "preparing a scroll must not commit")
            precondition(release(), "successful selection must acknowledge the UI")
            precondition(document == "目标B", "release must select B after the final letter: \(document)")
            precondition(!release(), "a stale release must not acknowledge a second selection")
            precondition(document == "目标B", "a prepared press must never commit twice")
            controller.retire()
            queue.runAll()
        }
        do {
            let engine = SelectionEngine(candidates: ["你好", "拟好"])
            let controller = KeyboardController(engine: engine)
            controller.onDispatchCommit = { _ in false }
            let sink = CandidateAreaActionSink.live(controller: controller, onExpand: {}, onCollapse: {})
            guard let release = sink.prepare(.selectOnPage(page: 0, index: 0)) else {
                preconditionFailure("current candidate must prepare")
            }
            precondition(!release(), "host refusal must reach the UI without success feedback")
            controller.retire()
        }
        do {
            let engine = SelectionEngine(candidates: ["渠道", "舞蹈", "骑到", "取到"])
            let controller = KeyboardController(engine: engine)
            var document = ""
            controller.onDispatchCommit = {
                document += $0
                return true
            }
            let sink = CandidateAreaActionSink.live(controller: controller, onExpand: {}, onCollapse: {})
            controller.loadMoreCandidates()
            await eventually("the second page did not land") { controller.candidateBrowser.count == 4 }
            engine.replaceCandidates(["渠道", "舞蹈", "取到", "骑到"])
            guard let release = sink.prepare(.selectOnPage(page: 1, index: 0)) else {
                preconditionFailure("a word visible in the browser must prepare")
            }
            precondition(release() && document == "骑到", "a pending rerank changed the browsed word")
            controller.retire()
        }
        for finishesBeforeRelease in [false, true] {
            let engine = SelectionEngine(candidates: ["你好", "拟好"])
            let controller = KeyboardController(engine: engine)
            let queue = ManualQueue()
            controller.session.codeKeyQueue = queue
            var document = ""
            controller.onDispatchCommit = { text in
                document += text
                return true
            }
            let sink = CandidateAreaActionSink.live(controller: controller, onExpand: {}, onCollapse: {})
            guard let release = sink.prepare(.selectOnPage(page: 0, index: 0)) else {
                preconditionFailure("a current press must bind before the following decode")
            }
            engine.nextCandidatesOnCode = ["新词", "另一词", "你好"]
            controller.session.tap(.code("o"))
            if finishesBeforeRelease {
                queue.runAll()
                await eventually("the pending code did not finish") { controller.session.pendingCodes.isEmpty }
            }
            precondition(release())
            precondition(document == "你好", "release must select the touched word after decoding: \(document)")
            precondition(!release())
            precondition(document == "你好", "a retained action must never commit twice")
            controller.retire()
            queue.runAll()
        }
    }

    /// For the built-in nine-key digits 2-9, long-press and tap must be two distinct semantic paths:
    /// - tap = `.code(digit)`: handed to the engine (composition/candidates);
    /// - long-press = `.literal(digit)`: types the digit directly, bypassing engine composition.
    /// If both behave the same, the declared long-press secondary key was lost (the generic letter policy returns empty for digit-code keys).
    @MainActor static func t9DigitLongPressIsLiteralNotCode() {
        let engine = ProbeEngine()
        let controller = KeyboardController(engine: engine)
        var document = ""
        controller.onDispatchCommit = { text in
            document += text
            return true
        }
        controller.onReadDocumentContext = { document }
        controller.onReplaceLiteralSuffix = { expected, old, new in
            guard document.hasSuffix(expected), document.hasSuffix(old) else { return false }
            document.removeLast(old.count)
            document += new
            return true
        }
        let alphabet = "abcdefghijklmnopqrstuvwxyz"

        // The declaration must really provide a "long-press types the digit" secondary key, otherwise the semantic assertions below are meaningless.
        for digit in ["2", "3", "4", "5", "6", "7", "8", "9"] {
            let key = BuiltinLayouts.phone9.rows.flatMap(\.keys)
                .first { $0.action.type == .code && $0.action.value == digit }
            precondition(key != nil, "the built-in nine-key must declare digit key \(digit)")
            precondition(
                BuiltinLayouts.t9DigitKeyUsesDeclaredAlternates(key!),
                "\(digit) must take the declared path (otherwise the long-press secondary key is empty)")
            let declared = key!.longPress ?? []
            precondition(
                declared.count == 1 && declared[0].action == .init(.literal, value: digit),
                "the declared long-press of \(digit) must be literal \(digit), got \(declared.map(\.action))")
            // The generic policy returns empty for this key - it cannot go through that path.
            let policy = AlternateKeyPolicy.options(
                for: .init(
                    keyLabel: digit, mergedGroup: key!.label.lowercased(),
                    secondaryLiterals: declared.compactMap { $0.action.value },
                    page: .letters, language: .chinese, schemaAlphabet: alphabet))
            precondition(policy.isEmpty, "\(digit) generic policy is expected to return empty")
        }

        // Long-press path: literal types directly, the digit appears in the document at once (no composition).
        controller.handle(.literal("6"))
        precondition(document == "6", "long-press 6 must type the digit directly: \(document)")
        precondition(!controller.snapshot.isComposing, "typing a digit directly must not leave a composition")
        controller.handle(.literal("2"))
        precondition(document == "62", "long-press 2 must type the digit directly: \(document)")

        // Tap path: the code goes to the engine (ProbeEngine returns commit/composition with real-engine semantics).
        controller.handle(.code("6"))
        precondition(document.hasSuffix("6"), "a digit-code tap must still go through the engine: \(document)")
        controller.retire()
    }

    /// Romaji and kana of one input method are two published keyboards on the same 26-key shape: selecting
    /// the other board is a real switch that settles the composition and is reported with its board, while
    /// re-selecting the running one is a no-op. Cycling treats each board as its own entry.
    @MainActor static func boardSwitch() {
        let base = URL(fileURLWithPath: "/tmp/board-switch")
        let romaji = PublishedKeyboard(schemaID: "jp", layout: .qwerty26, board: "romaji26")
        let kana = PublishedKeyboard(schemaID: "jp", layout: .qwerty26, board: "kana12")
        let resources = KeyboardResourceSet(
            id: "board-switch", name: "", sharedDirectory: base, userDirectory: base, layoutEntries: [],
            prebuiltDirectory: base,
            schemas: [KeyboardSchemaDescriptor(id: "jp", name: "日本語", alphabet: "abcdefghijklmnopqrstuvwxyz")],
            selectedSchemaID: "jp", preferredLayout: .qwerty26, preferredBoard: "romaji26",
            publishedKeyboards: [romaji, kana])
        let controller = KeyboardController(
            layout: .qwerty26, board: "romaji26", engine: ProbeEngine(), resourceSet: resources)
        let keyboards = [romaji, kana].map {
            UserKeyboard(inputMethodID: "jp", inputMethodName: "日本語", layout: .qwerty26, board: $0.board)
        }
        controller.updatePublishedKeyboards(keyboards)
        precondition(controller.selectedBoard == "romaji26", "the controller starts on the record's board")
        precondition(controller.userKeyboardChoices.map(\.id) == keyboards.map(\.id), "both boards are listed")
        var changes: [KeyboardSelectionChange] = []
        controller.onSelectionChanged = { changes.append($0) }
        let revision = controller.definitionInputsRevision

        precondition(!controller.selectUserKeyboard(keyboards[0]), "re-selecting the running board is a no-op")
        precondition(changes.isEmpty)
        precondition(controller.selectUserKeyboard(keyboards[1]), "the other board is a real switch")
        precondition(controller.selectedBoard == "kana12", "the board follows the selection")
        precondition(controller.layout == .qwerty26 && controller.selectedSchemaID == "jp")
        precondition(changes.map(\.board) == ["kana12"], "the change is reported once, with its board")
        precondition(controller.definitionInputsRevision != revision, "the key area re-resolves its layout")

        controller.cycleLayout()
        precondition(controller.selectedBoard == "romaji26", "cycling steps between the two board keyboards")
        controller.cycleLayout()
        precondition(controller.selectedBoard == "kana12")
        precondition(changes.map(\.board) == ["kana12", "romaji26", "kana12"])

        // Picking a user keyboard while in English mode exits English mode on normal fields.
        controller.setInputMode(.english)
        precondition(controller.isEnglishMode)
        precondition(controller.selectUserKeyboard(keyboards[0]), "picking a keyboard from English mode switches back")
        precondition(!controller.isEnglishMode && controller.selectedBoard == "romaji26")

        // A switch that names no board (layout key of another shape, schema pick) lands on no board.
        controller.selectLayout(.qwerty26, boundSchemaID: "jp", board: nil)
        precondition(controller.selectedBoard == nil, "naming no board is a switch to the keyboard without one")
        controller.retire()
    }

    /// Hold Delete and slide left: the keyboard marks the characters before the caret, and the release deletes
    /// exactly those, one `deleteBackward()` per grapheme, only while the text before the caret is unchanged.
    /// Everything goes through the production controller; only the host document is a double, and like UIKit's
    /// its `deleteBackward()` removes one composed character (an emoji sequence goes in one call).
    @MainActor static func deleteSwipe() {
        let family = "👨‍👩‍👧"
        func make(_ text: String) -> (KeyboardController, ProbeEngine, Doc) {
            let engine = ProbeEngine()
            let controller = KeyboardController(engine: engine)
            let doc = Doc(text)
            controller.onReadDocumentContext = { doc.text }
            controller.onRequestDeleteBackward = { doc.deleteBackward() }
            return (controller, engine, doc)
        }
        func begin(_ controller: KeyboardController, on: Bool = true, voiceOver: Bool = false) -> Bool {
            controller.beginDeleteSwipe(settingOn: on, voiceOverRunning: voiceOver)
        }

        // Marks follow the count, one grapheme at a time, and never split an emoji.
        let (controller, _, doc) = make("ab\(family)c")
        precondition(begin(controller), "an idle field with text before the caret starts a swipe")
        precondition(controller.deleteSwipeText == nil && controller.deleteSwipeReach == 4)
        controller.updateDeleteSwipe(count: 1)
        precondition(controller.deleteSwipeText == "c", "one step marks one character")
        controller.updateDeleteSwipe(count: 2)
        precondition(controller.deleteSwipeText == "\(family)c", "an emoji sequence is one step")
        controller.updateDeleteSwipe(count: 1)
        precondition(controller.deleteSwipeText == "c", "sliding back shrinks")
        controller.updateDeleteSwipe(count: 99)
        precondition(controller.deleteSwipeText == "ab\(family)c", "the count clamps to the reachable text")
        controller.updateDeleteSwipe(count: 2)
        precondition(doc.text == "ab\(family)c" && doc.deletes == 0, "marking never edits the document")

        // Release deletes exactly the marked graphemes, one deleteBackward each.
        controller.endDeleteSwipe(commit: true)
        precondition(doc.text == "ab" && doc.deletes == 2, "release deletes the two marked graphemes: \(doc.text)")
        precondition(controller.deleteSwipeText == nil && controller.deleteSwipeReach == 0, "the swipe is over")
        controller.endDeleteSwipe(commit: true)
        precondition(doc.deletes == 2, "a finished swipe deletes nothing more")
        controller.retire()

        // Released back at the start deletes nothing.
        let (atStart, _, startDoc) = make("hello")
        precondition(begin(atStart))
        atStart.updateDeleteSwipe(count: 3)
        atStart.updateDeleteSwipe(count: 0)
        precondition(atStart.deleteSwipeText == nil)
        atStart.endDeleteSwipe(commit: true)
        precondition(startDoc.text == "hello" && startDoc.deletes == 0, "back at the start deletes nothing")
        atStart.retire()

        // Cancel (second finger, window hidden) deletes nothing.
        let (cancelled, _, cancelDoc) = make("hello")
        precondition(begin(cancelled))
        cancelled.updateDeleteSwipe(count: 3)
        cancelled.endDeleteSwipe(commit: false)
        precondition(cancelDoc.text == "hello" && cancelDoc.deletes == 0 && cancelled.deleteSwipeText == nil)
        cancelled.retire()

        // The text changing underneath deletes nothing.
        let (changed, _, changedDoc) = make("hello")
        precondition(begin(changed))
        changed.updateDeleteSwipe(count: 2)
        changedDoc.text = "hellp"
        changed.endDeleteSwipe(commit: true)
        precondition(changedDoc.text == "hellp" && changedDoc.deletes == 0, "changed text is never deleted")
        changed.retire()
        let (gone, _, goneDoc) = make("hello")
        precondition(begin(gone))
        gone.updateDeleteSwipe(count: 2)
        gone.onReadDocumentContext = { nil }
        gone.endDeleteSwipe(commit: true)
        precondition(goneDoc.deletes == 0, "an unreadable document is never deleted from")
        gone.retire()

        // Setting off, VoiceOver, an empty field, a retired controller: the swipe never starts.
        let (off, _, offDoc) = make("hello")
        precondition(!begin(off, on: false), "setting off leaves Delete as it is")
        precondition(!begin(off, voiceOver: true), "off under VoiceOver")
        off.updateDeleteSwipe(count: 2)
        off.endDeleteSwipe(commit: true)
        precondition(offDoc.text == "hello" && offDoc.deletes == 0 && off.deleteSwipeText == nil)
        off.retire()
        let (empty, _, _) = make("")
        precondition(!begin(empty), "nothing before the caret")
        empty.retire()

        // Composing (marked text) never starts a swipe.
        let (composing, engine, composingDoc) = make("hello")
        engine.composingCode = "n"
        composing.handle(.code("n"))
        precondition(composing.snapshot.isComposing, "fixture must be composing")
        precondition(!begin(composing), "composing never enters the swipe")
        composing.updateDeleteSwipe(count: 2)
        composing.endDeleteSwipe(commit: true)
        precondition(composingDoc.deletes == 0, "composing deletes no document text")
        engine.composingCode = nil
        composing.retire()
        precondition(!begin(composing), "a retired controller refuses")
    }

    /// A host text document double: UIKit's `deleteBackward()` removes one composed character.
    final class Doc {
        var text: String
        private(set) var deletes = 0
        init(_ text: String) { self.text = text }
        func deleteBackward() {
            deletes += 1
            if !text.isEmpty { text.removeLast() }
        }
    }

    @MainActor static func main() async {
        UndoHost.checkCommitLocation()
        letters(ascii: false)
        letters(ascii: true)
        boardSwitch()
        punctuationCycle()
        deleteSwipe()
        firstKeyLongPressInsertsOne()
        t9DigitLongPressIsLiteralNotCode()
        await probeWhileTyping()
        await probeAfterLeavingABC()
        await englishTypoCooperativeHopsAndInterleaving()
        await englishTypoMidBatchCancellation()
        await englishTypoSuggestionsPreservedInSingleUpdate()
        await predictionPaging()
        await staleCandidateSink()
        await candidateSinkDuringDecode()
        await lettersTypedAtThePress()
        await firstKeyDeferred()
        await markedEchoIsNotCommittedContext()
        changingPrivacyClearsInput()
        await pendingFirstKeyFallback()
        await compositionDeleteOffMain()
        await keypadReadingInTheBatchHop()
        print("controller input regression checks passed")
    }
}

/// The production undo and suffix-replacement methods run against this proxy.
@MainActor final class UndoHost {
    struct CancelledMarkedEcho { let context: ProxyDocumentContext }
    var document = UUID()
    lazy var activeDocumentID: UUID? = document
    var markedInsertionContext: ProxyDocumentContext?
    var cancelledMarkedEcho: CancelledMarkedEcho?
    var expectedContext: ProxyDocumentContext?
    var before = "咖啡和"
    var after = ""
    var selectedText: String? = "绿茶"
    var isSecureTextEntry = false
    var window: Int?
    var delayedEcho = false
    var textDocumentProxy: UndoHost { self }
    var documentContextBeforeInput: String? { window.map { String(before.suffix($0)) } ?? before }
    var documentContextAfterInput: String? { after }
    var contents: String { before + (selectedText ?? "") + after }
    func writableDocument() -> UUID? { document }
    func syncNeuralContext(force: Bool) {}
    func deleteBackward() { before.removeLast() }
    func insertText(_ text: String) {
        selectedText = nil
        before += text
    }
    func writeProxy(_ action: () -> Void) {
        action()
        guard !delayedEcho else { return }
        expectedContext = ProxyDocumentContext(
            before: documentContextBeforeInput, after: documentContextAfterInput, selected: selectedText)
    }

    static func checkCommitLocation() {
        func check(
            prefix: String = "咖啡和", word: String = "咖啡", delayed: Bool = false,
            undo: Bool = false, move: (UndoHost) -> Void
        ) {
            let host = UndoHost()
            host.before = prefix
            host.expectedContext = ProxyDocumentContext(before: prefix, after: "", selected: host.selectedText)
            host.delayedEcho = delayed
            let engine = SelectionEngine(candidates: [word])
            _ = try! engine.processKey("x")
            let controller = KeyboardController(engine: engine)
            defer { controller.retire() }
            controller.commitUndoEnabled = { true }
            controller.onReadDocumentContext = host.readDocumentContext
            controller.onReplaceLiteralSuffix = host.replaceLiteralSuffix
            controller.onPrepareCommitUndo = host.prepareCommitUndo
            controller.onDispatchCommit = { text in
                host.writeProxy { host.insertText(text) }
                return true
            }
            controller.session.refresh()
            controller.selectCandidate(0)
            precondition(host.contents == prefix + word && controller.activeCommitUndoOffer != nil)
            move(host)
            let original = host.contents
            engine.nextCandidatesOnCode = [word]
            controller.undoLastCommit()
            precondition(host.contents == (undo ? prefix : original), "undo edited a different occurrence")
            precondition(controller.snapshot.isComposing == undo && controller.activeCommitUndoOffer == nil)
        }

        check(undo: true) { _ in }
        check(delayed: true, undo: true) { _ in }
        // Move to the earlier occurrence before any selection callback.
        check {
            $0.before = "咖啡"
            $0.after = "和咖啡"
        }
        check { $0.document = UUID() }
        check { $0.isSecureTextEntry = true }
        check { $0.selectedText = "甜点" }
        check { $0.window = 2 }
        let long = String(repeating: "咖啡和", count: 20)
        check(prefix: long, undo: true) { $0.window = 40 }
        check(prefix: long + "咖啡和" + long) {
            $0.before = long + "咖啡"
            $0.after = "和" + long + "咖啡"
        }
        check(word: long, undo: true) { _ in }
        check(word: long) { $0.window = 40 }
    }
}
