"""Exercise WebKit permissions and the keyboard's PCM stream without a microphone."""
import sys
import unittest

from swift_probe import ROOT, run_swift, section


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class VoiceCaptureTests(unittest.TestCase):
    def test_disabled_dictation_still_offers_the_installed_model_after_relaunch(self):
        view = (ROOT / "Apps/HostApp/VoiceInputSettingsView.swift").read_text(encoding="utf-8")
        store = (ROOT / "Packages/VoiceKit/Sources/VoiceKit/VoiceStore.swift").read_text(encoding="utf-8")
        # Use the host's appearance action and the real selection and removal paths.
        # Reading the license must not involve the recognizer or the ZIP importer.
        settings = section(view, "@MainActor", "struct VoiceInputSettingsView:")
        appear = section(view, ".onAppear {", ".onChange(of: enabled)").removeprefix(".onAppear ")
        read = section(store, "public struct VoiceModel:", "    /// The host is the only writer.")
        remove = store[store.index("    public func remove()"):]
        run_swift("""
import Foundation
import Combine
""" + read + """
    func install(unpack: @Sendable (URL) async throws -> Void) async throws -> VoiceModel { fatalError() }
""" + remove + """
enum VoicePackageArchive {
    static func unpack(_ url: URL, into: URL) throws { fatalError() }
}
struct VoiceDownloadProgress: Sendable {
    let downloadedBytes: Int64
    let totalBytes: Int64
}
enum VoiceModelDownloader {
    enum Failure: Error { case insufficientStorage(needed: Int64) }
    static func download(into: URL, onProgress: @escaping @Sendable (VoiceDownloadProgress) -> Void) async throws {
        fatalError()
    }
}
enum VoicePreferences {
    static let enabled = "enabled", polish = "polish"
    static let suite = UUID().uuidString
    static let defaults = UserDefaults(suiteName: suite)!
    static var isEnabled: Bool { defaults.bool(forKey: enabled) }
    static let store: VoiceStore? = VoiceStore(container: URL(fileURLWithPath: CommandLine.arguments[1]))
}
""" + settings + """
@MainActor private struct Screen {
    let settings = VoiceSettings()
    func checkMicrophone(asking: Bool) { precondition(!asking, "Opening the page must not ask for the microphone") }
    var enabled: Bool { VoicePreferences.isEnabled }
    func appear() """ + appear + """
    func settle() async {
        while settings.busy { await Task.yield() }
        precondition(!settings.picking && !settings.offering && settings.error == nil && !enabled)
    }
}
@MainActor func check() async throws {
    defer { VoicePreferences.defaults.removePersistentDomain(forName: VoicePreferences.suite) }
    let root = VoicePreferences.store!.root
    let id = UUID().uuidString
    let folder = root.appendingPathComponent(id, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(id.utf8).write(to: root.appendingPathComponent("selected"))
    try Data("Notice".utf8).write(to: folder.appendingPathComponent("NOTICE"))
    try Data("License".utf8).write(to: folder.appendingPathComponent("MODEL_LICENSE"))
    let screen = Screen()
    screen.appear()
    await screen.settle()
    precondition(screen.settings.model?.folder == folder, "The user cannot remove the disabled model")
    precondition(screen.settings.license == "Notice\\n\\nLicense")
    screen.settings.apply(.remove)
    await screen.settle()
    precondition(screen.settings.model == nil && screen.settings.license.isEmpty)
    precondition(!FileManager.default.fileExists(atPath: folder.path))
    let empty = Screen()
    empty.appear()
    await empty.settle()
    // Turning recognition on without a model offers a download and stays off.
    empty.settings.apply(.enable)
    while empty.settings.busy { await Task.yield() }
    precondition(empty.settings.offering && !empty.settings.picking && !empty.enabled)
}
""", """
@main struct Check {
    static func main() async throws { try await check() }
}
""", prefix="voice-settings", library=True)

    def test_voiceover_names_the_replacement_button_before_the_first_press(self):
        source = (ROOT / "Apps/SharedKeyboard/KeyboardDictation.swift").read_text(encoding="utf-8")
        button = source[source.index("final class VoiceButtonView:"):]
        phase = section(button, "    private enum Phase", "    private var slide")
        role = section(button, "    var replacingWord", "    var onReview:")
        labels = run_swift("""import Foundation
final class Button {
    var accessibilityLabel: String? = String(localized: "语音输入")
""" + phase + role + """
}
""", """
let button = Button()
button.replacingWord = true
print(button.accessibilityLabel ?? "")
button.replacingWord = false
print(button.accessibilityLabel ?? "")
""", prefix="voice-role")
        self.assertEqual(labels.splitlines(), ["按住重说", "语音输入"])

    def test_a_cancel_gesture_wins_over_startup_and_the_recording_limit(self):
        source = (ROOT / "Apps/SharedKeyboard/KeyboardDictation.swift").read_text(encoding="utf-8")
        toolbar = (ROOT / "Packages/KeyboardCore/Sources/KeyboardCore/Support/IdleToolbarLayout.swift").read_text()
        # Replay the production touch handlers and microphone callbacks with
        # deterministic finger positions, without a window or microphone.
        tracking = section(source, "    override func beginTracking", "    override func didMoveToWindow")
        handling = section(source, "    private func handle(_ event: VoiceCapture.Event)", "    private func finish()")
        state = section(source, "    private enum Phase", "    private var paused")
        slide = toolbar[toolbar.index("public enum DictationSlide:"):]
        signals = run_swift("import Foundation\nimport CoreGraphics\n" + slide + """
struct UITouch {
    var y: CGFloat
    func location(in window: Int) -> CGPoint { CGPoint(x: 0, y: y) }
}
struct UIEvent {}
class UIControl {
    let window = 0
    func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func endTracking(_ touch: UITouch?, with event: UIEvent?) {}
    func cancelTracking(with event: UIEvent?) {}
}
enum VoiceCapture { enum Event { case samples(Data), completed, unavailable, denied } }
enum Dictation { static let sampleRate = 16000 }
struct KeyboardFeedbackService {
    static let shared = Self()
    func selectionHaptic() {}
}
final class Sink {
    var text = ""
    var forwarded = false
    let reusable = false
    func close() {}
    func stop() {}
    func receivedAudio(through byteCount: Int) {}
    func yield(_ data: Data) {}
    func finish() { forwarded = true }
}
final class Button: UIControl {
""" + state + tracking + handling + """
    private var change: Task<Void, Never>?
    private let elapsed = Sink()
    private let preview: Sink? = nil
    private var capture: Sink?
    private var audioBytes = 0
    let output = Sink()
    private var sink: Sink? { get { output } set {} }
    private func start(locked: Bool, held: Bool = false) { show(.holding) }
    private func show(_ next: Phase) { phase = next }
    private func cancelTake() { show(.idle) }
    private func end(_ message: String?) { show(message == nil ? .idle : .notice) }
    private func finish() { show(.ending) }
    func down() { _ = beginTracking(UITouch(y: 0), with: nil) }
    func move(_ y: CGFloat) { _ = continueTracking(UITouch(y: y), with: nil) }
    func up(_ y: CGFloat) { endTracking(UITouch(y: y), with: nil) }
    func open() {
        if phase == .holding { show(.starting) }
    }
    func firstAudio() {
        if phase == .starting { handle(.samples(Data([1, 1]))) }
    }
    func limit() { handle(.completed) }
    func denied() { handle(.denied) }
    func interrupted() { handle(.unavailable) }
    var listening: Bool { phase.live }
}
""", """
let quick = Button()
quick.down()
quick.up(-52)
quick.down()
quick.open()
quick.firstAudio()
print(quick.listening)
let cancelled = Button()
cancelled.down()
cancelled.open()
cancelled.firstAudio()
cancelled.move(52)
cancelled.limit()
cancelled.up(52)
print(cancelled.output.forwarded)
let locked = Button()
locked.down()
locked.up(-52)
locked.open()
locked.firstAudio()
print(locked.listening)
locked.limit()
print(locked.output.forwarded)
let retry = Button()
retry.down()
retry.open()
retry.denied()
retry.down()
retry.open()
retry.firstAudio()
print(retry.listening)
retry.up(0)
retry.limit()
retry.down()
retry.open()
retry.firstAudio()
print(retry.listening)
let call = Button()
call.down()
call.open()
call.firstAudio()
call.interrupted()
print(call.output.forwarded)
let silent = Button()
silent.down()
silent.open()
silent.interrupted()
print(silent.output.forwarded)
""", prefix="voice-gesture")
        reopened, forwarded, held, finished, retried, restarted, kept, empty = signals.split()
        self.assertEqual(reopened, "false", "A second tap before startup must cancel the pending hold")
        self.assertEqual(forwarded, "false", "The limit must honor an in-progress cancellation")
        self.assertEqual((held, finished), ("true", "true"), "A normal locked recording should finish at the limit")
        self.assertEqual(retried, "true", "A retry while an error is visible should start on the first hold")
        self.assertEqual(restarted, "false", "Pressing during recognition should only cancel the current take")
        self.assertEqual(kept, "true", "An interruption must not discard what was already said")
        self.assertEqual(empty, "false", "Without any audio there is nothing to recognize")

    def test_recovery_preserves_draft_keeps_retries_hands_free_and_dismisses_on_field_change(self):
        source = (ROOT / "Apps/SharedKeyboard/KeyboardDictation.swift").read_text(encoding="utf-8")
        popup_source = (ROOT / "Apps/SharedKeyboard/AlternateCharacterKey+Popup.swift").read_text(encoding="utf-8")
        store = (ROOT / "Packages/VoiceKit/Sources/VoiceKit/VoiceStore.swift").read_text(encoding="utf-8")
        toolbar = (ROOT / "Packages/KeyboardCore/Sources/KeyboardCore/Support/IdleToolbarLayout.swift").read_text()
        errors = section(store, "/// Typed ASR runtime error codes", "public struct VoiceModel:")
        remote_code = section(source, "@MainActor\nfinal class VoiceKeyRemote:", "@MainActor\nenum VoiceTarget")
        state = section(source, "    private enum Phase", "    private var paused")
        tracking = section(source, "    override func beginTracking", "    private var standby:")
        handling = section(source, "    private func handle(_ event: VoiceCapture.Event)", "    private func finish()")
        recovery = section(source, "    private static func errorMessage(for error: Error)", "    private func end(_ message: String?)")
        end_fn = section(source, "    private func end(_ message: String?)", "\n}\n")
        key_dictation = section(
            popup_source,
            "    func holdDelayElapsed()",
            "    /// The popup release uses the one pure policy",
        )
        slide = toolbar[toolbar.index("public enum DictationSlide:"):]
        run_swift("import Foundation\nimport Combine\nimport CoreGraphics\n" + errors + "\n" + slide + "\n" + remote_code + """
enum KeyAction: Equatable {
    case character(String)
    case dictation
}
struct KeyCap {
    let title: String
    let action: KeyAction
}
enum KeyRollover {
    @MainActor static func release(_ button: CharacterButton) {}
}
final class KeyPreviewStub {
    @MainActor func hide(for button: CharacterButton, immediately: Bool) {}
}
@MainActor
final class CharacterButton {
    var cap: KeyCap?
    var alternates: [KeyCap] = []
    var layoutPicker = false
    var opensOnDefaultAlternate: Bool { !layoutPicker }
    var voiceKey: VoiceKey?
    var onSelect: ((KeyCap) -> Void)?
    var holdTimer: AnyObject?
    var lastLocation = CGPoint.zero
    var keyPreview: KeyPreviewStub?
    var dictating = false
    var didHold = false
    var consumed = false
    var isHighlighted = false
    var showAlternatesCount = 0
    func showAlternates() { showAlternatesCount += 1 }
    func cancelPress() {
        if dictating {
            dictating = false
            voiceKey?.remote.cancel()
        }
        holdTimer = nil
        keyPreview?.hide(for: self, immediately: false)
        keyPreview = nil
        didHold = false
        KeyRollover.release(self)
        isHighlighted = false
    }
    func pressDown(at location: CGPoint = .zero) {
        cancelPress()
        consumed = false
        isHighlighted = true
        lastLocation = location
        if cap?.action == .dictation, beginDictation(held: false) { return }
        keyPreview = KeyPreviewStub()
    }
    func release(onKey: Bool = true, at location: CGPoint? = .zero) {
        if dictating {
            dictating = false
            voiceKey?.remote.release(at: location)
            cancelPress()
            return
        } else if consumed {
            consumed = false
            cancelPress()
            return
        }
        let selected = !didHold && onKey && isHighlighted ? cap : nil
        cancelPress()
        if let selected { onSelect?(selected) }
    }
    func cancelTouch() {
        keyPreview?.hide(for: self, immediately: true)
        cancelPress()
    }
""" + key_dictation + """
}
struct UITouch {
    var y: CGFloat
    func location(in window: Int?) -> CGPoint { CGPoint(x: 0, y: y) }
}
struct UIEvent {}
@MainActor
class UIControl: NSObject {
    var window: Int? = 0
    func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func endTracking(_ touch: UITouch?, with event: UIEvent?) {}
    func cancelTracking(with event: UIEvent?) {}
    func didMoveToWindow() {}
    func accessibilityActivate() -> Bool { false }
    func accessibilityPerformEscape() -> Bool { false }
}
enum UIAccessibility {
    enum Notification { case announcement }
    static var isVoiceOverRunning = false
    static func post(notification: Notification, argument: Any?) {}
}
enum VoiceCapture { enum Event { case samples(Data), completed, unavailable, denied } }
enum Dictation { static let sampleRate = 16000 }
struct KeyboardFeedbackService {
    static let shared = Self()
    func selectionHaptic() {}
}
struct VoiceReview {
    struct Choice {}
    let text: String
    let choices: [Choice]
    let spaced: Bool
}
enum VoiceTarget {
    struct Destination {
        let valid: () -> Bool
        let resume: () -> Void
        let insert: (String) -> Bool
    }
}
struct PendingVoiceReview {
    let review: VoiceReview
    let destination: VoiceTarget.Destination
}
final class Sink {
    var text = ""
    var reusable = false
    func close() {}
    func discard() {}
    func stop() {}
    func receivedAudio(through byteCount: Int) {}
    func yield(_ data: Data) {}
    func finish() {}
}
@MainActor
final class VoiceButtonView: UIControl {
""" + state + tracking + handling + recovery + end_fn + """
    private var paused = false
    private var takeID = UUID()
    private var change: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var capture: Sink?
    private var sink: Sink?
    private var preview: Sink?
    private var draft: String?
    private var destination: VoiceTarget.Destination?
    private var recoveryDraft: String?
    private var recoverySpaced = false
    private var recoveryReviewing = false
    var isBusy: Bool { phase != .idle && phase != .notice }
    var isRecovering: Bool { phase == .recovery }
    weak var remote: VoiceKeyRemote? {
        didSet { if remote !== oldValue, window != nil { remote?.attach(self) } }
    }
    private let elapsed = Sink()
    private var audioBytes = 0
    var onReview: ((PendingVoiceReview) -> Void)?
    var onExpanded: (Bool) -> Void = { _ in }
    var destinationProvider: (() -> VoiceTarget.Destination?)?
    var startedLocked: [Bool] = []
    var expandedEvents: [Bool] = []
    var shownNotice: String?
    var lostDestinationCount = 0

    private func start(locked: Bool, held: Bool = false) {
        change?.cancel()
        monitor?.cancel()
        guard let outlet = destinationProvider?() else {
            end("unavailable")
            return
        }
        destination = outlet
        startedLocked.append(locked)
        handsFree = locked
        hasAudio = false
        slide = .normal
        recoveryDraft = nil
        takeID = UUID()
        show(.holding)
    }
    private func show(_ next: Phase, notice: String? = nil) {
        let wasCompact = phase.compact
        phase = next
        shownNotice = notice
        if wasCompact != next.compact {
            expandedEvents.append(!next.compact)
            onExpanded(!next.compact)
        }
    }
    private func cancelTake() { if phase != .idle { end(nil) } }
    private func leaveToolbar() { cancelTake() }
    private func finish() { show(.ending) }
    private func schedulePreparation() {}
    private func loseDestination() {
        lostDestinationCount += 1
        end(window == nil ? nil : "lost")
    }

    func beginTake(locked: Bool, draft text: String?, destination outlet: VoiceTarget.Destination) {
        destinationProvider = { outlet }
        paused = true
        start(locked: locked)
        show(.starting)
        handle(.samples(Data([1, 1])))
        draft = text
    }
    func failTake(error: Error, spaced: Bool = false, reviewing: Bool = false) {
        handleFailure(error, spaced: spaced, reviewing: reviewing)
    }
    func tapKeepDraft() { keepDraftTapped() }
    func tapRetry() { retryTapped() }
    func tapDismiss() { dismissRecoveryTapped() }
    func openPending() { if phase == .holding { show(.starting) } }
    func firstAudio() { if phase == .starting { handle(.samples(Data([1, 1]))) } }
    func tapStop() -> Bool {
        let accepted = touchDown(at: .zero)
        if accepted { touchUp(at: .zero) }
        return accepted
    }
    var isIdle: Bool { phase == .idle }
    var isNotice: Bool { phase == .notice }
    var isHolding: Bool { phase == .holding }
    var isLocked: Bool { phase == .locked }
    var isEnding: Bool { phase == .ending }
    var keptDraft: String? { recoveryDraft }
    var resumedAfterPause: Bool { !paused }
    static func message(for error: Error) -> String { errorMessage(for: error) }
    static func shortReason(for error: Error) -> String { shortErrorReason(for: error) }
}
""", """
@MainActor func check() async throws {
    // 1. Only three distinct error messages and three short reasons are exposed; never mention 60s or SYM_*.
    let importMsg = VoiceButtonView.message(for: VoiceError.engine(.io))
    let memMsg = VoiceButtonView.message(for: VoiceError.engine(.memory))
    let retryMsg = VoiceButtonView.message(for: VoiceError.engine(.invalid))
    precondition(Set([importMsg, memMsg, retryMsg]).count == 3)
    precondition(VoiceButtonView.message(for: VoiceError.engine(.format)) == importMsg)
    precondition(VoiceButtonView.message(for: VoiceError.unavailable) == importMsg)
    precondition(VoiceButtonView.message(for: VoiceError.engine(.limit)) == retryMsg)
    precondition(VoiceButtonView.message(for: VoiceError.engine(.noAudio)) == retryMsg)
    precondition(VoiceButtonView.message(for: VoiceError.engine(.cancelled)) == retryMsg)
    precondition(!retryMsg.contains("60") && !retryMsg.contains("SYM_"))

    let importShort = VoiceButtonView.shortReason(for: VoiceError.engine(.io))
    let memShort = VoiceButtonView.shortReason(for: VoiceError.engine(.memory))
    let retryShort = VoiceButtonView.shortReason(for: VoiceError.engine(.invalid))
    precondition(Set([importShort, memShort, retryShort]).count == 3)
    precondition(importShort.count < importMsg.count && memShort.count < memMsg.count && retryShort.count < retryMsg.count)

    // 2. Failure with a draft enters recovery with the short reason, and Keep Draft inserts into the valid field.
    var fieldValid = true
    var resumed = 0
    var inserted: [String] = []
    let outlet = VoiceTarget.Destination(
        valid: { fieldValid },
        resume: { resumed += 1 },
        insert: { inserted.append($0); return true })
    let keep = VoiceButtonView()
    keep.beginTake(locked: false, draft: "今天天气真好", destination: outlet)
    keep.failTake(error: VoiceError.engine(.memory))
    precondition(keep.isRecovering && keep.keptDraft == "今天天气真好" && keep.shownNotice == memShort)
    precondition(resumed == 1 && keep.resumedAfterPause)
    precondition(!keep.touchDown(at: .zero), "Background tap must not dismiss recovery")
    keep.tapKeepDraft()
    precondition(keep.isIdle && keep.keptDraft == nil && inserted == ["今天天气真好"])

    // 3. Failure without a draft shows an auto-dismissing notice instead of persistent recovery.
    let noDraft = VoiceButtonView()
    noDraft.beginTake(locked: false, draft: nil, destination: outlet)
    noDraft.failTake(error: VoiceError.engine(.memory))
    precondition(noDraft.isNotice && !noDraft.isRecovering && noDraft.shownNotice == memMsg)

    let blankDraft = VoiceButtonView()
    blankDraft.beginTake(locked: false, draft: "   \\n ", destination: outlet)
    blankDraft.failTake(error: VoiceError.engine(.io))
    precondition(blankDraft.isNotice && !blankDraft.isRecovering && blankDraft.shownNotice == importMsg)

    // 4. Keep Draft hands off to review when review-before-insert was active.
    var reviewed: [String] = []
    let reviewBtn = VoiceButtonView()
    reviewBtn.onReview = { reviewed.append($0.review.text) }
    reviewBtn.beginTake(locked: false, draft: "先校对再上屏", destination: outlet)
    reviewBtn.failTake(error: VoiceError.engine(.limit), reviewing: true)
    reviewBtn.tapKeepDraft()
    precondition(reviewBtn.isIdle && reviewed == ["先校对再上屏"] && inserted == ["今天天气真好"])

    // 5. With the microphone OFF the toolbar (key-driven via VoiceKeyRemote), Retry transitions
    // directly from recovery to the new hands-free take without passing through idle or settling remote.
    let remote = VoiceKeyRemote()
    let keyBtn = VoiceButtonView()
    keyBtn.window = nil
    keyBtn.destinationProvider = { outlet }
    keyBtn.onExpanded = { [weak keyBtn] expanded in
        if !expanded { remote.settle() }
        // Mirror KeyboardPanelView: when the mic is off the toolbar, settling removes the view.
        if !remote.isActive, let keyBtn, keyBtn.window != nil {
            keyBtn.window = nil
            keyBtn.didMoveToWindow()
        }
    }
    let key = VoiceKey(remote: remote, access: { .held }, showToolbar: {})
    precondition(key.press(at: .zero, held: true) == .held)
    precondition(remote.isActive)
    // Toolbar mounts VoiceButtonView because remote.isActive became true.
    keyBtn.window = 0
    keyBtn.remote = remote
    keyBtn.didMoveToWindow()
    for _ in 0..<10 where !keyBtn.isHolding {
        await Task.yield()
    }
    precondition(keyBtn.isHolding && remote.isActive)
    keyBtn.openPending()
    keyBtn.firstAudio()
    keyBtn.beginTake(locked: false, draft: "半句话", destination: outlet)
    keyBtn.failTake(error: VoiceError.engine(.invalid))
    precondition(keyBtn.isRecovering && remote.isActive && keyBtn.window != nil)

    // 6. Dictation key presses, VoiceOver toggle, and holding a letter key whose only alternate is
    // dictation are refused/consumed while recovery is shown without typing a letter or dropping the draft.
    precondition(key.press(at: .zero, held: false) == .refused)
    precondition(key.press(at: .zero, held: true) == .refused)
    key.toggle()
    precondition(!keyBtn.accessibilityActivate())
    var typed: [String] = []
    let letterKey = CharacterButton()
    letterKey.cap = KeyCap(title: "v", action: .character("v"))
    letterKey.alternates = [KeyCap(title: "语音", action: .dictation)]
    letterKey.voiceKey = key
    letterKey.onSelect = { selected in
        if case .character(let ch) = selected.action {
            typed.append(ch)
            fieldValid = false
        }
    }
    letterKey.pressDown()
    letterKey.holdDelayElapsed()
    letterKey.release(onKey: true)
    precondition(typed.isEmpty, "Holding a letter key during recovery must consume the touch without typing")
    precondition(fieldValid, "Consumed hold must not invalidate the destination")
    precondition(keyBtn.isRecovering && keyBtn.keptDraft == "半句话" && remote.isActive)

    let micKey = CharacterButton()
    micKey.cap = KeyCap(title: "语音", action: .dictation)
    micKey.voiceKey = key
    micKey.onSelect = { _ in typed.append("mic") }
    micKey.pressDown()
    micKey.release(onKey: true)
    precondition(typed.isEmpty && keyBtn.isRecovering && keyBtn.keptDraft == "半句话" && remote.isActive)

    // 6b. If a take fails while the finger is still on the key and the system cancels that touch,
    // remote.cancel() (and nil release / cancelTracking) must leave the recovery card and draft alone.
    let cancelRemote = VoiceKeyRemote()
    let cancelBtn = VoiceButtonView()
    cancelBtn.destinationProvider = { outlet }
    cancelBtn.onExpanded = { [weak cancelBtn] expanded in
        if !expanded { cancelRemote.settle() }
        if !cancelRemote.isActive, let cancelBtn, cancelBtn.window != nil {
            cancelBtn.window = nil
            cancelBtn.didMoveToWindow()
        }
    }
    cancelBtn.remote = cancelRemote
    let cancelKey = VoiceKey(remote: cancelRemote, access: { .held }, showToolbar: {})
    let heldKey = CharacterButton()
    heldKey.cap = KeyCap(title: "v", action: .character("v"))
    heldKey.alternates = [KeyCap(title: "语音", action: .dictation)]
    heldKey.voiceKey = cancelKey
    heldKey.pressDown()
    heldKey.holdDelayElapsed()
    precondition(heldKey.dictating && cancelRemote.isActive)
    cancelBtn.beginTake(locked: false, draft: "手指没松开", destination: outlet)
    cancelBtn.failTake(error: VoiceError.engine(.memory))
    precondition(cancelBtn.isRecovering && cancelBtn.keptDraft == "手指没松开")
    heldKey.cancelTouch()
    precondition(!heldKey.dictating)
    precondition(
        cancelBtn.isRecovering && cancelBtn.keptDraft == "手指没松开" && cancelRemote.isActive && cancelBtn.window != nil,
        "System touch cancellation while finger is still on the key must not drop the recovery draft")
    cancelRemote.release(at: nil)
    cancelBtn.cancelTracking(with: nil)
    precondition(cancelBtn.isRecovering && cancelBtn.keptDraft == "手指没松开" && cancelRemote.isActive)

    // 6c. Contrast: when NOT recovering and dictation is refused (e.g. composition open), holding
    // the letter key leaves it an ordinary press so lifting the finger still types the letter.
    let idleRemote = VoiceKeyRemote()
    let refusedKey = CharacterButton()
    refusedKey.cap = KeyCap(title: "v", action: .character("v"))
    refusedKey.alternates = [KeyCap(title: "语音", action: .dictation)]
    refusedKey.voiceKey = VoiceKey(remote: idleRemote, access: { .refused }, showToolbar: {})
    var composedTyped: [String] = []
    refusedKey.onSelect = { selected in
        if case .character(let ch) = selected.action { composedTyped.append(ch) }
    }
    refusedKey.pressDown()
    refusedKey.holdDelayElapsed()
    refusedKey.release(onKey: true)
    precondition(composedTyped == ["v"], "Refused dictation outside recovery must still type the letter on release")

    // Retry from recovery must NOT pass through idle or remove the view when mic is off the toolbar.
    let expandedBeforeRetry = keyBtn.expandedEvents.count
    keyBtn.tapRetry()
    precondition(keyBtn.isHolding, "Retry must stay alive instead of cancelling on window removal")
    precondition(remote.isActive && keyBtn.window != nil, "VoiceKeyRemote must remain active across retry")
    precondition(keyBtn.expandedEvents.count == expandedBeforeRetry, "Retry must not emit onExpanded(false)")
    precondition(keyBtn.startedLocked.last == true, "Retry from a tap must start hands-free")
    keyBtn.openPending()
    keyBtn.firstAudio()
    precondition(keyBtn.isLocked, "Retried take must enter .locked so a tap can stop it")
    precondition(keyBtn.tapStop() && keyBtn.isEnding, "Tapping must stop a retried take")

    // 7. Keeping the draft when insert() fails must show the notice without settling remote first.
    let failingOutlet = VoiceTarget.Destination(
        valid: { true },
        resume: {},
        insert: { _ in false })
    let failKeepRemote = VoiceKeyRemote()
    let failKeepBtn = VoiceButtonView()
    failKeepBtn.destinationProvider = { failingOutlet }
    failKeepBtn.onExpanded = { [weak failKeepBtn] expanded in
        if !expanded { failKeepRemote.settle() }
        if !failKeepRemote.isActive, let failKeepBtn, failKeepBtn.window != nil {
            failKeepBtn.window = nil
            failKeepBtn.didMoveToWindow()
        }
    }
    failKeepBtn.remote = failKeepRemote
    let failKey = VoiceKey(remote: failKeepRemote, access: { .held }, showToolbar: {})
    precondition(failKey.press(at: .zero, held: true) == .held)
    failKeepBtn.beginTake(locked: false, draft: "保留失败测试", destination: failingOutlet)
    failKeepBtn.failTake(error: VoiceError.engine(.memory))
    precondition(failKeepBtn.isRecovering && failKeepRemote.isActive)
    let expandedBeforeFailKeep = failKeepBtn.expandedEvents.count
    failKeepBtn.tapKeepDraft()
    precondition(failKeepBtn.isNotice && failKeepRemote.isActive && failKeepBtn.window != nil,
        "Insert failure notice must not be swallowed when mic is off the toolbar")
    precondition(failKeepBtn.expandedEvents.count == expandedBeforeFailKeep)

    // 8. Dismiss drops the recovery draft without inserting.
    let dismiss = VoiceButtonView()
    dismiss.beginTake(locked: false, draft: "不要这句", destination: outlet)
    dismiss.failTake(error: VoiceError.engine(.io))
    dismiss.tapDismiss()
    precondition(dismiss.isIdle && dismiss.keptDraft == nil && inserted == ["今天天气真好"])

    // 9. Changed text field prevents Keep Draft from inserting and auto-dismisses via monitor.
    let switchedTap = VoiceButtonView()
    fieldValid = true
    switchedTap.beginTake(locked: false, draft: "切框前的草稿", destination: outlet)
    switchedTap.failTake(error: VoiceError.engine(.memory))
    fieldValid = false
    switchedTap.tapKeepDraft()
    precondition(switchedTap.lostDestinationCount == 1 && switchedTap.keptDraft == nil)
    precondition(inserted == ["今天天气真好"], "Keep Draft must never insert into a changed text field")

    let switchedMonitor = VoiceButtonView()
    fieldValid = true
    switchedMonitor.beginTake(locked: false, draft: "切框自动关闭", destination: outlet)
    switchedMonitor.failTake(error: VoiceError.engine(.memory))
    precondition(switchedMonitor.isRecovering)
    fieldValid = false
    for _ in 0..<20 where !switchedMonitor.isIdle {
        try await Task.sleep(for: .milliseconds(50))
    }
    precondition(switchedMonitor.isIdle && switchedMonitor.keptDraft == nil)
    precondition(inserted == ["今天天气真好"])
}
@main struct Check {
    static func main() async throws { try await check() }
}
""", prefix="voice-recovery", library=True)

    def test_first_audio_arrives_immediately_and_release_keeps_the_tail(self):
        source = (ROOT / "Apps/SharedKeyboard/VoiceCapture.swift").read_text(encoding="utf-8")
        worklet = source.split("const code = `", 1)[1].split("`;", 1)[0]
        # Use the bundled processor with a Web Audio message port. The keyboard
        # must show readiness on actual samples, even for a very short press.
        run_swift("", """
import JavaScriptCore
let context = JSContext()!
let result = context.evaluateScript(#\"\"\"
const delivered = [];
let completed = false, FramesProcessor;
class AudioWorkletProcessor {
    constructor() {
        this.port = {postMessage: value => {
            if (value === "done") completed = true;
            else delivered.push(...value);
        }};
    }
}
function registerProcessor(name, ctor) { FramesProcessor = ctor; }
""" + worklet + """
const processor = new FramesProcessor();
processor.process([[]]);
if (delivered.length || completed) throw Error("No microphone samples yet");
const input = Float32Array.from({length: 1536}, (_, i) => (i - 750) / 32768);
processor.process([[input.subarray(0, 128)]]);
if (delivered.length !== 128) throw Error("The first microphone frame was buffered");
for (let i = 128; i < input.length; i += 128) {
    processor.process([[input.subarray(i, i+128)]]);
}
processor.port.onmessage({data: "flush"});
processor.process([[input.subarray(0, 128)]]);
completed && delivered.length === input.length && delivered.every((sample, i) => sample === i - 750)
\"\"\"#)
precondition(context.exception == nil && result?.toBool() == true, "Missing or repeated microphone samples")
""", prefix="voice-frames")

    def test_only_the_active_local_meter_can_request_audio_without_an_alert(self):
        source = (ROOT / "Apps/SharedKeyboard/VoiceCapture.swift").read_text(encoding="utf-8")
        delegate = section(source, "    func webView(\n", "    func userContentController(")
        # WebKit creates the frame and origin objects. Model those inputs while
        # using the real delegate method and WebKit's permission enum.
        run_swift("""
import WebKit
final class WKWebView { var window: NSObject? = NSObject() }
struct WKFrameInfo { let isMainFrame: Bool }
struct WKSecurityOrigin { let `protocol`: String }
struct Capture {
    let page = WKWebView()
    var requested = false
    var finishing = false
    var receive: (() -> Void)? = {}
""" + delegate + """
    func ask(_ kind: WKMediaCaptureType = .microphone, scheme: String = "file",
             main: Bool = true, from: WKWebView? = nil) async -> WKPermissionDecision {
        await webView(from ?? page, decideMediaCapturePermissionsFor: .init(protocol: scheme),
                      initiatedBy: .init(isMainFrame: main), type: kind)
    }
}
""", """
import WebKit
@main struct Check {
    static func main() async {
        var capture = Capture()
        let idle = await capture.ask()
        precondition(idle == .deny)
        capture.requested = true
        let active = await capture.ask()
        precondition(active == .grant, "A WebKit site prompt crashes the keyboard extension")
        let invalid = [
            await capture.ask(.camera), await capture.ask(.cameraAndMicrophone),
            await capture.ask(scheme: "https"), await capture.ask(main: false),
            await capture.ask(from: WKWebView())
        ]
        precondition(invalid.allSatisfy { $0 == .deny })
        capture.finishing = true
        let released = await capture.ask()
        precondition(released == .deny)
        capture.finishing = false
        capture.receive = nil
        let discarded = await capture.ask()
        precondition(discarded == .deny)
    }
}
""", prefix="voice-capture", library=True)
