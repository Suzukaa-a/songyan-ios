import KeyboardCore
import SwiftUI
import UIKit
import VoiceKit

enum VoicePreferences {
    static let enabled = "voice.showMicrophone"
    static let polish = "voice.polish"
    static let spaced = "voice.spaceAroundEnglish"
    static let ending = "voice.ending"
    static let reviewBeforeInsert = "voice.reviewBeforeInsert"
    static var defaults: UserDefaults { KeyboardRecipeStore.sharedDefaults() ?? .standard }
    static var isEnabled: Bool { defaults.bool(forKey: enabled) }
    static var shouldReviewBeforeInsert: Bool { defaults.bool(forKey: reviewBeforeInsert) }
    /// Messages to a friend rarely end in a full stop; longer text does.
    static let defaultEnding = Dictation.Ending.long
    static var endingChoice: Dictation.Ending {
        (defaults.object(forKey: ending) as? Int).flatMap(Dictation.Ending.init) ?? defaultEnding
    }
    static var store: VoiceStore? { KeyboardRecipeStore.sharedContainerURL().map(VoiceStore.init(container:)) }
}

struct VoiceDocument: Sendable {
    struct Field: Equatable {
        let id: UUID
        let context: ProxyDocumentContext
    }
    let standby: VoiceCapture.Standby
    let read: @MainActor @Sendable () -> Field?
    let resume: @MainActor @Sendable () -> Void
}

extension EnvironmentValues {
    @Entry var voiceDocument: VoiceDocument? = nil
    @Entry var voiceKey: VoiceKey? = nil
}

/// Lets a key hold the toolbar's microphone, so both show, record and end a take the same way.
@MainActor
final class VoiceKeyRemote: ObservableObject {
    /// The toolbar draws its microphone for the key, also where the user leaves it out.
    @Published private(set) var isActive = false
    private weak var button: VoiceButtonView?
    private var pending: ((VoiceButtonView) -> Void)?
    private var patience: Task<Void, Never>?

    var isRecording: Bool { button?.isBusy == true }

    /// The microphone is on screen: a press that asked for it can start.
    func attach(_ button: VoiceButtonView) {
        self.button = button
        guard pending != nil else { return }
        // The view tree is still being updated here, and starting changes its state.
        Task { [weak self, weak button] in
            guard let self, let button, let start = self.pending else { return }
            self.pending = nil
            start(button)
        }
    }

    func press(at point: CGPoint, held: Bool) {
        begin { $0.touchDown(at: point, held: held) }
    }

    func startHandsFree() {
        begin { _ = $0.accessibilityActivate() }
    }

    private func begin(_ start: @escaping (VoiceButtonView) -> Void) {
        isActive = true
        patience?.cancel()
        if let button, button.window != nil {
            start(button)
            return
        }
        pending = start
        patience = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled, self.pending != nil else { return }
            self.settle()
        }
    }

    func move(to point: CGPoint) { button?.touchMoved(to: point) }

    func release(at point: CGPoint?) {
        if pending != nil { settle() } else { button?.touchUp(at: point) }
    }

    func cancel() {
        if pending != nil { settle() } else { _ = button?.accessibilityPerformEscape() }
    }

    /// The take and its message are over.
    func settle() {
        pending = nil
        patience?.cancel()
        if isActive { isActive = false }
    }
}

/// What a dictation key reaches; the panel decides whether a press may start one.
struct VoiceKey {
    enum Access {
        case refused
        /// The touch belongs to the microphone until it ends.
        case held
        /// The page changes to one with a toolbar, so the recording cannot follow this touch.
        case handsFree
    }
    let remote: VoiceKeyRemote
    let access: @MainActor () -> Access
    let showToolbar: @MainActor () -> Void

    @MainActor func press(at point: CGPoint, held: Bool) -> Access {
        let access = access()
        switch access {
        case .refused: break
        case .held: remote.press(at: point, held: held)
        case .handsFree: toggle()
        }
        return access
    }

    /// Chosen from a list or by VoiceOver: there is no hold to follow.
    @MainActor func toggle() {
        if !remote.isRecording {
            guard access() != .refused else { return }
            showToolbar()
        }
        remote.startHandsFree()
    }
}

@MainActor
enum VoiceTarget {
    case keyboard(KeyboardController, VoiceDocument)
    /// `during` is the field whose typing engine must make room for the recognizer meanwhile.
    case preview(during: Destination? = nil, show: (String) -> Void)

    struct Destination {
        let valid: () -> Bool
        let pause: () -> Void
        let resume: () -> Void
        let insert: (String) -> Bool
    }

    func destination() -> Destination? {
        switch self {
        case .preview(let field, let show):
            return Destination(
                valid: { true }, pause: { field?.pause() }, resume: { field?.resume() },
                insert: {
                    show($0)
                    return true
                })
        case .keyboard(let controller, let document):
            guard let field = document.read(), !controller.hostIsSecureTextEntry, !controller.isComposingOrDecoding,
                !controller.retired, VoicePreferences.isEnabled
            else { return nil }
            let sequence = controller.commitSequence
            let generation = controller.hostContextGeneration
            return Destination(
                valid: { [weak controller] in
                    guard let controller, !controller.retired, !controller.hostIsSecureTextEntry,
                        generation == controller.hostContextGeneration,
                        !controller.isComposingOrDecoding, sequence == controller.commitSequence,
                        VoicePreferences.isEnabled
                    else { return false }
                    return document.read() == field
                },
                pause: { [weak controller] in
                    controller?.cancelTier3Trigger()
                    (controller?.session.engine as? RimeBackend)?.pauseForDictation()
                },
                resume: { document.resume() },
                insert: { [weak controller] text in controller?.insertExternalLiteral(text) == true })
        }
    }
}

struct PendingVoiceReview: Identifiable {
    let id = UUID()
    let review: VoiceReview
    let destination: VoiceTarget.Destination
}

struct VoiceToolbarButton: UIViewRepresentable {
    var target: VoiceTarget
    var tint: UIColor = .label
    var surface: UIColor = .secondarySystemFill
    var ink: UIColor = .label
    var accent: UIColor = .systemBlue
    var replacingWord = false
    var remote: VoiceKeyRemote?
    var onReview: ((PendingVoiceReview) -> Void)?
    var onExpanded: (Bool) -> Void = { _ in }
    @Environment(\.keyboardPanelHostLifetime) private var lifetime

    func makeUIView(context: Context) -> VoiceButtonView { VoiceButtonView() }
    func updateUIView(_ button: VoiceButtonView, context: Context) {
        button.target = target
        button.lifetime = lifetime
        button.onExpanded = onExpanded
        button.replacingWord = replacingWord
        button.onReview = onReview
        button.color = tint
        button.apply(surface: surface, ink: ink, accent: accent)
        button.reduceMotion = context.environment.accessibilityReduceMotion
        button.remote = remote
    }
    static func dismantleUIView(_ button: VoiceButtonView, coordinator: ()) { button.detach() }
}

/// A single line follows the end of the transcript. Keep a bounded suffix
/// so a minute of speech never needs a minute-wide layer.
private final class VoiceCaption: UIView {
    let text = UILabel()
    private let fade = CAGradientLayer()
    private var lineWidth: CGFloat = 0
    private var advance: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        text.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: 16, weight: .regular), maximumPointSize: 21)
        text.adjustsFontForContentSizeCategory = true
        text.lineBreakMode = .byClipping
        addSubview(text)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
    }

    required init?(coder: NSCoder) { nil }

    func set(_ value: String?, animated: Bool) {
        let tail = value.map { String($0.suffix(64)) }
        guard tail != text.text else { return }
        // The displayed suffix can stay the same length even as speech
        // advances. Measure the line only on a new draft, never on a frame.
        let width = value.map { ($0 as NSString).size(withAttributes: [.font: text.font as Any]).width } ?? 0
        advance = animated && text.text != nil ? width - lineWidth : 0
        lineWidth = width
        text.text = tail
        text.layer.removeAnimation(forKey: "advance")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = ceil(text.intrinsicContentSize.width)
        let overflow = max(0, width - bounds.width)
        text.frame = CGRect(x: -overflow, y: 0, width: max(width, bounds.width), height: bounds.height)
        if overflow > 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fade.frame = bounds
            fade.locations = [0, NSNumber(value: min(1, 16 / max(1, Double(bounds.width))))]
            layer.mask = fade
            CATransaction.commit()
            let shift = min(overflow, advance, 54)
            if shift > 0 {
                let move = CABasicAnimation(keyPath: "position.x")
                move.isAdditive = true
                move.fromValue = shift
                move.toValue = 0
                move.duration = 0.16
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                text.layer.add(move, forKey: "advance")
            }
        } else {
            layer.mask = nil
        }
        advance = 0
    }
}

final class VoiceButtonView: UIControl {
    private enum Phase {
        case idle, holding, starting, listening, locked, ending, decoding, notice, recovery

        var compact: Bool { self == .idle }
        var preparing: Bool { self == .holding || self == .starting }
        var live: Bool { self == .listening || self == .locked }
    }
    private var phase: Phase = .idle
    private var slide: DictationSlide = .normal
    private var point = CGPoint.zero
    private var handsFree = false
    private var hasAudio = false
    private var paused = false
    private var takeID = UUID()
    private var change: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var warmup: Task<Void, Never>?
    private var capture: VoiceCapture?
    private var sink: Dictation.Recording.Continuation?
    private var preview: Dictation.Preview?
    private var draft: String?
    private var destination: VoiceTarget.Destination?
    private var reviewing = false
    private var recoveryMessage: String?
    private var recoveryDraft: String?
    private var recoverySpaced = false
    private var recoveryReviewing = false
    private var announcedLimitWarning = false
    var isBusy: Bool { phase != .idle && phase != .notice }
    weak var remote: VoiceKeyRemote? {
        didSet { if remote !== oldValue, window != nil { remote?.attach(self) } }
    }
    var replacingWord = false {
        didSet {
            // SwiftUI supplies the role after the button first enters the idle state.
            if oldValue != replacingWord, phase == .idle { accessibilityLabel = idleLabel }
        }
    }
    private var idleLabel: String {
        replacingWord ? String(localized: "按住重说") : String(localized: "语音输入")
    }
    var onReview: ((PendingVoiceReview) -> Void)?
    var target: VoiceTarget?
    var onExpanded: (Bool) -> Void = { _ in }
    var reduceMotion = false
    var color = UIColor.label { didSet { if phase == .idle { icon.tintColor = color } } }
    weak var lifetime: KeyboardPanelHostLifetime? {
        didSet {
            guard lifetime !== oldValue else { return }
            rebindPanelHostObserver(self, selector: #selector(shutdown), from: oldValue, to: lifetime)
        }
    }

    private let surface = UIView()
    private let readyTint = UIView()
    private var revealOnLayout = false
    private var compactWidth: CGFloat = 0
    private let caption = VoiceCaption()
    private let elapsed = UILabel()
    private let stop = UIImageView(image: UIImage(systemName: "stop.circle.fill"))
    private var audioBytes = 0
    private var accent = UIColor.systemBlue
    private var inkColor = UIColor.label
    private let meter = UIView()
    private var holdRing: CAShapeLayer?
    private let icon = UIImageView()
    private let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retryButton = UIButton(type: .system)
    private let keepDraftButton = UIButton(type: .system)
    private let dismissButton = UIButton(type: .system)

    private static let approachingLimitSeconds = 50
    private static let stalledMicTicks = 20

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "keyboard.toolbar.voice"
        for view in [surface, meter, stop, elapsed] { view.isUserInteractionEnabled = false }
        surface.layer.cornerCurve = .continuous
        surface.clipsToBounds = true
        surface.addSubview(readyTint)
        elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        elapsed.textAlignment = .center
        elapsed.clipsToBounds = true
        stop.contentMode = .scaleAspectFit
        addSubview(surface)
        addSubview(caption)
        addSubview(elapsed)
        addSubview(stop)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.72
        label.textAlignment = .center
        icon.contentMode = .scaleAspectFit
        addSubview(icon)
        addSubview(meter)
        addSubview(label)
        addSubview(spinner)
        configureRecoveryControls()
        show(.idle)
        NotificationCenter.default.addObserver(
            self, selector: #selector(shutdown), name: UIScene.willDeactivateNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(releaseIdlePage), name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil)
    }

    private func configureRecoveryControls() {
        retryButton.setTitle(String(localized: "重试"), for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        retryButton.layer.borderWidth = 1
        retryButton.layer.cornerCurve = .continuous
        retryButton.clipsToBounds = true
        retryButton.accessibilityIdentifier = "keyboard.toolbar.voice.retry"
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        keepDraftButton.setTitle(String(localized: "保留草稿"), for: .normal)
        keepDraftButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        keepDraftButton.layer.cornerCurve = .continuous
        keepDraftButton.clipsToBounds = true
        keepDraftButton.accessibilityIdentifier = "keyboard.toolbar.voice.keepDraft"
        keepDraftButton.addTarget(self, action: #selector(keepDraftTapped), for: .touchUpInside)

        dismissButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)),
            for: .normal)
        dismissButton.accessibilityLabel = String(localized: "关闭")
        dismissButton.accessibilityIdentifier = "keyboard.toolbar.voice.dismiss"
        dismissButton.addTarget(self, action: #selector(dismissRecoveryTapped), for: .touchUpInside)

        for button in [retryButton, keepDraftButton, dismissButton] {
            button.isHidden = true
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { nil }

    func apply(surface fill: UIColor, ink: UIColor, accent: UIColor) {
        surface.backgroundColor = fill
        readyTint.backgroundColor = accent
        label.textColor = ink
        caption.text.textColor = ink
        inkColor = ink
        if audioBytes / (Dictation.sampleRate * 2) < Self.approachingLimitSeconds {
            elapsed.textColor = ink.withAlphaComponent(0.72)
        }
        stop.tintColor = accent
        spinner.color = accent
        self.accent = accent
        retryButton.setTitleColor(ink, for: .normal)
        retryButton.backgroundColor = fill
        retryButton.layer.borderColor = ink.withAlphaComponent(0.24).cgColor
        keepDraftButton.backgroundColor = accent
        keepDraftButton.setTitleColor(.white, for: .normal)
        dismissButton.tintColor = ink.withAlphaComponent(0.72)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The top of the candidate band can extend above the keyboard window.
        // Centre the expanded control in the part the user can actually see.
        let top = window.map { max(0, -convert(bounds, to: $0).minY) } ?? 0
        let visible = bounds.inset(by: UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0))
        let height = max(0, min(36, visible.height - 6))
        let bar = CGRect(x: 0, y: visible.midY - height / 2, width: bounds.width, height: height)
        surface.frame = bar
        surface.layer.cornerRadius = height / 2
        readyTint.frame = surface.bounds
        if revealOnLayout, bar.width > compactWidth + 1, height > 0 {
            revealOnLayout = false
            expand(from: convert(point, from: window).x, in: bar)
        }
        let center = CGPoint(x: surface.isHidden ? bounds.midX : 21, y: surface.isHidden ? bounds.midY : bar.midY)
        icon.frame = CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)
        spinner.center = center
        holdRing?.position = center
        meter.frame = CGRect(x: center.x - 16, y: center.y - 14, width: 32, height: 28)
        stop.frame = CGRect(x: bar.maxX - 30, y: bar.midY - 11, width: 22, height: 22)
        let elapsedHeight = min(22, max(16, height - 10))
        let elapsedWidth: CGFloat = 44
        let elapsedRight = stop.isHidden ? bar.maxX - 10 : stop.frame.minX - 6
        elapsed.frame = CGRect(
            x: elapsedRight - elapsedWidth, y: bar.midY - elapsedHeight / 2, width: elapsedWidth, height: elapsedHeight)
        elapsed.layer.cornerRadius = elapsedHeight / 2

        if phase == .recovery {
            let buttonHeight = min(26, max(20, height - 8))
            let buttonY = bar.midY - buttonHeight / 2
            var cursor = bar.maxX - 6
            let dismissWidth: CGFloat = 26
            dismissButton.frame = CGRect(x: cursor - dismissWidth, y: buttonY, width: dismissWidth, height: buttonHeight)
            cursor -= dismissWidth + 4

            if !keepDraftButton.isHidden {
                let keepWidth = max(56, ceil(keepDraftButton.intrinsicContentSize.width) + 16)
                keepDraftButton.frame = CGRect(x: cursor - keepWidth, y: buttonY, width: keepWidth, height: buttonHeight)
                keepDraftButton.layer.cornerRadius = buttonHeight / 2
                cursor -= keepWidth + 4
            }

            let retryWidth = max(44, ceil(retryButton.intrinsicContentSize.width) + 16)
            retryButton.frame = CGRect(x: cursor - retryWidth, y: buttonY, width: retryWidth, height: buttonHeight)
            retryButton.layer.cornerRadius = buttonHeight / 2
            cursor -= retryWidth + 6

            let line = CGRect(x: 34, y: bar.minY, width: max(0, cursor - 34), height: height)
            caption.frame = line
            label.frame = line
            return
        }

        let right: CGFloat =
            if !stop.isHidden && !elapsed.isHidden {
                bar.maxX - elapsed.frame.minX + 6
            } else if !stop.isHidden {
                40
            } else if !elapsed.isHidden {
                58
            } else {
                14
            }
        let line = CGRect(x: 40, y: bar.minY, width: max(0, bar.width - right - 40), height: height)
        caption.frame = line
        label.frame = line
    }

    // Reveal from the actual press, even if the microphone was moved to the end of the toolbar.
    private func expand(from x: CGFloat, in bar: CGRect) {
        let radius = bar.height / 2
        let left = max(bar.minX, min(x - radius, bar.maxX - bar.height))
        let start = CGRect(x: left, y: bar.minY, width: bar.height, height: bar.height)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = UIBezierPath(roundedRect: bar, cornerRadius: radius).cgPath
        let reveal = CABasicAnimation(keyPath: "path")
        reveal.fromValue = UIBezierPath(roundedRect: start, cornerRadius: radius).cgPath
        reveal.toValue = mask.path
        reveal.duration = 0.19
        reveal.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak mask] in
            MainActor.assumeIsolated {
                if self?.layer.mask === mask { self?.layer.mask = nil }
            }
        }
        layer.mask = mask
        mask.add(reveal, forKey: "expand")
        CATransaction.commit()
    }

    private func updateCaption() {
        let live = phase == .listening || phase == .locked
        let active = live || phase == .ending || phase == .decoding
        let visible = active && slide == .normal ? draft : nil
        accessibilityValue = phase.preparing ? String(localized: "正在打开麦克风…") : visible
        label.isHidden = visible != nil
        caption.isHidden = visible == nil
        caption.set(visible, animated: !reduceMotion && UIView.areAnimationsEnabled)
        stop.isHidden = phase != .locked || slide != .normal
        elapsed.isHidden = !live || slide != .normal
        setNeedsLayout()
    }

    private func updateElapsedAppearance(seconds: Int) {
        let approaching = seconds >= Self.approachingLimitSeconds
        if approaching {
            elapsed.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.22)
            elapsed.textColor = .systemOrange
            elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            if !announcedLimitWarning {
                announcedLimitWarning = true
                if UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(
                        notification: .announcement, argument: String(localized: "录音即将达到60秒上限，还剩10秒。"))
                }
            }
        } else {
            elapsed.backgroundColor = .clear
            elapsed.textColor = inkColor.withAlphaComponent(0.72)
            elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }
    }

    private func show(_ next: Phase, notice: String? = nil) {
        let wasCompact = phase.compact
        let stopped = (phase == .listening || phase == .locked) && (next == .ending || next == .decoding)
        let becameReady = !phase.live && next.live
        if wasCompact && next == .holding {
            compactWidth = bounds.width
            revealOnLayout = !reduceMotion && UIView.areAnimationsEnabled && !handsFree
        } else if next.compact {
            revealOnLayout = false
            layer.mask = nil
        }
        if next == .starting, let ring = holdRing {
            ring.strokeEnd = 0.7
            let spin = CABasicAnimation(keyPath: "transform.rotation")
            spin.byValue = CGFloat.pi * 2
            spin.duration = 0.85
            spin.repeatCount = .infinity
            ring.add(spin, forKey: "opening")
        } else if next != .holding {
            holdRing?.removeFromSuperlayer()
            holdRing = nil
        }
        phase = next
        if wasCompact != next.compact { onExpanded(!next.compact) }
        let live = next.live
        let busy = next == .ending || next == .decoding
        let recovering = next == .recovery
        isAccessibilityElement = !recovering
        retryButton.isHidden = !recovering
        keepDraftButton.isHidden = !recovering || recoveryDraft == nil
        dismissButton.isHidden = !recovering
        label.textAlignment = recovering ? .left : .center
        label.font = recovering ? .systemFont(ofSize: 13, weight: .medium) : .preferredFont(forTextStyle: .subheadline)
        label.lineBreakMode = recovering ? .byTruncatingTail : .byTruncatingMiddle
        surface.isHidden = next.compact
        if becameReady && !reduceMotion {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.readyTint.alpha = 0.2
            }
        } else {
            if !live { readyTint.layer.removeAllAnimations() }
            readyTint.alpha = live ? 0.2 : 0
        }
        meter.isHidden = !live && next != .starting
        icon.isHidden = live || busy
        let iconName =
            if recovering {
                "exclamationmark.triangle.fill"
            } else if next == .notice {
                "info.circle"
            } else {
                "mic"
            }
        icon.image = UIImage(
            systemName: iconName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: recovering ? 15 : 18))
        icon.tintColor = recovering ? .systemOrange : color
        icon.alpha = next.preparing ? 0.72 : 1
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        switch next {
        case .idle: label.text = nil
        case .notice: label.text = notice
        case .recovery:
            if let kept = recoveryDraft, let cause = notice {
                label.text = "\(cause) · \(kept)"
            } else {
                label.text = notice
            }
        case .ending, .decoding: label.text = String(localized: "正在识别，轻点取消")
        case .holding, .starting, .listening, .locked:
            switch slide {
            case .cancel: label.text = String(localized: "松开取消")
            case .lock: label.text = String(localized: "松开后保持听写")
            case .normal:
                if next.preparing || (onReview == nil && !replacingWord && !handsFree) {
                    label.text = String(localized: "下滑取消，上滑保持")
                } else if next == .locked {
                    label.text = String(localized: "轻点结束，下滑取消")
                } else if replacingWord {
                    label.text = String(localized: "松开替换，下滑取消，上滑保持")
                } else {
                    label.text = reviewing ? String(localized: "松开校对，下滑取消，上滑保持") : String(localized: "松开上屏，下滑取消，上滑保持")
                }
            }
        }
        accessibilityLabel = label.text ?? idleLabel
        accessibilityHint = next.compact ? String(localized: "轻点两下开始听写，再轻点两下结束。") : nil
        updateCaption()
        if !reduceMotion, UIView.areAnimationsEnabled, stopped {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.14
            layer.add(fade, forKey: "voice")
        }
        setNeedsLayout()
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        touchDown(at: touch.location(in: window))
    }

    /// Points are in the window: a dictation key passes on its own touch. `held` skips the wait that
    /// tells a hold from a tap, which a long press has already been through.
    @discardableResult
    func touchDown(at location: CGPoint, held: Bool = false) -> Bool {
        point = location
        switch phase {
        case .ending, .decoding:
            cancelTake()
            return false
        case .locked: return true
        case .holding where handsFree, .starting where handsFree:
            // A quick upward swipe may have ended before the hold timer fired.
            cancelTake()
            return false
        case .idle, .notice:
            start(locked: false, held: held)
            return true
        case .recovery:
            return false
        default: return false
        }
    }

    private func gesture(_ current: CGPoint) -> DictationSlide {
        DictationSlide(dx: current.x - point.x, dy: current.y - point.y)
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        touchMoved(to: touch.location(in: window))
        return true
    }

    func touchMoved(to location: CGPoint) {
        let next = gesture(location)
        guard next != slide else { return }
        slide = next
        if phase.preparing || phase.live { show(phase) }
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        touchUp(at: touch?.location(in: window))
    }

    func touchUp(at location: CGPoint?) {
        guard let location else {
            cancelTake()
            return
        }
        guard phase == .holding || phase == .starting || phase == .listening || phase == .locked else { return }
        slide = gesture(location)
        switch slide {
        case .cancel: cancelTake()
        case .lock:
            handsFree = true
            slide = .normal
            show(hasAudio ? .locked : phase)
        case .normal:
            if hasAudio {
                finish()
            } else if phase == .holding {
                end(String(localized: "按住说话，或上滑保持听写。"))
            } else {
                cancelTake()
            }
        }
    }

    override func cancelTracking(with event: UIEvent?) { cancelTake() }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            leaveToolbar()
        } else {
            schedulePreparation()
            remote?.attach(self)
        }
    }

    override func accessibilityActivate() -> Bool {
        switch phase {
        case .locked: finish()
        case .idle, .notice: start(locked: true)
        default: cancelTake()
        }
        return true
    }
    override func accessibilityPerformEscape() -> Bool {
        cancelTake()
        return true
    }

    private var standby: VoiceCapture.Standby? {
        if case .keyboard(_, let document) = target { return document.standby }
        return nil
    }

    // A cold WebKit process may outlast the hold. Prepare only the local page,
    // after presentation, while the toolbar is idle. The stream starts on begin.
    private func schedulePreparation() {
        guard window != nil, capture == nil, standby?.available != true else { return }
        warmup?.cancel()
        warmup = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, self.window != nil, self.phase == .idle else { return }
            _ = self.prepareCapture()
        }
    }

    private func prepareCapture() -> VoiceCapture {
        if let capture, capture.reusable { return capture }
        capture?.close()
        if let ready = standby?.take(in: meter) {
            capture = ready
            return ready
        }
        let capture = VoiceCapture()
        self.capture = capture
        capture.prepare(in: meter)
        return capture
    }

    // Feedback follows the gesture deadline. A slow model open must never
    // delay the microphone, and a fast one cannot start recording early.
    private func drawHold(duration: TimeInterval) {
        guard !reduceMotion, UIView.areAnimationsEnabled else { return }
        let ring = CAShapeLayer()
        ring.path =
            UIBezierPath(
                arcCenter: .zero, radius: 15, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true
            ).cgPath
        ring.fillColor = nil
        ring.strokeColor = icon.tintColor.cgColor
        ring.lineCap = .round
        ring.lineWidth = 1.5
        ring.position = icon.center
        layer.addSublayer(ring)
        holdRing = ring
        let progress = CABasicAnimation(keyPath: "strokeEnd")
        progress.fromValue = 0
        progress.toValue = 1
        progress.duration = duration
        ring.add(progress, forKey: "hold")
    }

    private func start(locked: Bool, held: Bool = false) {
        let duration = held ? 0 : 0.14
        let deadline = ContinuousClock.now + .seconds(duration)
        change?.cancel()
        warmup?.cancel()
        guard let outlet = target?.destination(), let store = VoicePreferences.store else {
            end(unavailableNotice)
            return
        }
        destination = outlet
        handsFree = locked
        slide = .normal
        hasAudio = false
        audioBytes = 0
        announcedLimitWarning = false
        recoveryMessage = nil
        recoveryDraft = nil
        elapsed.text = "0:00"
        updateElapsedAppearance(seconds: 0)
        let token = UUID()
        takeID = token
        let pipe = Dictation.Recording.makeStream()
        sink = pipe.continuation
        // The editor finishes sentences; a replaced word sits in the middle of one.
        let polish = !replacingWord && VoicePreferences.defaults.bool(forKey: VoicePreferences.polish)
        let spaced = VoicePreferences.defaults.bool(forKey: VoicePreferences.spaced)
        let ending = replacingWord ? .off : VoicePreferences.endingChoice
        reviewing = onReview != nil && VoicePreferences.shouldReviewBeforeInsert
        let collectChoices = reviewing
        show(.holding)
        if !locked, !held { drawHold(duration: duration) }
        let updates = Dictation.Preview { [weak self] text in
            guard let self, self.takeID == token, self.phase == .listening || self.phase == .locked,
                self.draft != text
            else { return }
            guard self.destination?.valid() == true else {
                self.loseDestination()
                return
            }
            self.draft = text
            self.updateCaption()
        }
        preview = updates
        worker = Task { [weak self] in
            do {
                let result = try await Dictation.recognize(
                    from: store, polish: polish, spaced: spaced, ending: ending, audio: pipe.stream,
                    preview: updates, collectChoices: collectChoices)
                let text = result.text
                guard let self, self.takeID == token, self.phase == .decoding else { return }
                guard self.destination?.valid() == true else {
                    self.loseDestination()
                    return
                }
                if text.isEmpty {
                    self.end(String(localized: "没听清，请再说一次。"))
                    return
                }
                if collectChoices, let onReview = self.onReview {
                    self.end(nil)
                    onReview(PendingVoiceReview(review: result, destination: outlet))
                    return
                }
                let ok = self.destination?.insert(text) == true
                self.end(ok ? nil : String(localized: "未能输入文字，请再说一次。"))
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.takeID == token else { return }
                self.enterRecovery(
                    message: Self.errorMessage(for: error), spaced: spaced, reviewing: collectChoices)
            }
        }
        change = Task { [weak self] in
            await Task.yield()
            guard let self, self.takeID == token, self.phase == .holding else { return }
            let capture = self.prepareCapture()
            if !locked { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard self.takeID == token, self.phase == .holding else { return }
            guard outlet.valid() else {
                self.loseDestination()
                return
            }
            capture.begin(accent: self.accent) { [weak self] event in
                if self?.takeID == token { self?.handle(event) }
            }
            guard self.takeID == token else { return }
            self.paused = true
            outlet.pause()
            self.show(.starting)
            self.watch(token)
        }
    }

    /// The toolbar shows no microphone before dictation is set up; a key can still be pressed.
    private var unavailableNotice: String {
        guard case .keyboard = target else { return String(localized: "请先轻点要输入文字的位置。") }
        if !KeyboardRecipeStore.canWriteSharedContainer {
            return String(localized: "请为松烟键盘打开「允许完全访问」。")
        }
        if !VoicePreferences.isEnabled { return String(localized: "请先在松烟的「语音输入」里打开「离线识别」。") }
        return String(localized: "请先轻点要输入文字的位置。")
    }

    private func watch(_ token: UUID) {
        monitor = Task { [weak self] in
            var ticks = 0
            var heard = 0
            var silentTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.takeID == token else { return }
                if self.window == nil || self.destination?.valid() != true {
                    self.loseDestination()
                    return
                }
                ticks += 1
                if self.phase == .starting && ticks >= Self.stalledMicTicks {
                    self.enterRecovery(
                        message: String(localized: "麦克风打不开，请检查录音权限。"),
                        spaced: VoicePreferences.defaults.bool(forKey: VoicePreferences.spaced),
                        reviewing: self.reviewing)
                    return
                }
                if self.phase == .decoding { return }
                // The meter sends silence too, so a stream without packets has stopped. A call
                // or Siri can take the microphone without WebKit reporting it.
                silentTicks = self.audioBytes == heard ? silentTicks + 1 : 0
                heard = self.audioBytes
                if self.hasAudio && silentTicks >= 8 {
                    self.recognizeReceived()
                    return
                }
            }
        }
    }

    private func handle(_ event: VoiceCapture.Event) {
        switch event {
        case .samples(let pcm):
            guard !pcm.isEmpty else { return }
            if !hasAudio {
                hasAudio = true
                show(handsFree ? .locked : .listening)
                KeyboardFeedbackService.shared.selectionHaptic()
            }
            let second = Dictation.sampleRate * 2
            let before = audioBytes / second
            audioBytes += pcm.count
            let now = audioBytes / second
            if now != before {
                elapsed.text = String(format: "%d:%02d", now / 60, now % 60)
                updateElapsedAppearance(seconds: now)
            }
            preview?.receivedAudio(through: audioBytes)
            sink?.yield(pcm)
        case .denied:
            enterRecovery(
                message: String(localized: "未获麦克风权限，请在系统设置中允许录音。"),
                spaced: VoicePreferences.defaults.bool(forKey: VoicePreferences.spaced),
                reviewing: reviewing)
        case .unavailable:
            if hasAudio {
                recognizeReceived()
            } else {
                enterRecovery(
                    message: String(localized: "无法录音，请使用系统听写。"),
                    spaced: VoicePreferences.defaults.bool(forKey: VoicePreferences.spaced),
                    reviewing: reviewing)
            }
        case .completed: recognizeReceived()
        }
    }

    /// Decodes what arrived, also when an interruption ended the recording: the words are spoken.
    private func recognizeReceived() {
        guard phase != .decoding else { return }
        // The one-minute limit can fire before a downward drag is released.
        if slide == .cancel {
            cancelTake()
            return
        }
        if capture?.reusable != true {
            capture?.close()
            capture = nil
        }
        preview?.stop()
        change?.cancel()
        show(.decoding)
        sink?.finish()
        sink = nil
    }

    private func finish() {
        preview?.stop()
        show(.ending)
        capture?.finish()
        let token = takeID
        change = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.takeID == token, self?.phase == .ending { self?.recognizeReceived() }
        }
    }

    private func cancelTake() {
        if phase != .idle { end(nil) }
    }

    private func loseDestination() {
        if window == nil { cancelTake() } else { end(String(localized: "光标或选区变了，请重新听写。")) }
    }

    @objc private func releaseIdlePage() {
        guard phase == .idle || phase == .decoding || phase == .notice || phase == .recovery else { return }
        warmup?.cancel()
        capture?.close()
        capture = nil
    }

    @objc private func shutdown() {
        cancelTake()
        releaseIdlePage()
    }

    private func leaveToolbar() {
        if phase == .idle, let capture, capture.reusable,
            case .keyboard(let controller, let document) = target,
            controller.isComposingOrDecoding || controller.hasActiveEnglishInput,
            !controller.retired, !controller.hostIsSecureTextEntry
        {
            document.standby.keep(capture)
            self.capture = nil
        }
        shutdown()
    }

    func detach() {
        leaveToolbar()
        lifetime = nil
        target = nil
    }

    private static func errorMessage(for error: Error) -> String {
        if let voiceError = error as? VoiceError {
            switch voiceError {
            case .engine(let code):
                switch code {
                case .invalid: return String(localized: "语音识别参数无效，请重试。")
                case .io: return String(localized: "语音模型文件读取失败，请重新导入。")
                case .format: return String(localized: "语音模型格式不受支持或已损坏，请重新导入。")
                case .limit: return String(localized: "已达到60秒录音上限。")
                case .noAudio: return String(localized: "未检测到有效语音，请重试。")
                case .memory: return String(localized: "内存不足，语音识别已停止。")
                case .cancelled: return String(localized: "语音识别已中断。")
                }
            case .unavailable:
                return String(localized: "语音模型文件读取失败，请重新导入。")
            case .invalidAudio:
                return String(localized: "未检测到有效语音，请重试。")
            case .recognitionFailed:
                return String(localized: "识别失败，请检查语音模型后重试。")
            }
        }
        return String(localized: "识别失败，请检查语音模型后重试。")
    }

    private func enterRecovery(message: String, spaced: Bool, reviewing: Bool) {
        let keptDraft = draft?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preserved = keptDraft?.isEmpty == false ? keptDraft : nil
        takeID = UUID()
        preview?.stop()
        preview = nil
        draft = nil
        change?.cancel()
        monitor?.cancel()
        worker?.cancel()
        if hasAudio && (phase == .listening || phase == .locked || phase == .ending) {
            capture?.discard()
        } else if capture?.reusable != true {
            capture?.close()
            capture = nil
        }
        sink?.finish()
        sink = nil
        if paused {
            paused = false
            destination?.resume()
        }
        recoveryMessage = message
        recoveryDraft = preserved
        recoverySpaced = spaced
        recoveryReviewing = reviewing
        show(.recovery, notice: message)
        if UIAccessibility.isVoiceOverRunning {
            let announcement = preserved.map { "\(message) \($0)" } ?? message
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
        let token = takeID
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.takeID == token, self.phase == .recovery else { return }
                if self.window == nil || self.destination?.valid() != true {
                    self.end(nil)
                    return
                }
            }
        }
    }

    @objc private func keepDraftTapped() {
        guard phase == .recovery, let kept = recoveryDraft, !kept.isEmpty else { return }
        guard let outlet = destination, outlet.valid() else {
            loseDestination()
            return
        }
        let useReview = recoveryReviewing
        let spaced = recoverySpaced
        end(nil)
        if useReview, let onReview {
            onReview(PendingVoiceReview(review: VoiceReview(text: kept, choices: [], spaced: spaced), destination: outlet))
            return
        }
        let ok = outlet.insert(kept)
        if !ok { end(String(localized: "未能输入文字，请再说一次。")) }
    }

    @objc private func retryTapped() {
        guard phase == .recovery else { return }
        let locked = handsFree
        end(nil)
        start(locked: locked)
    }

    @objc private func dismissRecoveryTapped() {
        guard phase == .recovery else { return }
        end(nil)
    }

    private func end(_ message: String?) {
        takeID = UUID()
        preview?.stop()
        preview = nil
        draft = nil
        recoveryMessage = nil
        recoveryDraft = nil
        change?.cancel()
        monitor?.cancel()
        worker?.cancel()
        if message == nil && hasAudio && (phase == .listening || phase == .locked || phase == .ending) {
            capture?.discard()
        } else if capture?.reusable != true {
            capture?.close()
            capture = nil
        }
        sink?.finish()
        sink = nil
        let outlet = destination
        destination = nil
        if paused {
            paused = false
            outlet?.resume()
        }
        guard let message else {
            show(.idle)
            schedulePreparation()
            return
        }
        show(.notice, notice: message)
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: message) }
        let token = takeID
        change = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.takeID == token {
                self?.show(.idle)
                self?.schedulePreparation()
            }
        }
    }
}
