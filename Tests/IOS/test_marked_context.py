"""Compile the shipping proxy ownership/marked/commit exits against a delayed host."""
import re
import sys
import unittest

from swift_probe import ROOT, run_swift, section, type_source_text


def method(source, name):
    start = re.search(r"^    (?:private |public |override )?func " + name + r"\(", source, re.M).start()
    opening = source.index("{", start)
    depth, cursor = 1, opening + 1
    while depth:
        depth += (source[cursor] == "{") - (source[cursor] == "}")
        cursor += 1
    return source[start:cursor].replace("private func", "func").replace("public func", "func")


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class MarkedContextProductionTests(unittest.TestCase):
    def test_bounded_delayed_context_keeps_complete_commits_and_rejects_moves(self):
        source = type_source_text(ROOT / "Apps/KeyboardExtension", "KeyboardViewController")
        core = (ROOT / "Packages/KeyboardCore/Sources/KeyboardCore/Engine/EngineTypes.swift").read_text()
        context = (ROOT / "Packages/KeyboardCore/Sources/KeyboardCore/Support/ProxyDocumentContext.swift").read_text()
        panel = (ROOT / "Apps/SharedKeyboard/KeyboardPanelView.swift").read_text()
        voice = (ROOT / "Apps/SharedKeyboard/KeyboardDictation.swift").read_text()
        review = (ROOT / "Packages/VoiceKit/Sources/VoiceKit/VoiceReview.swift").read_text()
        lifetime = (ROOT / "Packages/KeyboardCore/Sources/KeyboardCore/Support/KeyboardPanelHostLifetime.swift").read_text()
        document = section(voice, "struct VoiceDocument:", "extension EnvironmentValues")
        target = section(voice, "@MainActor\nenum VoiceTarget", "struct VoiceToolbarButton:")
        host_document = section(source, "voiceDocument: VoiceDocument(", "\n        let hosting = UIHostingController")
        host_document = host_document.removeprefix("voiceDocument: ").removesuffix(")")
        review_actions = "\n".join(method(panel, name) for name in ("dismissReview", "submitReview", "reviewHostLeft"))
        fields = section(source, "    var markedDocument:", "    /// The document this controller currently serves").replace("private ", "")
        methods = "\n".join(method(source, name) for name in (
            "observeMarkedEcho", "observeCancelledMarkedEcho", "writeProxy", "updateMarked",
            "commitOverOwnedMarked", "cancelOwnedMarked", "checkDocumentOwnership",
            "writableDocument", "adoptDocument", "adoptChangedDocument", "stillOwns", "abandonDocumentOwnership",
            "forgetLocalDocumentState", "dispatchCommit", "joinCommits", "writeCommit",
            "noteHostTextFinalized",
            "textDidChange", "selectionDidChange", "syncNeuralContext"))
        mark = section(core, "    /// A display-only replacement", "    /// Conservative visibility")
        program = r'''
import Foundation
struct MarkedComposition: Equatable {
    let text: String
    let selection: NSRange
''' + mark + method(core, "isEchoed") + r'''
}
enum Evidence { case documentContextEcho }
enum Presentation { case idle, inline(evidence: Evidence), awaitingHost, keyboard(reason: String) }
class Backend { var hostInputIsReady = true }
final class RimeBackend: Backend {
    var left = ""
    var enabled = true
    func pauseForDictation() {}
    func resumeAfterDictation() {}
    func setNeuralEnabled(_ enabled: Bool) { self.enabled = enabled }
    func setNeuralContext(_ before: String) { left = before }
    func trimNeuralMemory() { left = "" }
}
final class KeyboardController {
    var isComposingOrDecoding = false
    let retired = false
    var hostIsSecureTextEntry = false
    var hostContextGeneration: UInt64 = 0
    var commitSequence = 0
    weak var host: Subject!
    var session: Session { host.session }
    func insertExternalLiteral(_ text: String) -> Bool {
        guard host.dispatchCommit(text) else { return false }
        commitSequence += 1
        return true
    }
    func cancelTier3Trigger() {}
}
enum VoiceCapture { struct Standby: Sendable { func clear() {} } }
enum VoicePreferences { static let isEnabled = true }
enum KeyboardLifecycleDiagnostics { static func emit(_ event: String, _ fields: [String: String] = [:]) {} }
final class QuickInsert {
    var commits: [String] = []
    func recordCommitted(_ text: String) { commits.append(text) }
}
final class Session {
    let model = RimeBackend()
    var backend: Backend? { model }
    var engine: Backend { model }
    let controller: KeyboardController? = KeyboardController()
    let quickInsert = QuickInsert()
    var presentation = Presentation.idle
    func resetHostContext() { controller?.hostContextGeneration &+= 1 }
    func reportCompositionPresentation(_ value: Presentation) { presentation = value }
}
final class ScriptedProxy {
    var isSecureTextEntry = false
    var hasText: Bool { !document.isEmpty }
    var originalBefore = String(repeating: "原有正文", count: 256)
    var originalAfter = String(repeating: "原有尾文", count: 256)
    var documentContextBeforeInput: String?
    var documentContextAfterInput: String?
    var selectedText: String?
    var mark: String?
    var markSelection = NSRange(location: 0, length: 0)
    var resetsCaretOnUnmark = false
    // Flutter-like host: its proxy context leaves the marked text out, and iOS merges one
    // turn's proxy calls so an empty mark never arrives; older engines then insert at the
    // caret inside the still-marked spelling.
    var hidesMarked = false
    var setMarkedCalls = 0
    var insertCalls = 0
    var delayed = false
    var window: Int? = 80
    var document: String { originalBefore + (mark ?? selectedText ?? "") + originalAfter }
    init() { flush() }
    func flush() {
        let marked = (mark ?? "") as NSString
        let before = originalBefore + marked.substring(to: markSelection.location)
        let after = marked.substring(from: NSMaxRange(markSelection)) + originalAfter
        if mark != nil { selectedText = marked.substring(with: markSelection) }
        if hidesMarked {
            selectedText = nil
            documentContextBeforeInput = originalBefore
            documentContextAfterInput = originalAfter
            return
        }
        documentContextBeforeInput = window.map { String(before.suffix($0)) } ?? before
        documentContextAfterInput = window.map { String(after.prefix($0)) } ?? after
    }
    func setMarkedText(_ text: String, selectedRange: NSRange) {
        setMarkedCalls += 1
        if hidesMarked, text.isEmpty { return }
        selectedText = nil
        mark = text
        markSelection = selectedRange
        if !delayed { flush() }
    }
    func unmarkText() {
        if let mark {
            let marked = mark as NSString
            // Model a host that restores the replacement start when composition ends.
            let caret = resetsCaretOnUnmark ? 0 : NSMaxRange(markSelection)
            originalBefore += marked.substring(to: caret)
            originalAfter = marked.substring(from: caret) + originalAfter
        }
        mark = nil
        markSelection = NSRange(location: 0, length: 0)
        selectedText = nil
        if !delayed { flush() }
    }
    func insertText(_ text: String) {
        insertCalls += 1
        if hidesMarked, let mark {
            let marked = mark as NSString
            originalBefore += marked.substring(to: NSMaxRange(markSelection))
            originalAfter = marked.substring(from: NSMaxRange(markSelection)) + originalAfter
        }
        // Native insertion replaces the whole marked range, including an interior caret.
        originalBefore += text
        mark = nil
        markSelection = NSRange(location: 0, length: 0)
        selectedText = nil
        if !delayed { flush() }
    }
}
protocol UITextInput {}
class InputController {
    func textDidChange(_ input: UITextInput?) {}
    func selectionDidChange(_ input: UITextInput?) {}
}
final class Subject: InputController {
    static weak var boundHost: Subject?
    var isBoundHost: Bool { Self.boundHost === self }
    let session: Session! = Session()
    let isOnScreen = true
    let hostInBackground = false
    let hasFullAccess = true
    let voiceStandby = VoiceCapture.Standby()
    var voiceDocument: VoiceDocument { ''' + host_document + r''' }
    var lastSyncedNeuralDocID: UUID?
    func RimeDocumentIdentifier(_ proxy: ScriptedProxy) -> UUID? { identity }
    let textDocumentProxy = ScriptedProxy()
    var identity: UUID? = UUID()
    var proxyWriteInProgress = false
    var lastSyncedNeuralContext: String?
    var hostDocumentAttachPending = false
    var expectedContext: ProxyDocumentContext?
    var activeDocumentID: UUID?
    var inlineCompositionEnabled = true
    var clears = 0
''' + fields + r'''
    override init() {
        super.init()
        Self.boundHost = self
        session.controller?.host = self
        activeDocumentID = identity
        expectedContext = proxyContext
    }
    func documentIdentity() -> UUID? {
        if identity == nil { abandonDocumentOwnership() }
        return identity
    }
    func clearComposition() { clears += 1 }
    func refreshHostTraits() {
        session.controller?.hostIsSecureTextEntry = textDocumentProxy.isSecureTextEntry
    }
    func attachToHostDocument() {}
    func scheduleHostTraitsRefresh() {}
''' + methods + r'''
}
''' + lifetime + document + target + review + r'''
final class ReviewPanel {
    let panelHostLifetime: KeyboardPanelHostLifetime? = KeyboardPanelHostLifetime { true }
    var voiceReview: PendingVoiceReview?
''' + review_actions + r'''
}
let panel = ReviewPanel()
let host = Subject()
let field = host.identity
let voiceOutput = VoiceTarget.Destination(
    valid: { host.activeDocumentID == field && host.identity == field },
    pause: {}, resume: {}, insert: host.dispatchCommit)
let pending = PendingVoiceReview(review: VoiceReview(text: "明天", choices: []), destination: voiceOutput)
var draft = VoiceReview.Draft(pending.review)
draft.replace(draft.words[0].id, with: "后天")
panel.voiceReview = pending
host.session.model.hostInputIsReady = false
precondition(!panel.submitReview(pending, text: draft.text) && panel.voiceReview?.id == pending.id)
host.session.model.hostInputIsReady = true
host.textDocumentProxy.delayed = true
let beforeReview = host.textDocumentProxy.originalBefore
precondition(panel.submitReview(pending, text: draft.text) && panel.voiceReview == nil)
precondition(!panel.submitReview(pending, text: draft.text))
host.textDocumentProxy.flush()
precondition(host.textDocumentProxy.originalBefore == beforeReview + draft.text, "delayed echo must not cause a duplicate")
let next = PendingVoiceReview(review: pending.review, destination: voiceOutput)
panel.voiceReview = next
panel.dismissReview(pending)
let center = NotificationCenter()
let event = Notification.Name("disappear")
let observer = center.addObserver(forName: event, object: nil, queue: nil) { panel.reviewHostLeft($0) }
KeyboardPanelHostLifetime { false }.notifyDisappearance(name: event, center: center)
precondition(panel.voiceReview?.id == next.id)
panel.panelHostLifetime!.notifyDisappearance(name: event, center: center)
precondition(panel.voiceReview == nil && !panel.submitReview(next, text: draft.text))
center.removeObserver(observer)
panel.voiceReview = next
host.identity = UUID()
precondition(!panel.submitReview(next, text: draft.text) && panel.voiceReview == nil)
print("PASS retrying an undelivered review, delayed echo, host suspension and switching fields")

// Each step below is a separate main-queue turn unless it says otherwise.
func nextTurn() { RunLoop.main.run(until: Date()) }

// Two identical paragraphs can leave the proxy's entire visible window
// unchanged when the user selects another occurrence of the same word.
MainActor.assumeIsolated {
    let padding = String(repeating: "一段正文", count: 24)
    var misplaced: [String] = []
    for reviewing in [false, true] {
        let selected = reviewing ? "原文" : nil
        let paragraph = padding + (selected ?? "") + padding
        let editor = Subject()
        let proxy = editor.textDocumentProxy
        proxy.originalBefore = padding
        proxy.selectedText = selected
        proxy.originalAfter = padding + paragraph
        proxy.flush()
        editor.selectionDidChange(nil)
        let output = VoiceTarget.keyboard(editor.session.controller!, editor.voiceDocument).destination()!
        let pending = PendingVoiceReview(review: VoiceReview(text: "定稿", choices: []), destination: output)
        if reviewing { panel.voiceReview = pending }
        proxy.originalBefore = paragraph + padding
        proxy.originalAfter = padding
        proxy.flush()
        editor.selectionDidChange(nil)
        let sent = reviewing ? panel.submitReview(pending, text: "定稿") : output.valid() && output.insert("定稿")
        if sent || proxy.document != paragraph + paragraph {
            misplaced.append(reviewing ? "review" : "direct")
        }
        precondition(panel.voiceReview == nil)
        let fresh = VoiceTarget.keyboard(editor.session.controller!, editor.voiceDocument).destination()!
        precondition(fresh.valid() && fresh.insert("新位置") && !fresh.valid())
    }
    precondition(misplaced.isEmpty, "dictation replaced another occurrence: \(misplaced)")

    // Starting the next take before the host echoes the previous insert
    // must not prevent dictation at that same insertion point.
    let editor = Subject()
    precondition(editor.dispatchCommit("刚输入"))
    let output = VoiceTarget.keyboard(editor.session.controller!, editor.voiceDocument).destination()!
    editor.selectionDidChange(nil)
    precondition(output.valid() && output.insert("新听写") && !output.valid())
    precondition(editor.textDocumentProxy.originalBefore.hasSuffix("刚输入新听写"))
}

// Clearing a host field after committing must clear the model even when
// the proxy reports nil for the empty left side.
let moved = Subject()
let proxy = moved.textDocumentProxy
let model = moved.session.model
proxy.originalBefore = ""
proxy.originalAfter = ""
proxy.flush()
moved.textDidChange(nil)
precondition(moved.dispatchCommit("我的AirTag"))
moved.textDidChange(nil)
precondition(model.left == "我的AirTag")
proxy.originalBefore = ""
proxy.flush()
proxy.documentContextBeforeInput = nil
moved.textDidChange(nil)
precondition(model.left.isEmpty, "sending a message clears the model context")
precondition(moved.dispatchCommit("你好"))
moved.textDidChange(nil)
precondition(model.left == "你好")
proxy.documentContextBeforeInput = nil
proxy.documentContextAfterInput = nil
moved.selectionDidChange(nil)
precondition(model.left == "你好", "a host can hide both sides of the caret")
proxy.documentContextAfterInput = "其他文字"
moved.selectionDidChange(nil)
precondition(model.left == "你好", "right-side access alone does not locate the caret")
proxy.originalAfter = proxy.originalBefore
proxy.originalBefore = ""
proxy.flush()
proxy.documentContextBeforeInput = nil
moved.selectionDidChange(nil)
precondition(model.left.isEmpty, "the committed text is now to the right of the caret")
print("PASS a cleared field and a move before committed text reset the model context")

// An ordinary short mark in a long document: context lengths differ on each read.
let windowed = Subject()
let original = windowed.textDocumentProxy.document
windowed.textDocumentProxy.delayed = true
windowed.updateMarked(MarkedComposition(text: "ni hao"))
windowed.textDocumentProxy.window = 50
windowed.textDocumentProxy.flush()
windowed.textDidChange(nil)
precondition(windowed.clears == 0 && windowed.lastEchoedMarked != nil)
windowed.textDocumentProxy.window = 256
windowed.textDocumentProxy.flush()
windowed.selectionDidChange(nil)
precondition(windowed.clears == 0)
windowed.textDocumentProxy.delayed = false
precondition(windowed.dispatchCommit("你好"))
precondition(windowed.textDocumentProxy.document == original.replacingOccurrences(of: windowed.textDocumentProxy.originalAfter,
    with: "你好" + windowed.textDocumentProxy.originalAfter))
precondition(windowed.session.quickInsert.commits == ["你好"])
print("PASS short composition in long document with delayed 50/256-unit context windows")

// Crossing the inline budget cancels only the owned short mark. Its delayed
// cancellation acknowledgement must not cancel the still-live engine composition.
let growing = Subject()
let before = growing.textDocumentProxy.originalBefore
let after = growing.textDocumentProxy.originalAfter
let short = String(repeating: "n", count: 32)
growing.updateMarked(MarkedComposition(text: short))
growing.textDocumentProxy.delayed = true
let long = String(repeating: "长组合👩🏽‍💻", count: 256)
growing.updateMarked(MarkedComposition(text: long))
precondition(growing.keyboardOnlyComposition && growing.clears == 0)
growing.textDocumentProxy.window = 50
growing.textDocumentProxy.flush()
growing.textDidChange(nil)
precondition(growing.clears == 0 && growing.markedDocument == nil)
let calls = growing.textDocumentProxy.setMarkedCalls
growing.updateMarked(MarkedComposition(text: long + "继续输入"))
growing.updateMarked(MarkedComposition(text: "n"))
precondition(growing.textDocumentProxy.setMarkedCalls == calls, "remain keyboard-only for this composition")
growing.textDocumentProxy.delayed = false
precondition(growing.dispatchCommit(long))
precondition(growing.textDocumentProxy.document == before + long + after)
precondition(growing.textDocumentProxy.insertCalls == 1 && growing.session.quickInsert.commits == [long])
nextTurn()
growing.updateMarked(nil)
growing.updateMarked(MarkedComposition(text: "ni"))
precondition(growing.pendingMarked?.text == "ni", "next composition can use inline display again")
print("PASS long Unicode composition, delayed cancellation, whole single commit and subsequent input")

// A prefilled selection is replaced once; the next composition must append even
// when the host restores the replacement-start caret from unmarkText.
for reset in [false, true] {
    for commit in ["你好", "👩🏽‍💻e\u{301}", "ni hao"] {
        for (head, tail) in [("", ""), ("左👈", "👉右")] {
            let replacement = Subject()
            let proxy = replacement.textDocumentProxy
            proxy.originalBefore = head
            proxy.originalAfter = tail
            proxy.selectedText = "预填内容👋"
            proxy.resetsCaretOnUnmark = reset
            proxy.flush()
            replacement.expectedContext = replacement.proxyContext
            replacement.updateMarked(MarkedComposition(text: "ni hao"))
            precondition(replacement.dispatchCommit(commit))
            precondition(proxy.document == head + commit + tail && proxy.mark == nil)
            nextTurn()
            replacement.updateMarked(MarkedComposition(text: "ma"))
            precondition(replacement.dispatchCommit("吗"))
            precondition(proxy.document == head + commit + "吗" + tail, "replacement must leave the caret after committed text")
            precondition(proxy.documentContextBeforeInput == head + commit + "吗" && proxy.documentContextAfterInput == tail)
        }
    }
}
// Keep the insertion point inside an ordinary document and replace a marked
// range whose own caret is in the middle (UTF-16, including emoji).
let interior = Subject()
let interiorProxy = interior.textDocumentProxy
interiorProxy.originalBefore = "左👈"
interiorProxy.originalAfter = "👉右"
interiorProxy.flush()
interior.expectedContext = interior.proxyContext
interior.updateMarked(MarkedComposition(text: "👩🏽‍💻ni", selection: NSRange(location: 7, length: 0)))
precondition(interior.dispatchCommit("你"))
precondition(interiorProxy.document == "左👈你👉右" && interiorProxy.mark == nil)
precondition(interiorProxy.documentContextBeforeInput == "左👈你" && interiorProxy.documentContextAfterInput == "👉右")
print("PASS selected prefill replacement, subsequent append, equal commit, Unicode and interior composition caret")

// One turn of proxy writes reaches the host as one batch with its unmark applied
// last: a mark written in the turn of a commit would be finalized as typed text.
let burst = Subject()
let burstBefore = burst.textDocumentProxy.originalBefore
let burstAfter = burst.textDocumentProxy.originalAfter
burst.updateMarked(MarkedComposition(text: "ni"))
precondition(burst.dispatchCommit("你"))
let burstCalls = burst.textDocumentProxy.setMarkedCalls
burst.updateMarked(MarkedComposition(text: "g"))
burst.updateMarked(MarkedComposition(text: "gao"))
precondition(burst.textDocumentProxy.setMarkedCalls == burstCalls && burst.pendingMarked == nil)
nextTurn()
precondition(burst.textDocumentProxy.setMarkedCalls == burstCalls + 1 && burst.pendingMarked?.text == "gao")
precondition(burst.clears == 0)
precondition(burst.dispatchCommit("好"))
burst.updateMarked(MarkedComposition(text: "x"))
precondition(burst.dispatchCommit("x"))
nextTurn()
precondition(burst.pendingMarked == nil && burst.textDocumentProxy.setMarkedCalls == burstCalls + 1)
precondition(burst.textDocumentProxy.document == burstBefore + "你好x" + burstAfter && burst.clears == 0)
print("PASS a mark after a commit in the same turn waits for the next turn; a later commit drops it")

// The same batch rule puts a mark typed over a composition before the word it confirms, unless
// both arrive as one insertion.
let joined = Subject()
let joinedBefore = joined.textDocumentProxy.originalBefore
let joinedAfter = joined.textDocumentProxy.originalAfter
joined.updateMarked(MarkedComposition(text: "ni"))
let joinedWritten = joined.joinCommits {
    precondition(joined.dispatchCommit("你"))
    joined.updateMarked(nil)
    return joined.dispatchCommit("，")
}
precondition(joinedWritten && joined.textDocumentProxy.insertCalls == 1)
precondition(joined.textDocumentProxy.document == joinedBefore + "你，" + joinedAfter && joined.clears == 0)
nextTurn()
joined.updateMarked(MarkedComposition(text: "hao"))
precondition(!joined.joinCommits { _ = joined.dispatchCommit("好"); joined.updateMarked(MarkedComposition(text: "a")); return false })
nextTurn()
precondition(joined.textDocumentProxy.insertCalls == 2 && joined.pendingMarked?.text == "a")
joined.identity = UUID()
precondition(!joined.joinCommits { joined.dispatchCommit("旧") } && joined.textDocumentProxy.insertCalls == 2)
print("PASS a mark typed over a composition lands after the word, in one insertion")

for change in 0..<4 {
    let external = Subject()
    external.updateMarked(MarkedComposition(text: "ni"))
    let calls = external.textDocumentProxy.setMarkedCalls
    switch change {
    case 0: external.textDocumentProxy.documentContextBeforeInput = "别处"
    case 1: external.textDocumentProxy.documentContextAfterInput = "别处"
    case 2: external.textDocumentProxy.selectedText = "选区"
    default: external.identity = UUID()
    }
    external.selectionDidChange(nil)
    precondition(external.clears > 0 && external.pendingMarked == nil)
    precondition(external.textDocumentProxy.setMarkedCalls == calls, "external move must not mutate the host")
}
let changed = Subject()
changed.updateMarked(MarkedComposition(text: "ni"))
changed.identity = UUID()
precondition(!changed.dispatchCommit("旧提交"))
precondition(changed.textDocumentProxy.insertCalls == 0 && changed.session.quickInsert.commits.isEmpty)
print("PASS external moves, selections and document changes still reject stale writes")

// A slow host replaces its field (a clear that recreates the editor) and the next key arrives
// before any callback. Taking the field over before the key keeps the key; only the old
// field's composition goes. Without that, the key's own write is refused with the old one.
let replaced = Subject()
replaced.updateMarked(MarkedComposition(text: "ni"))
replaced.identity = UUID()
replaced.adoptChangedDocument()
precondition(replaced.activeDocumentID == replaced.identity && replaced.clears == 1)
precondition(replaced.writableDocument() == replaced.identity, "the key writes into the new field")
replaced.updateMarked(MarkedComposition(text: "n"))
precondition(replaced.pendingMarked?.text == "n" || replaced.markedDocument == replaced.identity)
let unchanged = Subject()
unchanged.updateMarked(MarkedComposition(text: "ni"))
unchanged.adoptChangedDocument()
precondition(unchanged.clears == 0, "the same field keeps its composition")
print("PASS a key after a replaced field types into the new field")

// The first key can beat all text and selection callbacks from the new field.
let switching = Subject()
let fieldProxy = switching.textDocumentProxy
fieldProxy.originalBefore = "上一个输入框。"
fieldProxy.originalAfter = ""
fieldProxy.flush()
switching.textDidChange(nil)
precondition(switching.session.model.left == "上一个输入框。")
switching.identity = UUID()
fieldProxy.originalBefore = "新输入框"
fieldProxy.flush()
switching.adoptChangedDocument()
precondition(switching.session.model.left == "新输入框", "the first key must use the new prefix")
switching.identity = UUID()
fieldProxy.originalBefore = ""
fieldProxy.flush()
fieldProxy.documentContextBeforeInput = nil
switching.adoptChangedDocument()
precondition(switching.session.model.left.isEmpty, "a new empty field must not inherit the previous prefix")
switching.identity = UUID()
fieldProxy.isSecureTextEntry = true
switching.adoptChangedDocument()
precondition(switching.session.controller?.hostIsSecureTextEntry == true && !switching.session.model.enabled,
             "the first key must use the secure field's privacy policy")
switching.identity = nil
switching.adoptChangedDocument()
switching.identity = UUID()
fieldProxy.isSecureTextEntry = false
fieldProxy.originalBefore = "恢复输入"
fieldProxy.flush()
switching.adoptChangedDocument()
precondition(switching.session.controller?.hostIsSecureTextEntry == false && switching.session.model.enabled
             && switching.session.model.left == "恢复输入")
print("PASS a switched field supplies its own privacy and context before the first key")

// A host that never echoes the mark still has it: the commit must replace it and
// leave the caret after the result, as the system keyboard's re-mark and unmark do.
let hidden = Subject()
let hiddenProxy = hidden.textDocumentProxy
hiddenProxy.originalBefore = "左"
hiddenProxy.originalAfter = "右"
hiddenProxy.window = nil
hiddenProxy.hidesMarked = true
hiddenProxy.flush()
hidden.expectedContext = hidden.proxyContext
hidden.updateMarked(MarkedComposition(text: "ni hao"))
precondition(hidden.lastEchoedMarked == nil && hiddenProxy.mark == "ni hao")
precondition(hidden.dispatchCommit("你好"))
precondition(hiddenProxy.document == "左你好右" && hiddenProxy.mark == nil, "the spelling must not stay in the field")
nextTurn()
hidden.updateMarked(MarkedComposition(text: "ma"))
precondition(hidden.dispatchCommit("吗"))
precondition(hiddenProxy.document == "左你好吗右" && hiddenProxy.documentContextBeforeInput == "左你好吗")
print("PASS a host that hides marked text gets the whole mark replaced with the caret after it")
'''
        print(run_swift(context, program, prefix="marked-context"), end="")


if __name__ == "__main__":
    unittest.main()
