import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

// MARK: - Main key row (letters / numbers / symbols, full width)

private struct KeyboardKeyHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 50 }
private struct KeyboardPopupSurfaceKey: EnvironmentKey { static let defaultValue: UIView? = nil }

/// The live gate is checked at touch-down and takeover so pending input keeps its keys.
struct KeyboardCursorSwipe {
    let isActive: () -> Bool
    let isIdle: () -> Bool
    let move: (Int) -> Void
}

/// The Delete key's slide-to-mark and optional swipe-up-to-clear gestures; the live gates are checked only when a gesture starts.
struct KeyboardDeleteSwipe {
    /// Starts marking; false leaves Delete exactly as without the setting.
    let begin: () -> Bool
    let reach: () -> Int
    let update: (Int) -> Void
    let end: (_ commit: Bool) -> Void
    /// Optional swipe-up on Delete to clear uncommitted composition (setting-gated, off by default).
    var clearComposition: () -> Bool = { false }
}

private struct KeyboardDeleteSwipeKey: EnvironmentKey { static var defaultValue: KeyboardDeleteSwipe? { nil } }
extension EnvironmentValues {
    var keyboardDeleteSwipe: KeyboardDeleteSwipe? {
        get { self[KeyboardDeleteSwipeKey.self] }
        set { self[KeyboardDeleteSwipeKey.self] = newValue }
    }
}

private struct KeyboardCursorSwipeKey: EnvironmentKey { static var defaultValue: KeyboardCursorSwipe? { nil } }
extension EnvironmentValues {
    var keyboardCursorSwipe: KeyboardCursorSwipe? {
        get { self[KeyboardCursorSwipeKey.self] }
        set { self[KeyboardCursorSwipeKey.self] = newValue }
    }
    var keyboardKeyHeight: CGFloat {
        get { self[KeyboardKeyHeightKey.self] }
        set { self[KeyboardKeyHeightKey.self] = newValue }
    }
    var keyboardPopupSurface: UIView? {
        get { self[KeyboardPopupSurfaceKey.self] }
        set { self[KeyboardPopupSurfaceKey.self] = newValue }
    }
}

/// The same clipped, panel-local overlay is used in both the app and the extension.
/// Overlay host for key callouts and popups. Passes touches through to the keycaps beneath
/// by default; only explicitly interactive subviews (such as a pinned scrollable keyboard
/// switcher menu and its dismiss backdrop) claim hits.
final class KeyboardPopupHostView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event), hit !== self else { return nil }
        return hit
    }
}

struct KeyboardPopupSurface: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView {
        view.isUserInteractionEnabled = view is KeyboardPopupHostView
        view.clipsToBounds = true
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Value snapshot of the key-area render inputs (see `KeyboardPanelView.keyAreaRenderToken`).
struct KeyAreaRenderToken: Equatable {
    let phoneMetrics: PhoneKeypadMetrics?
    let controller: ObjectIdentifier
    let hostBindingTick: Int
    let keyAreaGeneration: Int
    let page: KeyboardPage
    let keyHeight: CGFloat
    let appearance: KeyboardAppearance
    let preferredLayoutID: String?
    let definitionInputsRevision: UInt64
    let shuangpinHintEnabled: Bool
    let shuangpinHintPresetID: String?
    let shuangpinHintLabels: [String: String]
    let shuangpinHintRevision: UInt64
    let activeDefinition: LayoutDefinition?
    let pageDefinition: KeyboardPageDefinition?
    let split: ActiveLayoutSplit?
    let layout: KeyboardLayoutKind
    let selectedSchemaID: String
    let inputMode: InputMode
    let isEnglishMode: Bool
    let shiftState: ShiftState
    let isComposing: Bool
    let usesASCIIPunctuation: Bool
    /// Automatic captions follow the scheme's language; a scheme switch must redraw the rows.
    let inputLanguage: InputLanguageProfile
    /// Panel-local symbol language after override/page-default/controller resolution; the language
    /// key, symbol pages and paired literal faces redraw from it.
    let symbolMarks: KeyboardNumericMarks
    let returnKeyTitle: String
    let isReturnKeyEnabled: Bool
    let schemaAlphabet: String
    let publishedKeyboards: [UserKeyboard]
    /// The keyboard menu also lists the other packages' keyboards, which change on their own.
    let otherPackageKeyboards: [OtherPackageKeyboard]
    /// URL and email fields change the marks beside the space bar.
    let hostFieldMarks: KeyboardControlPolicy.FieldMarks
    let quickSymbols: String
    let layoutHintName: String?
    let layoutHintToken: UUID?
    let hasKeyAlternates: Bool
    let hasSystemKeyboardSwitch: Bool
    let allowsCursorMovement: Bool
    /// The letter page's utility key types punctuation or opens symbols depending on the paired
    /// 123 page, which can change without any other token input.
    let numericPageReachesSymbols: Bool
    /// Authored symbol-lock keys redraw their selected state; the token is what lets the gate see it.
    let symbolPageLocked: Bool
    /// The row symbol page's switch turns between its extra everyday-marks page and the usual rows.
    let showsEverydayMarksPage: Bool
    /// The open category of a categorized authored page (its rail and grid render inside the gate).
    let symbolCategoryID: String
    /// An authored page swaps its main area for the expanded candidate list inside the gate.
    let showsExpandedCandidates: Bool
}

/// `.equatable()` gate: while the token is unchanged SwiftUI skips recomputing `content`, and subviews'
/// environment dependencies (appearance, disabled state) still update as usual.
struct KeyAreaRenderGate<Content: View>: View, Equatable {
    let token: KeyAreaRenderToken
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }

    var body: some View { content() }
}

/// A native inert control keeps gap routing from turning the split into a key.
struct KeyboardSplitGap: UIViewRepresentable {
    func makeUIView(context: Context) -> UIControl {
        let view = UIControl()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.001)
        view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ uiView: UIControl, context: Context) {}
}

struct WeightedKeyRow: View {
    @Environment(\.keyboardKeyHeight) private var keyHeight
    let caps: [KeyCap]
    var edgeUnits: CGFloat = 0
    var alternates: (KeyCap) -> [KeyCap] = { _ in [] }
    var isEnabled: (KeyCap) -> Bool = { _ in true }
    var showsKeyPreview = false
    var visualRole: String? = nil
    var split: ActiveLayoutSplit? = nil
    var rowIndex = 0
    var fixedKeyWidth: CGFloat? = nil
    var splitGap: CGFloat? = nil
    let onTap: (KeyCap) -> Void

    var body: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 4
            let gap = splitGap ?? CGFloat(split?.gap(width: Double(geometry.size.width), keyCount: caps.count) ?? 0)
            let boundary = split?.breakIndex(row: rowIndex, keyCount: caps.count)
            let available = max(geometry.size.width - spacing * CGFloat(max(caps.count - 1, 0)) - gap, 0)
            let total = max(caps.reduce(CGFloat.zero) { $0 + CGFloat($1.width) } + edgeUnits * 2, 1)
            let width = { (cap: KeyCap) in fixedKeyWidth ?? (available * CGFloat(cap.width) / total) }
            // A space bar cut in two by the split is drawn as one key across the gutter.
            let joinsSpace =
                boundary.map { $0 > 0 && $0 < caps.count && caps[$0 - 1].action == .space && caps[$0].action == .space }
                ?? false
            HStack(spacing: spacing) {
                ForEach(Array(caps.enumerated()), id: \.element.id) { index, cap in
                    if index == boundary, gap > 0, !joinsSpace {
                        KeyboardSplitGap().frame(width: gap - spacing, height: keyHeight)
                    }
                    if !(joinsSpace && index == boundary) {
                        AlternateCharacterKey(
                            cap: cap, alternates: alternates(cap),
                            showsKeyPreview: showsKeyPreview,
                            visualRole: visualRole, onSelect: onTap
                        )
                        .disabled(!isEnabled(cap))
                        .opacity(isEnabled(cap) ? 1 : 0.45)
                        .frame(
                            width: joinsSpace && index == (boundary ?? 0) - 1
                                ? width(cap) + width(caps[index + 1]) + gap + spacing
                                : width(cap),
                            height: keyHeight)
                    }
                }
            }
            .padding(
                .horizontal,
                fixedKeyWidth.map { max(0, (available - $0 * CGFloat(caps.count)) / 2) }
                    ?? (available * edgeUnits / total))
        }
        .frame(height: keyHeight)
    }
}

/// A background anchor keeps the candidate band outside the recognizer's input region.
struct KeyboardCursorDragSurface: UIViewRepresentable {
    @Environment(\.keyboardCursorSwipe) private var cursorSwipe
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context: Context) -> KeyboardCursorDragAnchor { KeyboardCursorDragAnchor() }
    func updateUIView(_ view: KeyboardCursorDragAnchor, context: Context) {
        view.cursorSwipe = isEnabled ? cursorSwipe : nil
    }
    static func dismantleUIView(_ view: KeyboardCursorDragAnchor, coordinator: ()) { view.detach() }
}

/// SwiftUI flick keys have no UIControl ancestor, so their backgrounds declare ownership.
struct KeyboardSidewaysGestureOwner: UIViewRepresentable {
    func makeUIView(context: Context) -> KeyboardSidewaysOwnerView { KeyboardSidewaysOwnerView() }
    func updateUIView(_ view: KeyboardSidewaysOwnerView, context: Context) {}
}

final class KeyboardSidewaysOwnerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension Notification.Name {
    static let keyboardKeyInteractionDidEngage = Notification.Name("keyboardKeyInteractionDidEngage")
}

final class KeyboardCursorDragAnchor: UIView, UIGestureRecognizerDelegate {
    var cursorSwipe: KeyboardCursorSwipe? {
        didSet { if !isIdle { drag.yieldToInteraction() } }
    }
    private var steppedX: CGFloat = 0
    private var dragging = false
    private lazy var drag = KeyboardCursorDragRecognizer(target: self, action: #selector(trackDrag))

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        drag.delegate = self
        drag.cancelsTouchesInView = true
        drag.delaysTouchesBegan = false
        drag.delaysTouchesEnded = false
        drag.isIdle = { [weak self] in self?.isIdle == true }
        drag.canStart = { [weak self] delta in
            KeyboardCursorDragPolicy.canBegin(
                settingOn: self?.cursorSwipe?.isActive() == true,
                isComposing: false, hasPendingCodes: false, isIdle: self?.isIdle == true,
                ownership: .keyboard, dx: Double(delta.x), dy: Double(delta.y))
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyInteractionDidEngage), name: .keyboardKeyInteractionDidEngage, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        // The recognizer must be an ancestor of represented keys to receive their touches.
        // The extension has a routing input view; embedded keyboards use their hosting root.
        var root: UIView = self
        while let parent = root.superview, !(parent is UIWindow), !(root is FeedbackInputView) { root = parent }
        root.addGestureRecognizer(drag)
    }

    func detach() {
        drag.view?.removeGestureRecognizer(drag)
        finishDragging()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard isIdle, bounds.contains(touch.location(in: self)) else { return false }
        // FeedbackInputView routes gaps to nearby keys. Delete already acts on touch-down,
        // before a 14 pt drag can begin, so a touch that deletes must never also move the caret.
        // Gaps routed to dual-letter, kana, Space or Delete owners keep their gesture; gaps
        // routed to ordinary keys can drag the caret. Ownership follows the routed hit.
        var ancestor = touch.view
        while let view = ancestor {
            if view is UIScrollView { return false }
            if view is CursorSpaceKey.SpaceButton || view is RepeatingDeleteKey.DeleteButton { return false }
            if let key = view as? AlternateCharacterKey.CharacterButton {
                guard !key.ownsSidewaysGesture else { return false }
            }
            if view === drag.view { break }
            ancestor = view.superview
        }
        return !ownsSidewaysGesture(in: drag.view, touch: touch)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // The first touch may be a tap preview, but an engaged hold or menu owns every later move.
    // Live checks and hold notifications prevent a caret drag from reclaiming that interaction.
    private var isIdle: Bool {
        guard cursorSwipe?.isActive() == true, cursorSwipe?.isIdle() == true,
            interactionsAreIdle(in: drag.view)
        else { return false }
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController, controller.presentedViewController != nil { return false }
            responder = current.next
        }
        return true
    }

    private func interactionsAreIdle(in view: UIView?) -> Bool {
        guard let view, !view.isHidden, view.alpha > 0 else { return true }
        if let key = view as? AlternateCharacterKey.CharacterButton, key.didHold || key.popup != nil { return false }
        if let key = view as? CursorSpaceKey.SpaceButton, key.isTracking { return false }
        if let key = view as? RepeatingDeleteKey.DeleteButton, key.isTracking { return false }
        if view.gestureRecognizers?.contains(where: {
            $0 !== drag && ($0.state == .began || $0.state == .changed)
        }) == true {
            return false
        }
        return view.subviews.allSatisfy { interactionsAreIdle(in: $0) }
    }

    @objc private func keyInteractionDidEngage(_ notification: Notification) {
        guard let key = notification.object as? UIView, let root = drag.view, key.isDescendant(of: root) else { return }
        drag.yieldToInteraction()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool { isIdle }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Caret dragging is the last taker; a competing recognizer must get its decision first.
        true
    }

    private func ownsSidewaysGesture(in view: UIView?, touch: UITouch) -> Bool {
        guard let view, !view.isHidden, view.alpha > 0 else { return false }
        if view is KeyboardSidewaysOwnerView, view.bounds.contains(touch.location(in: view)) { return true }
        return view.subviews.contains { ownsSidewaysGesture(in: $0, touch: touch) }
    }

    @objc private func trackDrag() {
        switch drag.state {
        case .began:
            steppedX = 0
            dragging = true
            if KeyLabelFade.shared.setDragging(true, reduceMotion: UIAccessibility.isReduceMotionEnabled) {
                KeyboardFeedbackService.shared.caretModeEntered()
            }
            step()
        case .changed:
            step()
        case .ended, .cancelled, .failed:
            finishDragging()
        default: break
        }
    }

    private func step() {
        let step = CGFloat(KeyboardCursorDragPolicy.stepWidth)
        let offset = Int((drag.translation.x - steppedX) / step)
        guard offset != 0 else { return }
        steppedX += CGFloat(offset) * step
        cursorSwipe?.move(offset)
    }

    private func finishDragging() {
        guard dragging else { return }
        dragging = false
        KeyLabelFade.shared.setDragging(false, reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }
}

final class KeyboardCursorDragRecognizer: UIGestureRecognizer {
    var canStart: ((CGPoint) -> Bool)?
    var isIdle: (() -> Bool)?
    private var attempt = KeyboardCursorDragPolicy.Attempt()
    private var trackingTouch = false

    func yieldToInteraction() {
        guard trackingTouch, state == .possible else { return }
        _ = attempt.observe(isIdle: false)
        state = .failed
    }
    private var origin: CGPoint = .zero
    private(set) var translation: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touches.count == 1, numberOfTouches == 1, let touch = touches.first else {
            state = state == .possible ? .failed : .cancelled
            return
        }
        trackingTouch = true
        origin = touch.location(in: view)
        if !attempt.observe(isIdle: isIdle?() == true) { state = .failed }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: view)
        translation = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        if state == .possible {
            guard attempt.observe(isIdle: isIdle?() == true) else {
                state = .failed
                return
            }
            if canStart?(translation) == true { state = .began }
        } else if state == .began || state == .changed {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .possible ? .failed : .ended
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
    override func reset() {
        super.reset()
        attempt = KeyboardCursorDragPolicy.Attempt()
        trackingTouch = false
        translation = .zero
    }
}

/// Songyan Pinyin–exclusive glide typing touch overlay mounted beside `KeyboardCursorDragSurface`.
/// Draws a tapered comet trail on `popupSurface` and hands completed gestures to `KeyboardGlideTyping`.
struct KeyboardGlideSurface: UIViewRepresentable {
    @Environment(\.keyboardGlideTyping) private var glideTyping
    @Environment(\.keyboardPopupSurface) private var popupSurface
    @Environment(\.keyboardAppearance) private var appearance
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context: Context) -> KeyboardGlideAnchor { KeyboardGlideAnchor() }
    func updateUIView(_ view: KeyboardGlideAnchor, context: Context) {
        view.glideTyping = isEnabled ? glideTyping : nil
        view.trailHost = popupSurface
        view.trailColor = appearance.uiAccentForeground
    }
    static func dismantleUIView(_ view: KeyboardGlideAnchor, coordinator: ()) { view.detach() }
}

final class KeyboardGlideAnchor: UIView, UIGestureRecognizerDelegate {
    var glideTyping: KeyboardGlideTyping? {
        didSet {
            if glideTyping == nil {
                if recognizer.state == .began || recognizer.state == .changed {
                    oldValue?.onCancel()
                    recognizer.state = .cancelled
                    clearTrail(animated: false)
                } else {
                    recognizer.yieldToInteraction()
                }
            }
        }
    }
    weak var trailHost: UIView?
    var trailColor: UIColor = .systemBlue

    private lazy var recognizer = KeyboardGlideRecognizer(target: self, action: #selector(handleGlide))
    private var trailLayer: CAShapeLayer?
    private var fadeWorkItem: DispatchWorkItem?
    private var activeCenters: [GlideKeyCenter] = []
    private var finishedByRollover = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = true
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.anchor = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyInteractionDidEngage), name: .keyboardKeyInteractionDidEngage, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        var root: UIView = self
        while let parent = root.superview, !(parent is UIWindow), !(root is FeedbackInputView) { root = parent }
        root.addGestureRecognizer(recognizer)
    }

    func detach() {
        if recognizer.state == .began || recognizer.state == .changed {
            glideTyping?.onCancel()
        }
        recognizer.view?.removeGestureRecognizer(recognizer)
        clearTrail(animated: false)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func keyInteractionDidEngage(_ notification: Notification) {
        guard let key = notification.object as? UIView, let root = recognizer.view, key.isDescendant(of: root) else {
            return
        }
        recognizer.yieldToInteraction()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer.state == .began || recognizer.state == .changed {
            // Two-thumb roll-over: finish the active glide synchronously before the second finger's
            // button press runs so Space / punctuation / Backspace chains cleanly in FIFO order.
            if !finishedByRollover {
                finishedByRollover = true
                let points = recognizer.points
                let centers = activeCenters
                lastLivePreviewAt = 0
                clearTrail(animated: true)
                if points.count >= 2, !centers.isEmpty {
                    glideTyping?.onFinish(points, centers)
                } else {
                    glideTyping?.onCancel()
                }
            }
            recognizer.state = .ended
            return false
        }
        guard recognizer.state == .possible, recognizer.numberOfTouches == 0,
            glideTyping?.isActive() == true, glideTyping?.isIdle() == true,
            bounds.contains(touch.location(in: self)),
            let keyButton = letterButton(for: touch.view),
            let startChar = Self.glideChar(of: keyButton)
        else { return false }
        activeCenters = []
        recognizer.prepare(startButton: keyButton, startChar: startChar)
        return true
    }

    /// Lazily collects key centers once the touch moves past tap slop, keeping normal taps free of
    /// view-tree traversal.
    func resolveKeyCentersIfNeeded() -> [GlideKeyCenter] {
        if activeCenters.isEmpty {
            activeCenters = collectKeyCenters(in: recognizer.view)
        }
        return activeCenters
    }

    private func letterButton(for view: UIView?) -> AlternateCharacterKey.CharacterButton? {
        var current = view
        while let v = current {
            if let button = v as? AlternateCharacterKey.CharacterButton { return button }
            if v === recognizer.view { break }
            current = v.superview
        }
        return nil
    }

    static func glideChars(of button: AlternateCharacterKey.CharacterButton) -> [(ch: Character, transport: Character)]
    {
        guard let cap = button.cap else { return [] }
        let text: String
        let isCode: Bool
        switch cap.action {
        case .code(let s):
            text = s
            isCode = true
        case .literal(let s):
            text = s
            isCode = false
        default:
            return []
        }
        guard text.count == 1, let first = text.first else { return [] }
        let transport = first.lowercased().first ?? first
        if isCode, first >= "2" && first <= "9" {
            let t9: String
            switch first {
            case "2": t9 = "abc"
            case "3": t9 = "def"
            case "4": t9 = "ghi"
            case "5": t9 = "jkl"
            case "6": t9 = "mno"
            case "7": t9 = "pqrs"
            case "8": t9 = "tuv"
            case "9": t9 = "wxyz"
            default: t9 = ""
            }
            // Prefer explicit ASCII letters shown on the key if custom-grouped, else standard T9.
            let combined = (cap.subtitle ?? "") + cap.title
            var seen: Set<Character> = []
            let explicit = combined.lowercased().filter { c in
                c >= "a" && c <= "z" && seen.insert(c).inserted
            }
            let letters = explicit.count >= 2 ? Array(explicit) : Array(t9)
            return letters.map { ($0, transport) }
        }
        if GlideGeometry.keyIndex(first) >= 0 {
            var seen: Set<Character> = []
            let titleLetters = cap.title.lowercased().filter { c in
                c >= "a" && c <= "z" && seen.insert(c).inserted
            }
            if titleLetters.count >= 2 && titleLetters.count <= 4 && titleLetters.contains(transport) {
                return titleLetters.map { ($0, transport) }
            }
            return [(transport, transport)]
        }
        return []
    }

    static func glideChar(of button: AlternateCharacterKey.CharacterButton) -> Character? {
        glideChars(of: button).first?.ch
    }

    private func collectKeyCenters(in root: UIView?) -> [GlideKeyCenter] {
        guard let root else { return [] }
        var out: [GlideKeyCenter] = []
        out.reserveCapacity(GlideGeometry.keyCount)
        func visit(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0 else { return }
            if let button = view as? AlternateCharacterKey.CharacterButton {
                let entries = Self.glideChars(of: button)
                if !entries.isEmpty {
                    let rect = button.convert(button.bounds, to: self)
                    if rect.width > 4 && rect.height > 4 {
                        for entry in entries {
                            out.append(
                                GlideKeyCenter(
                                    ch: entry.ch, x: Float(rect.midX), y: Float(rect.midY),
                                    width: Float(rect.width), height: Float(rect.height),
                                    transport: entry.transport))
                        }
                    }
                    return
                }
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(root)
        return out
    }

    private var lastLivePreviewAt: TimeInterval = 0

    @objc private func handleGlide() {
        switch recognizer.state {
        case .began:
            finishedByRollover = false
            fadeWorkItem?.cancel()
            lastLivePreviewAt = 0
            glideTyping?.onBegin()
            updateTrail(points: recognizer.points)
        case .changed:
            let points = recognizer.points
            updateTrail(points: points)
            let now = CACurrentMediaTime()
            if points.count >= 4, !activeCenters.isEmpty, now - lastLivePreviewAt >= 0.12 {
                lastLivePreviewAt = now
                glideTyping?.onUpdate(points, activeCenters)
            }
        case .ended:
            if finishedByRollover {
                finishedByRollover = false
                return
            }
            let points = recognizer.points
            let centers = activeCenters
            lastLivePreviewAt = 0
            clearTrail(animated: true)
            if points.count >= 2, !centers.isEmpty {
                glideTyping?.onFinish(points, centers)
            } else {
                glideTyping?.onCancel()
            }
        case .cancelled, .failed:
            if finishedByRollover {
                finishedByRollover = false
                return
            }
            lastLivePreviewAt = 0
            clearTrail(animated: false)
            glideTyping?.onCancel()
        default:
            break
        }
    }

    private func updateTrail(points: [GlidePoint]) {
        guard let host = trailHost ?? superview, points.count >= 2 else { return }
        let layer =
            trailLayer
            ?? {
                let shape = CAShapeLayer()
                shape.fillColor = UIColor.clear.cgColor
                shape.lineCap = .round
                shape.lineJoin = .round
                shape.lineWidth = 6
                host.layer.addSublayer(shape)
                trailLayer = shape
                return shape
            }()
        layer.removeAllAnimations()
        layer.opacity = 1
        layer.strokeColor = trailColor.withAlphaComponent(0.72).cgColor
        // Keep the visible comet tail crisp over the most recent 26 samples.
        let tail = points.suffix(26)
        let path = UIBezierPath()
        for (idx, pt) in tail.enumerated() {
            let converted = convert(CGPoint(x: CGFloat(pt.x), y: CGFloat(pt.y)), to: host)
            if idx == 0 {
                path.move(to: converted)
            } else {
                path.addLine(to: converted)
            }
        }
        layer.path = path.cgPath
    }

    private func clearTrail(animated: Bool) {
        fadeWorkItem?.cancel()
        guard let layer = trailLayer else { return }
        if !animated {
            layer.removeFromSuperlayer()
            trailLayer = nil
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.opacity
        fade.toValue = 0
        fade.duration = 0.16
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "glideFade")
        let work = DispatchWorkItem { [weak self, weak layer] in
            layer?.removeFromSuperlayer()
            if self?.trailLayer === layer { self?.trailLayer = nil }
        }
        fadeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17, execute: work)
    }
}

final class KeyboardGlideRecognizer: UIGestureRecognizer {
    weak var anchor: KeyboardGlideAnchor?
    private weak var startButton: AlternateCharacterKey.CharacterButton?
    private var startChar: Character?
    private var firstOtherChar: Character?
    private var enteredSecondLetter = false
    private var origin: CGPoint = .zero
    private var keyCenters: [GlideKeyCenter] = []
    private(set) var points: [GlidePoint] = []

    func prepare(
        startButton: AlternateCharacterKey.CharacterButton,
        startChar: Character
    ) {
        self.startButton = startButton
        self.startChar = startChar
        self.firstOtherChar = nil
        self.enteredSecondLetter = false
        self.keyCenters = []
        self.points = []
    }

    func yieldToInteraction() {
        if state == .possible { state = .failed }
    }

    private func nearestChar(at pt: CGPoint) -> Character? {
        var bestChar: Character?
        var bestDist: Float = .greatestFiniteMagnitude
        let px = Float(pt.x), py = Float(pt.y)
        for k in keyCenters {
            let dx = (px - k.x) / max(k.width, 1)
            let dy = (py - k.y) / max(k.height, 1)
            let d = hypot(dx, dy)
            if d < bestDist && d <= 0.72 {
                bestDist = d
                bestChar = k.ch
            }
        }
        return bestChar
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touches.count == 1, numberOfTouches == 1, let touch = touches.first, let anchor else {
            state = state == .possible ? .failed : .ended
            return
        }
        let loc = touch.location(in: anchor)
        origin = loc
        points = [GlidePoint(x: Float(loc.x), y: Float(loc.y), timestampMs: Int64(touch.timestamp * 1000))]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first, let anchor else { return }
        let loc = touch.location(in: anchor)
        let ts = Int64(touch.timestamp * 1000)
        if let last = points.last {
            let dist = hypot(Float(loc.x) - last.x, Float(loc.y) - last.y)
            if dist >= 3 {
                points.append(GlidePoint(x: Float(loc.x), y: Float(loc.y), timestampMs: ts))
            }
        } else {
            points.append(GlidePoint(x: Float(loc.x), y: Float(loc.y), timestampMs: ts))
        }

        if state == .possible {
            guard let startChar, let startButton, !startButton.didHold, startButton.popup == nil else {
                state = .failed
                return
            }
            let dxPt = Float(loc.x - origin.x)
            let dyPt = Float(loc.y - origin.y)
            if keyCenters.isEmpty {
                guard hypot(dxPt, dyPt) >= 6 || !startButton.bounds.contains(touch.location(in: startButton)) else {
                    return
                }
                keyCenters = anchor.resolveKeyCentersIfNeeded()
                guard !keyCenters.isEmpty else {
                    state = .failed
                    return
                }
            }
            let current = nearestChar(at: loc)
            if GlideArbitration.entersSecondLetter(firstOther: firstOtherChar, start: startChar, current: current) {
                enteredSecondLetter = true
            }
            firstOtherChar = GlideArbitration.firstOtherLetter(
                firstOther: firstOtherChar, start: startChar, current: current)
            let flick = KeyboardKeyFeelPreferences.flick
            let flickEnabled = flick != .off
            let flickArmed = startButton.flickDirection != nil
            let flickVoid =
                (flick == .up && dyPt > 8) || (flick == .down && dyPt < -8)
            // On 14/18-key merged buttons with sideways letter pick, protect horizontal sideways
            // picks by requiring a second neighbor key unless the drag is predominantly vertical.
            let sidewaysAllowsGlide = !startButton.ownsSidewaysGesture || enteredSecondLetter || abs(dyPt) > abs(dxPt)
            if sidewaysAllowsGlide,
                GlideArbitration.shouldStart(
                    glideEnabled: true,
                    startedOnLetter: true,
                    enteredDifferentLetter: firstOtherChar != nil,
                    enteredSecondLetter: enteredSecondLetter,
                    flickEnabled: flickEnabled,
                    flickArmed: flickArmed,
                    flickVoid: flickVoid,
                    dxPt: dxPt,
                    dyPt: dyPt)
            {
                state = .began
            }
        } else if state == .began || state == .changed {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first, let anchor, state == .began || state == .changed {
            let loc = touch.location(in: anchor)
            points.append(GlidePoint(x: Float(loc.x), y: Float(loc.y), timestampMs: Int64(touch.timestamp * 1000)))
        }
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
    }

    override func reset() {
        super.reset()
        startButton = nil
        startChar = nil
        firstOtherChar = nil
        enteredSecondLetter = false
        keyCenters = []
        points = []
    }
}
