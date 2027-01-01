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
    func prepareStaging() throws -> URL { staging }
    func discardStaging() throws { try? FileManager.default.removeItem(at: staging) }
    func promoteStaging() throws -> VoiceModel { fatalError() }
""" + remove + """
enum VoicePackageArchive {
    static func unpack(_ url: URL, into: URL) throws { fatalError() }
}
struct VoiceDownloadProgress: Sendable, Equatable {
    let downloadedBytes: Int64
    let totalBytes: Int64
}
enum VoiceModelDownloader {
    enum Failure: Error {
        case invalidManifest
        case sizeMismatch
        case unsupportedEditor
        case insufficientStorage(needed: Int64)
    }
}
enum RecipeInstallError: Error {
    case invalidManifest(String)
    case invalidResource(String)
    case http(Int)
}
final class VoiceModelDownloadCoordinator: Sendable {
    static let shared = VoiceModelDownloadCoordinator()
    enum Event: Sendable {
        case progress(VoiceDownloadProgress)
        case waitingForConnectivity
        case readyToPromote
        case failed(Error)
    }
    static func isCurrentNetworkExpensive() async -> Bool { false }
    func configure(stagingDirectory: URL, onEvent: @escaping @Sendable (Event) -> Void) {}
    func reconnect() async {}
    func start(in stagingDirectory: URL, allowExpensiveNetwork: Bool = false) async throws {}
    func cancel() {}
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

    def test_late_progress_after_cancel_is_ignored_while_relaunch_progress_is_accepted(self):
        view = (ROOT / "Apps/HostApp/VoiceInputSettingsView.swift").read_text(encoding="utf-8")
        store = (ROOT / "Packages/VoiceKit/Sources/VoiceKit/VoiceStore.swift").read_text(encoding="utf-8")
        settings = section(view, "@MainActor", "struct VoiceInputSettingsView:")
        read = section(store, "public struct VoiceModel:", "    /// The host is the only writer.")
        remove = store[store.index("    public func remove()"):]
        run_swift("""
import Foundation
import Combine
import os
""" + read + """
    func install(unpack: @Sendable (URL) async throws -> Void) async throws -> VoiceModel { fatalError() }
    func prepareStaging() throws -> URL { staging }
    func discardStaging() throws { try? FileManager.default.removeItem(at: staging) }
    func promoteStaging() throws -> VoiceModel { fatalError() }
""" + remove + """
enum VoicePackageArchive {
    static func unpack(_ url: URL, into: URL) throws { fatalError() }
}
struct VoiceDownloadProgress: Sendable, Equatable {
    let downloadedBytes: Int64
    let totalBytes: Int64
}
enum VoiceModelDownloader {
    enum Failure: Error {
        case invalidManifest
        case sizeMismatch
        case unsupportedEditor
        case insufficientStorage(needed: Int64)
    }
}
enum RecipeInstallError: Error {
    case invalidManifest(String)
    case invalidResource(String)
    case http(Int)
}
final class VoiceModelDownloadCoordinator: Sendable {
    static let shared = VoiceModelDownloadCoordinator()
    enum Event: Sendable {
        case progress(VoiceDownloadProgress)
        case waitingForConnectivity
        case readyToPromote
        case failed(Error)
    }
    private let handler = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
    static func isCurrentNetworkExpensive() async -> Bool { false }
    func configure(stagingDirectory: URL, onEvent: @escaping @Sendable (Event) -> Void) {
        handler.withLock { $0 = onEvent }
    }
    func reconnect() async {}
    func start(in stagingDirectory: URL, allowExpensiveNetwork: Bool = false) async throws {}
    func cancel() {}
    func emit(_ event: Event) { handler.withLock { $0 }?(event) }
}
enum VoicePreferences {
    static let enabled = "enabled", polish = "polish"
    static let suite = UUID().uuidString
    static let defaults = UserDefaults(suiteName: suite)!
    static var isEnabled: Bool { defaults.bool(forKey: enabled) }
    static let store: VoiceStore? = VoiceStore(container: URL(fileURLWithPath: CommandLine.arguments[1]))
}
""" + settings + """
@MainActor func check() async throws {
    defer { VoicePreferences.defaults.removePersistentDomain(forName: VoicePreferences.suite) }
    let screen = VoiceSettings()
    screen.connectBackgroundSession()
    // First progress event after relaunch is accepted.
    let first = VoiceDownloadProgress(downloadedBytes: 50, totalBytes: 100)
    VoiceModelDownloadCoordinator.shared.emit(.progress(first))
    try await Task.sleep(nanoseconds: 50_000_000)
    precondition(screen.busy && screen.progress == first, "Relaunch progress should be accepted")
    // Queue a progress event right before cancelling; it must not re-enable busy after cancel.
    let late = VoiceDownloadProgress(downloadedBytes: 60, totalBytes: 100)
    VoiceModelDownloadCoordinator.shared.emit(.progress(late))
    screen.cancelDownload()
    precondition(!screen.busy && screen.progress == nil)
    try await Task.sleep(nanoseconds: 50_000_000)
    precondition(!screen.busy && screen.progress == nil, "Late progress after cancel must be ignored")
}
""", """
@main struct Check {
    static func main() async throws { try await check() }
}
""", prefix="voice-cancel-progress", library=True)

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
