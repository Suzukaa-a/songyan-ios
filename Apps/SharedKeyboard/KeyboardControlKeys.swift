import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import SwiftUI

// MARK: - Control row

extension ControlRow {
    /// The full stop right of the space bar while the comma sits left of it.
    private var periodKey: some View {
        AlternateCharacterKey(
            cap: KeyCap(
                id: "control-mark-right", title: policy.fullStopText,
                action: .literal(policy.fullStopText)),
            alternates: policy.fullStopAlternates.enumerated().map { index, mark in
                KeyCap(id: "control-mark-right-\(index)", title: mark, action: .literal(mark))
            }
        ) { onKey($0.action) }
        .accessibilityLabel(String(localized: "\(policy.fullStopText)，长按选择标点"))
    }
}

struct ControlRow<ModeKey: View>: View {
    let policy: KeyboardControlPolicy
    let returnTitle: String
    /// Spoken Return name; nil keeps the visible title.
    var returnAccessibilityLabel: String? = nil
    var returnEnabled = true
    /// Whether a composition is live, which changes the Japanese space caption (変換).
    var isComposing = false
    let layoutName: String?
    let layoutHintName: String?
    let layoutHintToken: UUID?
    let modeKey: ModeKey
    let systemKeyboardSwitch: ((UIView, UIEvent) -> Void)?
    let moveCursor: ((Int) -> Void)?
    let onPage: (KeyboardPage) -> Void
    let onKey: (KeyAction) -> Void
    var phoneColumns: KeyboardControlPolicy.PhoneColumns? = nil
    var split: ActiveLayoutSplit? = nil
    var splitRowIndex = 3
    /// Whether the symbol page stays open after a symbol is typed.
    var symbolPageLocked = false
    var onToggleSymbolLock: () -> Void = {}
    /// Opens the symbol library from the row symbol page's 更多 key.
    var onSymbolLibrary: () -> Void = {}

    var body: some View {
        StableKeyboardControlRow(
            policy: policy.aligned(to: phoneColumns), split: split, splitRowIndex: splitRowIndex
        ) { slot in
            keyView(policy.key(at: slot)).buttonStyle(KeyboardPressStyle())
        }
    }

    @ViewBuilder
    private func keyView(_ slot: KeyboardControlPolicy.Slot) -> some View {
        switch slot {
        case .globe:
            if let systemKeyboardSwitch {
                NativeInputModeKey(
                    handleEvent: systemKeyboardSwitch,
                    accessibilitySwitch: { onKey(.switchKeyboard) })
            }
        case .page:
            // Use the same UIKit touch owner as the letter and language keys.
            // A SwiftUI Button here used a separate pressed transform/gesture
            // during page changes, making the visible 123 cap feel different from
            // the hit rectangle of its neighbours.
            AlternateCharacterKey(
                cap: KeyCap(id: "control-page", title: policy.pageTitle, action: .cycleLayout),
                alternates: []
            ) { _ in onPage(policy.pageTarget) }
            .accessibilityLabel(
                policy.pageSwitchAccessibilityLabel(
                    for: policy.pageTarget, isBundledPhonePad: policy.isBundledPhonePad))
        case .symbolPage:
            // Long press or vertical flick types 0 on the 9-key letter page, which has no other key for it.
            let symbolAlternates: [KeyCap] =
                policy.isBundledPhonePad && policy.page == .letters
                ? [KeyCap(id: "control-symbol-page-0", title: "0", action: .literal("0"))] : []
            let longPressHint =
                !symbolAlternates.isEmpty
                ? String(localized: "长按输入 0") : ""
            AlternateCharacterKey(
                cap: KeyCap(
                    id: "control-symbol-page", title: policy.symbolPageTitle,
                    action: .cycleLayout),
                alternates: symbolAlternates,
                flickConfigured: symbolAlternates.isEmpty ? nil : KeyboardKeyFeelPreferences.flick.direction,
                flickOptions: symbolAlternates.isEmpty ? nil : symbolAlternates,
                flickEligible: symbolAlternates.isEmpty ? nil : true
            ) { cap in
                if case .literal = cap.action { onKey(cap.action) } else { onPage(.symbols) }
            }
            .accessibilityLabel(
                policy.pageSwitchAccessibilityLabel(for: .symbols, isBundledPhonePad: policy.isBundledPhonePad)
            )
            .accessibilityHint(longPressHint)
        case .symbolLock:
            let symbolLockHint =
                symbolPageLocked
                ? String(localized: "输入符号后留在符号页")
                : String(localized: "输入一个符号后回到字母页")
            AlternateCharacterKey(
                cap: KeyCap(id: "control-symbol-lock", title: "锁定", action: .cycleLayout),
                alternates: [], visualRole: symbolPageLocked ? "selected" : "control"
            ) { _ in onToggleSymbolLock() }
            .accessibilityLabel(String(localized: "锁定符号页"))
            .accessibilityValue(symbolPageLocked ? String(localized: "已开启") : String(localized: "已关闭"))
            .accessibilityHint(symbolLockHint)
        case .symbolLibrary:
            AlternateCharacterKey(
                cap: KeyCap(id: "control-symbol-library", title: policy.symbolLibraryTitle, action: .cycleLayout),
                alternates: []
            ) { _ in onSymbolLibrary() }
            .accessibilityLabel(KeyLabelPolicy.symbolLibraryAccessibilityLabel())
        case .returnToLetters:
            // Semantic page switch, not a language key: the face names the return in the scheme's
            // own language while the Chinese/English input state stays untouched.
            AlternateCharacterKey(
                cap: KeyCap(
                    id: "control-return-letters", title: policy.languageTitle(for: .letters),
                    action: .cycleLayout),
                alternates: []
            ) { _ in onPage(.letters) }
            .accessibilityLabel(policy.languageAccessibilityLabel(for: .letters))
        case .language:
            modeKey
        case .markLeft:
            // The runtime footer's comma left of the space bar; long press keeps the sentence marks.
            AlternateCharacterKey(
                cap: KeyCap(
                    id: "control-mark-left", title: policy.markLeftText,
                    action: .literal(policy.markLeftText)),
                alternates: policy.markLeftAlternates.enumerated().map { index, mark in
                    KeyCap(id: "control-mark-left-\(index)", title: mark, action: .literal(mark))
                }
            ) { onKey($0.action) }
            .accessibilityLabel(String(localized: "\(policy.markLeftText)，长按选择标点"))
        case .markRight:
            periodKey
        case .space:
            CursorSpaceKey(
                title: policy.spaceTitle(isComposing: isComposing), isComposing: isComposing,
                layoutName: layoutName,
                layoutHintName: layoutHintName,
                layoutHintToken: layoutHintToken,
                onTap: { onKey(.space) }, moveCursor: moveCursor)
        case .utility:
            switch policy.utility {
            case .punctuation where policy.showsSpaceSideMarks && !policy.hasGlobe:
                periodKey
            case .punctuation(let text):
                AlternateCharacterKey(
                    cap: KeyCap(id: "control-period", title: text, action: .literal(text)),
                    alternates: policy.utilityAlternates.enumerated().map {
                        KeyCap(
                            id: "control-punctuation-\($0.offset)", title: $0.element, action: .literal($0.element))
                    }
                ) { onKey($0.action) }
                .accessibilityLabel(String(localized: "\(text)，长按选择标点"))
            case .digit(let digit):
                AlternateCharacterKey(
                    cap: KeyCap(id: "control-digit-\(digit)", title: digit, action: .literal(digit)),
                    alternates: []
                ) { onKey($0.action) }
            }
        case .enter:
            ReturnKey(
                title: returnTitle, isEnabled: returnEnabled,
                accessibilityLabel: returnAccessibilityLabel
            ) { onKey($0.action) }
        }
    }

}

/// The 123 / symbol page's third-row switch in the Shift position, as on the system keyboard.
/// It owns the touch through the same UIKit key as its neighbours.
struct MarkPageSwitchKey: View {
    /// The page this key opens: 符号 on the 123 page, 123 on the symbol page.
    let target: KeyboardPage
    /// Overrides for the symbol page's own page turn; nil keeps the target's title.
    var title: String? = nil
    var accessibilityText: String? = nil
    let onTap: () -> Void

    var body: some View {
        AlternateCharacterKey(
            cap: KeyCap(
                id: "control-mark-page-switch",
                title: title
                    ?? (target == .symbols
                        ? KeyLabelPolicy.symbolPageTitle(script: .simplifiedChinese)
                        : KeyLabelPolicy.numericPageTitle),
                action: .cycleLayout),
            alternates: []
        ) { _ in onTap() }
        .accessibilityLabel(
            accessibilityText
                ?? KeyLabelPolicy.pageSwitchAccessibilityLabel(
                    target: target == .symbols ? .symbols : .numeric, isBundledPhonePad: false))
    }
}

/// All return placements share the same composition/host title and enter action.
struct ReturnKey: View {
    let title: String
    var isEnabled = true
    /// Spoken name from the label table; nil keeps the visible title.
    var accessibilityLabel: String? = nil
    var alternates: [KeyCap] = []
    var longPressDelay: TimeInterval = 0.35
    /// An authored page passes its own page key address so tap routing can find the action;
    /// other callers keep the shared "return" id.
    var capID = "return"
    var subtitle: String? = nil
    let onSelect: (KeyCap) -> Void

    var body: some View {
        AlternateCharacterKey(
            cap: KeyCap(id: capID, title: title, subtitle: subtitle, action: .enter),
            alternates: alternates, longPressDelay: longPressDelay, onSelect: onSelect
        )
        .accessibilityLabel(accessibilityLabel ?? title)
        // Dimmed, never disabled: the enablement is a cached host trait, so the
        // tap still reaches the controller, which re-reads the field before
        // deciding (`KeyboardController.onRequestHostTraitsRefresh`).
        .opacity(isEnabled ? 1 : 0.45)
    }
}

struct ControlKeyFace: View {
    @Environment(\.keyboardAppearance) private var appearance
    var text: String? = nil
    var symbol: String? = nil
    /// Space and other main input keys use a white fill, like character keys; other control keys use gray.
    var prominent = false

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol)
                    .font(appearance.font(appearance.controlIconSize))
            } else if let text {
                Text(text)
                    .font(appearance.font(appearance.controlTextSize))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Color(uiColor: appearance.text(on: prominent ? "key" : "control")))
        .background(SkinKeyBackground(role: prominent ? "key" : "control"))
        .contentShape(Rectangle())
    }
}

struct KeyboardPressStyle: ButtonStyle {
    @Environment(\.keyboardAppearance) private var appearance
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: appearance.keyCornerRadius)
                    .fill(Color.primary.opacity(configuration.isPressed ? KeyboardPressPhysics.overlayOpacity : 0))
                    .padding(.horizontal, appearance.keyInsetX)
                    .padding(.vertical, appearance.keyInsetY)
                    .allowsHitTesting(false)
            }
            // One shared press vocabulary with the UIKit keys: immediate
            // sink/scale on touch-down, critically damped spring on release, shadow tightened
            // through the environment. No whole-key opacity change, no
            // compositing group, layout frame and hit region untouched.
            .environment(\.keyboardKeyPressed, configuration.isPressed)
            .keyboardPressMovement(isPressed: configuration.isPressed)
    }
}

struct ShiftKey: UIViewRepresentable {
    @Environment(\.keyboardAppearance) private var appearance
    let state: ShiftState
    var isEnglishMode = true
    /// An authored title replaces the shift glyph only; the state (once/locked) keeps its native look.
    var customTitle: String? = nil
    var subtitle: String? = nil
    let tap: () -> Void
    let doubleTap: () -> Void

    func makeUIView(context: Context) -> ShiftButton {
        let button = ShiftButton(type: .custom)
        updateUIView(button, context: context)
        return button
    }

    func updateUIView(_ button: ShiftButton, context: Context) {
        button.appearance = appearance
        button.skinRole = state == .off ? "control" : "selected"
        button.tap = tap
        button.double = doubleTap
        button.shiftState = state
        // An author title takes the glyph's place; its color follows the skin role per state.
        button.applyAuthorFace(
            title: customTitle, subtitle: subtitle,
            glyph: state == .locked ? "capslock.fill" : (state == .once ? "shift.fill" : "shift"))
        // Shift works in Chinese mode too: the next letter reaches the engine as a capital.
        button.alpha = 1
        // Shift draws a glyph in every language, so its spoken name is interface copy rather than
        // an input-language key face and follows the app language.
        button.accessibilityLabel = button.authorTitle ?? String(localized: "上档键")
        button.accessibilityTraits = state == .locked ? [.keyboardKey, .selected] : .keyboardKey
        let shiftValue =
            state == .off
            ? String(localized: "小写")
            : (state == .once ? String(localized: "下一字母大写") : String(localized: "大写锁定"))
        button.accessibilityValue =
            subtitle?.isEmpty == false ? "\(shiftValue)，\(subtitle ?? "")" : shiftValue
        button.accessibilityHint = String(localized: "轻点切换一次大写，连续点按两次锁定大写")
        button.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "切换大写锁定")) { _ in
                doubleTap()
                return true
            }
        ]
    }

    final class ShiftButton: SkinnedButton {
        var tap: (() -> Void)?
        var double: (() -> Void)?
        var shiftState: ShiftState = .off
        private var sequenceStartedLocked = false
        /// This press already turned Shift on at touch-down; its release adds nothing.
        private var activatedOnDown = false

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let began = super.beginTracking(touch, with: event)
            activatedOnDown = false
            // Like the system keyboard, Shift turns on at touch-down: a letter tapped while
            // Shift is still held (a chord) is capitalised, which a release-time toggle missed.
            if touch.tapCount < 2, shiftState == .off {
                activatedOnDown = true
                sequenceStartedLocked = false
                tap?()
            }
            return began
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            super.endTracking(touch, with: event)
            // Same slop as the other keys: an edge strip routes here from outside the cap.
            guard let touch, bounds.insetBy(dx: -10, dy: -10).contains(touch.location(in: self)) else { return }
            if touch.tapCount == 2 {
                // The first release already unlocked Caps Lock; avoid relocking on the second.
                if !sequenceStartedLocked { double?() }
            } else if !activatedOnDown {
                sequenceStartedLocked = shiftState == .locked
                tap?()  // Immediate: a fast next letter must already see Shift.
            }
        }
        override func accessibilityActivate() -> Bool {
            tap?()
            return true
        }
    }
}

/// A hold transfers ownership to cursor motion; it never also emits a space on release.
struct CursorSpaceKey: UIViewRepresentable {
    @Environment(\.keyboardPanelHostLifetime) private var hostLifetime
    @Environment(\.keyboardAppearance) private var appearance
    @Environment(\.keyboardInputLanguage) private var inputLanguage
    let title: String
    /// A live composition keeps the space face (空白, 変換) over the transient layout hint. The
    /// spoken name stays the face: the label table already resolved it for this language.
    var isComposing = false
    var layoutName: String? = nil
    /// Brief hint driven by a real switch event (passed in by PanelView after token dedup).
    var layoutHintName: String? = nil
    var layoutHintToken: UUID? = nil
    /// Author secondary label; the transient switch hint temporarily takes its place.
    var subtitle: String? = nil
    let onTap: () -> Void
    let moveCursor: ((Int) -> Void)?

    func makeUIView(context: Context) -> SpaceButton {
        let button = SpaceButton(type: .custom)
        updateUIView(button, context: context)
        return button
    }

    // The cursor hint must not enlarge the native button and cancel its own press via a resize.
    // Explicit key geometry owns both dimensions; unconstrained previews keep UIKit sizing.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SpaceButton, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ button: SpaceButton, context: Context) {
        button.hostLifetime = hostLifetime
        button.appearance = appearance
        button.skinRole = "key"
        if button.moveCursor != nil && moveCursor == nil { button.cancelPress() }
        button.normalTitle = title
        button.isComposing = isComposing
        button.inputLanguage = inputLanguage
        button.layoutName = layoutName
        button.authorSubtitle = subtitle
        button.onTap = onTap
        button.moveCursor = moveCursor
        button.applyTransientHint(layoutHintName, token: layoutHintToken)
        button.refreshAppearance()
        button.accessibilityLabel = title
        button.accessibilityValue = layoutName
        button.accessibilityHint = moveCursor == nil ? nil : String(localized: "长按后左右滑动移动光标")
        button.accessibilityTraits = moveCursor == nil ? [.keyboardKey] : [.keyboardKey, .adjustable]
    }

    static func dismantleUIView(_ button: SpaceButton, coordinator: ()) { button.cancelPress() }

    final class SpaceButton: SkinnedButton, KeyboardRolloverPress {
        var hostLifetime: KeyboardPanelHostLifetime? {
            didSet {
                guard oldValue !== hostLifetime else { return }
                cancelPress()
                rebindPanelHostObserver(self, selector: #selector(cancelPress), from: oldValue, to: hostLifetime)
            }
        }
        private let layoutLabel = UILabel()
        var normalTitle = "空格"
        /// A live composition keeps the space face; the layout hint would replace it.
        var isComposing = false
        /// Scheme language of the current keyboard: the space caption ("空白", "変換") draws that
        /// language's glyph forms. Simplified Chinese keeps the plain title as before.
        var inputLanguage: InputLanguage = .simplifiedChinese {
            didSet { if oldValue != inputLanguage { refreshAppearance() } }
        }
        /// The stable layout name is for accessibility only; the visible hint is driven by applyTransientHint events.
        var layoutName: String? {
            didSet {
                guard oldValue != layoutName else { return }
                layoutLabel.accessibilityLabel = layoutName
            }
        }
        var onTap: (() -> Void)?
        var moveCursor: ((Int) -> Void)?
        /// Author secondary label shown under the space title when no switch hint is active.
        var authorSubtitle: String? = nil {
            didSet { if oldValue != authorSubtitle { refreshAppearance() } }
        }
        private var hintTimer: Timer?
        private var shownHintToken: UUID?
        private var transientHintTimer: Timer?
        private var transientHintName: String?
        private var showsLayoutHint = false
        private var isDragging = false
        private var latestX: CGFloat = 0
        private var steppedX: CGFloat = 0
        private var originX: CGFloat = 0
        /// Cursor mode moved the cursor at least once during this press.
        private var didMoveCursor = false
        private var pressStartedAt: TimeInterval = 0
        private var previousSize = CGSize.zero

        /// Cursor mode starts on a still hold this long (0.35s turned slow taps into
        /// swallowed spaces) or on a deliberate sideways drag of `cursorDragStart`.
        private static let cursorHoldDelay: TimeInterval = 0.5
        private static let cursorDragStart = CGFloat(KeyboardCursorDragPolicy.startDistance)
        /// A cursor-mode press that never moved the cursor and lifted within this
        /// time was a slow tap: it still types the space.
        private static let slowTapLimit: TimeInterval = 0.8
        /// A thumb drifting a little past the wide bar still means space.
        private var trackingBounds: CGRect { bounds.insetBy(dx: -10, dy: -10) }

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.cornerRadius = 8
            layer.cornerCurve = .continuous
            setTitleColor(.label, for: .normal)
            titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
            // One line: a long keyboard name shrinks, then truncates, instead of wrapping.
            titleLabel?.numberOfLines = 1
            titleLabel?.lineBreakMode = .byTruncatingTail
            titleLabel?.adjustsFontSizeToFitWidth = true
            titleLabel?.minimumScaleFactor = 0.6
            layoutLabel.font = .systemFont(ofSize: 10)
            layoutLabel.textColor = .secondaryLabel
            layoutLabel.textAlignment = .center
            layoutLabel.lineBreakMode = .byTruncatingTail
            layoutLabel.isUserInteractionEnabled = false
            addSubview(layoutLabel)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        /// Only a new token resets the hint duration; a view rebuild with the same token does not retrigger it.
        func applyTransientHint(_ name: String?, token: UUID?) {
            guard let name, !name.isEmpty else {
                transientHintTimer?.invalidate()
                transientHintTimer = nil
                transientHintName = nil
                showsLayoutHint = false
                return
            }
            guard token != shownHintToken else {
                // The same switch, its name resolved later (another package's list loads after
                // its keys): rename without restarting the time.
                if showsLayoutHint, transientHintName != name {
                    transientHintName = name
                    refreshAppearance()
                }
                return
            }
            shownHintToken = token
            transientHintName = name
            transientHintTimer?.invalidate()
            transientHintTimer = nil
            showsLayoutHint = true
            let timer = Timer(timeInterval: 2.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.showsLayoutHint = false
                    self.transientHintTimer = nil
                    self.refreshAppearance()
                }
            }
            transientHintTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        /// What the last `refreshAppearance` painted; SwiftUI calls it on every
        /// panel update, and an unchanged key must not relayout its cap.
        private var paintedState:
            (title: String, hint: String?, appearance: KeyboardAppearance, language: InputLanguage)?

        func refreshAppearance() {
            // The switch name takes the caption itself, as on Android, so it reads at a glance.
            let transientHint = showsLayoutHint && !isDragging && !isComposing ? transientHintName : nil
            let title = isDragging ? String(localized: "移动光标") : transientHint ?? normalTitle
            let hint = isDragging || transientHint != nil ? nil : authorSubtitle
            skinRole = isDragging ? "pressed" : "key"
            if let paintedState, paintedState.title == title, paintedState.hint == hint,
                paintedState.appearance == appearance, paintedState.language == inputLanguage
            {
                return
            }
            paintedState = (title, hint, appearance, inputLanguage)
            setTitle(title, for: .normal)
            setTitleColor(appearance.text(on: "key"), for: .normal)
            setAttributedTitle(languageTitle(title), for: .normal)
            layoutLabel.textColor = appearance.text(on: "key", secondary: true)
            layoutLabel.font = appearance.uiFont(appearance.skin.typography.secondarySize)
            layoutLabel.text = hint
            setNeedsLayout()
        }

        /// CJK captions carry the scheme language; ASCII captions keep their plain title.
        private func languageTitle(_ title: String) -> NSAttributedString? {
            // Only a CJK caption ("空格", "空白", "変換") can take another language's glyph forms; it uses
            // the attributed path for all three input languages, including Simplified Chinese.
            guard title.unicodeScalars.contains(where: { $0.value > 0x2E80 }) else { return nil }
            let string = CandidateTextLanguage.attributed(title, language: inputLanguage)
            guard string.length > 0 else { return nil }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            string.addAttributes(
                [
                    .font: titleLabel?.font ?? UIFont.systemFont(ofSize: 15, weight: .medium),
                    .foregroundColor: appearance.text(on: "key"), .paragraphStyle: paragraph,
                ], range: NSRange(location: 0, length: string.length))
            return string
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            cancelPress()
            isHighlighted = true
            latestX = touch.location(in: window).x
            steppedX = latestX
            originX = latestX
            pressStartedAt = ProcessInfo.processInfo.systemUptime
            refreshAppearance()
            KeyRollover.hold(self)
            if moveCursor != nil {
                let timer = Timer(timeInterval: Self.cursorHoldDelay, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.isHighlighted, self.window != nil else { return }
                        self.hintTimer = nil
                        self.startCursorMode()
                    }
                }
                hintTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
            return true
        }

        /// The next key landed while the space bar is still a plain tap: type the space
        /// now so it stays ahead of that key. The release then types nothing.
        func commitRolloverPress() {
            guard isHighlighted, !isDragging else { return }
            cancelPress()
            onTap?()
        }

        override var fadingLabelViews: [UIView?] { super.fadingLabelViews + [layoutLabel] }

        private func startCursorMode() {
            KeyRollover.release(self)
            hintTimer?.invalidate()
            hintTimer = nil
            isDragging = true
            NotificationCenter.default.post(name: .keyboardKeyInteractionDidEngage, object: self)
            if KeyLabelFade.shared.setDragging(true, reduceMotion: UIAccessibility.isReduceMotionEnabled) {
                KeyboardFeedbackService.shared.caretModeEntered()
            }
            steppedX = latestX
            refreshAppearance()
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            latestX = touch.location(in: window).x
            if !isDragging, moveCursor != nil, isHighlighted, abs(latestX - originX) >= Self.cursorDragStart {
                startCursorMode()
            }
            if isDragging {
                let step = CGFloat(KeyboardCursorDragPolicy.stepWidth)
                let offset = Int((latestX - steppedX) / step)
                if offset != 0 {
                    steppedX += CGFloat(offset) * step
                    didMoveCursor = true
                    moveCursor?(offset)
                }
            } else if !trackingBounds.contains(touch.location(in: self)) {
                cancelPress()
                return false
            }
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            let inside = touch.map { trackingBounds.contains($0.location(in: self)) } == true
            let slowTap =
                isDragging && !didMoveCursor
                && ProcessInfo.processInfo.systemUptime - pressStartedAt < Self.slowTapLimit
            let shouldTap = isHighlighted && inside && (!isDragging || slowTap)
            cancelPress()
            if shouldTap { onTap?() }
        }

        override func cancelTracking(with event: UIEvent?) { cancelPress() }

        @objc func cancelPress() {
            KeyRollover.release(self)
            hintTimer?.invalidate()
            hintTimer = nil
            isDragging = false
            didMoveCursor = false
            isHighlighted = false
            KeyLabelFade.shared.setDragging(false, reduceMotion: UIAccessibility.isReduceMotionEnabled)
            refreshAppearance()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if previousSize != bounds.size {
                cancelPress()
                previousSize = bounds.size
            }
            if layoutLabel.text != nil, let title = titleView {
                title.frame.origin.y -= 6
            }
            layoutLabel.frame = CGRect(x: 4, y: bounds.height - 16, width: max(0, bounds.width - 8), height: 12)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                transientHintTimer?.invalidate()
                transientHintTimer = nil
                hintTimer?.invalidate()
                hintTimer = nil
                showsLayoutHint = false
                cancelPress()
            }
        }

        override func accessibilityActivate() -> Bool {
            onTap?()
            return true
        }
        override func accessibilityIncrement() { moveCursor?(1) }
        override func accessibilityDecrement() { moveCursor?(-1) }
    }
}

/// Forward every touch phase to UIKit: tap, hold and upward swipe remain system-owned.
struct NativeInputModeKey: UIViewRepresentable {
    @Environment(\.keyboardAppearance) private var appearance
    /// An author label replaces the globe glyph; a secondary label shows under it. The system
    /// touch forwarding (tap, hold, swipe up) is untouched.
    var title: String? = nil
    var subtitle: String? = nil
    let handleEvent: (UIView, UIEvent) -> Void
    let accessibilitySwitch: () -> Void

    func makeUIView(context: Context) -> InputModeButton {
        let button = InputModeButton(type: .custom)
        button.appearance = appearance
        button.tintColor = .label
        button.accessibilityHint = String(localized: "长按或向上滑动显示系统键盘列表")
        button.addTarget(button, action: #selector(InputModeButton.forwardEvent(_:event:)), for: .allTouchEvents)
        button.handleEvent = handleEvent
        button.accessibilitySwitch = accessibilitySwitch
        apply(to: button)
        return button
    }

    func updateUIView(_ button: InputModeButton, context: Context) {
        button.appearance = appearance
        button.handleEvent = handleEvent
        button.accessibilitySwitch = accessibilitySwitch
        apply(to: button)
    }

    private func apply(to button: InputModeButton) {
        button.applyAuthorFace(title: title, subtitle: subtitle, glyph: "globe")
        button.accessibilityLabel = button.authorTitle ?? String(localized: "切换系统输入法")
    }

    final class InputModeButton: SkinnedButton {
        override var emitsTouchDownFeedback: Bool { false }
        var handleEvent: ((UIView, UIEvent) -> Void)?
        var accessibilitySwitch: (() -> Void)?

        @objc func forwardEvent(_ sender: UIButton, event: UIEvent) {
            handleEvent?(sender, event)
        }

        override func accessibilityActivate() -> Bool {
            accessibilitySwitch?()
            return true
        }
    }
}

private struct KeyboardDeleteCompositionKey: EnvironmentKey {
    static var defaultValue: @MainActor () -> Bool { { false } }
}

extension EnvironmentValues {
    var keyboardDeleteHasComposition: @MainActor () -> Bool {
        get { self[KeyboardDeleteCompositionKey.self] }
        set { self[KeyboardDeleteCompositionKey.self] = newValue }
    }
}

/// The UIKit touch lifecycle ensures repeat-delete stops immediately on move-out, lift, and view disappearance.
struct RepeatingDeleteKey: UIViewRepresentable {
    @Environment(\.keyboardPanelHostLifetime) private var hostLifetime
    @Environment(\.keyboardDeleteHasComposition) private var hasComposition
    @Environment(\.keyboardDeleteSwipe) private var deleteSwipe
    @Environment(\.keyboardAppearance) private var appearance
    @Environment(\.isEnabled) private var isEnabled
    /// An author label replaces the delete glyph; a secondary label shows under it. The repeat
    /// gesture is untouched, because the author data must not silently lose native behavior.
    var title: String? = nil
    var subtitle: String? = nil
    var skinRole = "control"
    let action: (Bool) -> Void

    init(title: String? = nil, subtitle: String? = nil, skinRole: String = "control", action: @escaping (Bool) -> Void)
    {
        self.title = title
        self.subtitle = subtitle
        self.skinRole = skinRole
        self.action = action
    }
    init(title: String? = nil, subtitle: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.action = { _ in action() }
    }

    func makeUIView(context: Context) -> DeleteButton {
        let button = DeleteButton(type: .custom)
        button.hostLifetime = hostLifetime
        button.appearance = appearance
        button.tintColor = .label
        button.accessibilityHint = String(localized: "轻点删除一个字符，按住连续删除")
        // As with letter/space keys: under VoiceOver touch typing, lifting the finger triggers it, rather than needing a double tap.
        button.accessibilityTraits = .keyboardKey
        button.action = action
        button.hasComposition = hasComposition
        button.swipe = deleteSwipe
        apply(to: button)
        return button
    }

    func updateUIView(_ button: DeleteButton, context: Context) {
        button.hostLifetime = hostLifetime
        button.action = action
        button.hasComposition = hasComposition
        button.swipe = deleteSwipe
        button.appearance = appearance
        apply(to: button)
        if button.isEnabled != isEnabled { button.isEnabled = isEnabled }
    }

    static func dismantleUIView(_ button: DeleteButton, coordinator: ()) { button.abandon() }

    private func apply(to button: DeleteButton) {
        button.skinRole = skinRole
        button.applyAuthorFace(title: title, subtitle: subtitle, glyph: "delete.left")
        button.accessibilityLabel = button.authorTitle ?? String(localized: "退格")
    }

    final class DeleteButton: SkinnedButton {
        var hostLifetime: KeyboardPanelHostLifetime? {
            didSet {
                guard oldValue !== hostLifetime else { return }
                abandon()
                rebindPanelHostObserver(self, selector: #selector(abandon), from: oldValue, to: hostLifetime)
            }
        }
        var action: ((Bool) -> Void)?
        var hasComposition: @MainActor () -> Bool = { false }
        /// Slide left to mark text to delete; nil outside the keyboard's own panel.
        var swipe: KeyboardDeleteSwipe?
        private var timer: Timer?
        private var repeatCount = 0
        private var startedWithComposition = false
        private var swipeStart: CGPoint?
        private var swipeState: KeyboardDeleteSwipePolicy.State?
        private var lastSwipeX: Double?
        private var lastSwipeTimestamp: TimeInterval?
        /// The slide was already tried for this press; it is not retried on every move.
        private var swipeTried = false
        /// Upward clear already triggered during this press; suppresses repeat and further gestures.
        private var upwardClearTriggered = false

        private static let upwardClearThreshold: CGFloat = 32

        private var canRepeat: Bool {
            isEnabled && isTracking && isHighlighted && window != nil && swipeState == nil
                && !upwardClearTriggered
                && (!startedWithComposition || hasComposition())
        }

        override var isEnabled: Bool {
            didSet { if !isEnabled { abandon() } }
        }

        override var isHighlighted: Bool {
            didSet {
                // The shared cap layer already paints the pressed role, so the
                // delete key uses the same immediate press + spring release as
                // every other key instead of a separate backgroundColor tint.
                setNeedsLayout()
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.cornerRadius = 8
            layer.cornerCurve = .continuous
            addTarget(self, action: #selector(beginRepeating), for: .touchDown)
            addTarget(
                self, action: #selector(stopRepeating),
                for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
            // Another key engaging means a second finger: a slide in progress deletes nothing.
            NotificationCenter.default.addObserver(
                self, selector: #selector(otherKeyEngaged(_:)), name: .keyboardKeyInteractionDidEngage, object: nil)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func otherKeyEngaged(_ note: Notification) {
            guard (note.object as AnyObject?) !== self else { return }
            finishSwipe(commit: false)
        }

        // MARK: Slide left to mark text / swipe up to clear composition

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            swipeStart = touch.location(in: window)
            swipeTried = false
            upwardClearTriggered = false
            lastSwipeX = nil
            lastSwipeTimestamp = nil
            return super.beginTracking(touch, with: event)
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            if swipe != nil, window != nil { trackSwipe(touch.location(in: window), timestamp: touch.timestamp) }
            return super.continueTracking(touch, with: event)
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            finishSwipe(commit: true)
            super.endTracking(touch, with: event)
        }

        override func cancelTracking(with event: UIEvent?) {
            finishSwipe(commit: false)
            super.cancelTracking(with: event)
        }

        private func trackSwipe(_ point: CGPoint, timestamp: TimeInterval) {
            guard let swipe, let start = swipeStart, !upwardClearTriggered else { return }
            if let state = swipeState {
                let x = Double(point.x)
                let dxStep = x - (lastSwipeX ?? x)
                let dtMs = max(1.0, (timestamp - (lastSwipeTimestamp ?? timestamp)) * 1000.0)
                let movingLeft = dxStep < 0
                let speedPtPerMs = movingLeft ? (-dxStep / dtMs) : 0
                let totalLeftTravelPt = max(0.0, Double(start.x) - x)
                let stepWidth = KeyboardDeleteSwipePolicy.stepWidth(
                    speedPtPerMs: speedPtPerMs, totalLeftTravelPt: totalLeftTravelPt, movingLeft: movingLeft)
                lastSwipeX = x
                lastSwipeTimestamp = timestamp
                let next = KeyboardDeleteSwipePolicy.move(
                    state, x: x, startX: Double(start.x), stepWidth: stepWidth, reach: swipe.reach())
                guard next != state else { return }
                swipeState = next
                if next.count != state.count {
                    swipe.update(next.count)
                    KeyboardFeedbackService.shared.alternateHighlightMoved()
                }
                return
            }
            let dx = point.x - start.x
            let dy = point.y - start.y
            // Optional swipe-up on Delete clears the live composition (setting-gated, off by default).
            if startedWithComposition, dy <= -Self.upwardClearThreshold, abs(dy) > abs(dx) * 1.25 {
                if hasComposition(), swipe.clearComposition() {
                    upwardClearTriggered = true
                    stopRepeating()
                    KeyboardFeedbackService.shared.selectionChanged()
                }
                return
            }
            guard !swipeTried,
                KeyboardDeleteSwipePolicy.canBegin(dx: Double(dx), dy: Double(dy))
            else { return }
            swipeTried = true
            // A press that started on a composition keeps deleting from it.
            guard !startedWithComposition, !hasComposition(), swipe.begin() else { return }
            stopRepeating()
            lastSwipeX = Double(point.x)
            lastSwipeTimestamp = timestamp
            swipeState = KeyboardDeleteSwipePolicy.begin(startX: Double(start.x))
            KeyboardFeedbackService.shared.caretModeEntered()
        }

        private func finishSwipe(commit: Bool) {
            lastSwipeX = nil
            lastSwipeTimestamp = nil
            guard swipeState != nil else { return }
            swipeState = nil
            swipe?.end(commit)
        }

        /// Everything a press owns ends without deleting more: repeat and slide.
        @objc func abandon() {
            stopRepeating()
            finishSwipe(commit: false)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func beginRepeating() {
            stopRepeating()
            swipeState = nil
            guard isEnabled, window != nil else { return }
            // Read live state before the first deletion: it may already remove the final composing code.
            startedWithComposition = hasComposition()
            NotificationCenter.default.post(name: .keyboardKeyInteractionDidEngage, object: self)
            action?(false)
            scheduleRepeat(after: 0.45)
        }

        private func scheduleRepeat(after interval: TimeInterval) {
            guard canRepeat else { return }
            let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.canRepeat else { return }
                    self.action?(true)
                    self.repeatCount += 1
                    // One key event remains one grapheme/engine backspace. Never infer
                    // host word boundaries from incomplete proxy context. Past 75ms a
                    // character the release lands too late and overshoots.
                    let nextInterval: TimeInterval = self.repeatCount < 8 ? 0.09 : 0.075
                    self.scheduleRepeat(after: nextInterval)
                }
            }
            timer = next
            RunLoop.main.add(next, forMode: .common)
        }

        @objc func stopRepeating() {
            timer?.invalidate()
            timer = nil
            repeatCount = 0
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { abandon() }
        }

        override func accessibilityActivate() -> Bool {
            action?(false)
            return true
        }
    }
}
