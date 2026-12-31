"""Letters type at the press inside a composition, and leave with any other gesture; a held key moves the
cursor and offers its options at once.

Replays the production touch handlers of the letter key on macOS. Only UIKit's touch objects and
the drawing around the handlers are doubles.
"""
import sys
import unittest

from swift_probe import ROOT, production_modules, run, scratch_directory, section

DOUBLES = """
struct UITouch {
    let point: CGPoint
    func location(in view: Any?) -> CGPoint {
        guard let key = view as? CharacterButton else { return point }
        return CGPoint(x: point.x - key.frame.minX, y: point.y - key.frame.minY)
    }
}
struct UIEvent {}
@MainActor final class Window {
    var keys: [CharacterButton] = []
    func hitTest(_ point: CGPoint, with event: UIEvent?) -> CharacterButton? {
        keys.first { $0.frame.contains(point) }
    }
}
@MainActor class UIControl {
    var window: Window?
    let frame: CGRect
    var bounds: CGRect { CGRect(origin: .zero, size: frame.size) }
    var superview: CharacterButton? { nil }
    var isEnabled = true
    var isHighlighted = false
    init(frame: CGRect) { self.frame = frame }
    func convert(_ point: CGPoint, from window: Window?) -> CGPoint {
        CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
    }
    func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool { false }
    func endTracking(_ touch: UITouch?, with event: UIEvent?) {}
    func cancelTracking(with event: UIEvent?) {}
}
enum UIAccessibility {
    static let isVoiceOverRunning = false
    static let isReduceMotionEnabled = true
}
struct Transform { func translatedBy(x: CGFloat, y: CGFloat) -> Self { self } }
@MainActor final class KeyCalloutView {
    var alpha = 1.0
    var transform = Transform()
    func removeFromSuperview() {}
    func hide(for key: CharacterButton, immediately: Bool) {}
}
enum UIView {
    enum Option { case curveEaseOut }
    static func animate(
        withDuration: Double, delay: Double, options: [Option], animations: () -> Void,
        completion: (Bool) -> Void
    ) {}
}
@MainActor final class UIScrollView {
    func removeFromSuperview() {}
    func removeGestureRecognizer(_ tap: Int) {}
}
struct KeyboardFeedbackService {
    static let shared = Self()
    func alternateHighlightMoved() {}
    func caretModeEntered() {}
}
@MainActor final class VoiceKey {
    let remote = Remote()
    @MainActor final class Remote {
        func move(to point: CGPoint) {}
        func release(at point: CGPoint?) {}
        func cancel() {}
    }
}
enum PendingTouchOffsets { static func record(letter: Character, dxPct: Int, dyPct: Int) {} }

@MainActor final class CharacterButton: UIControl, KeyboardRolloverPress {
    var cap: KeyCap?
    var alternates: [KeyCap] = []
    var letterSwipe: [KeyCap] = []
    var flickTarget: KeyCap?
    var flickConfigured: KeyFlick.Direction? = .down
    var hasFlick = true
    var flickThreshold: Double { KeyFlick.threshold(keyHeight: Double(bounds.height)) }
    var layoutPicker = false
    var longPressDelay = 60.0
    var onSelect: ((KeyCap) -> Void)?
    var pressTyping: KeyboardPressTyping?
    var voiceKey: VoiceKey?
    var typedOnPress = false
    var dictating = false, didHold = false, didSwipeUp = false, slidOff = false, consumed = false
    var exitedUpward = false, exitedDownward = false, exitedSideways = false, didLetterSwipe = false
    var flickDirection: KeyFlick.Direction?
    var letterTracker: LetterSwipeTracker?
    var swipeChoice: Int?
    var touchOrigin = CGPoint.zero, lastLocation = CGPoint.zero, layoutHoldOrigin = CGPoint.zero
    var holdTimer: Timer?, scrollTimer: Timer?
    var popup: UIScrollView?
    var popupHost: KeyCalloutView?, keyPreview: KeyCalloutView?, popupBackdrop: KeyCalloutView?
    var popupTapRecognizer: Int?
    var layoutPickerPinned = false
    var popupLabels: [Int] = [], layoutCheckmarks: [Int: Int] = [:], cellAlternates: [Int] = []
    var moveCursor: ((Int) -> Void)?
    var listsCursor = false, cursorComesFirst = false, movingCursor = false, fadesLabels = false
    var holdsCursor: Bool { listsCursor && moveCursor != nil }
    var holdsOnlyDictation: Bool { false }
    var cursorHold = CursorHold()
    var cursorX: CGFloat = 0
    var openingAlternate: Int?
    var highlightedAlternate: Int?, dragGeometry: Int?, motionGuard: Int?, dragAnchor: Int?
    var explicitSelection = ExplicitAlternateSelection()

    func resetFlickVisual() {}
    func updateVerticalFlick() {}
    func updateSidewaysFlick() {}
    func showKeyPreviewIfNeeded() {}
    func updateAppearance(in rect: CGRect) {}
    func pinLayoutPicker() {}
    func updateSelection(at point: CGPoint, emitHighlight: Bool = true) {
        if holdsCursor, !cursorHold.isChoosing { highlightedAlternate = cursorComesFirst ? nil : openingAlternate }
    }
    func dragDrop(at point: CGPoint) -> Double { 0 }
    func beginDictation(held: Bool) -> Bool { false }
    func popupReleaseSelection(at point: CGPoint, in popup: UIScrollView) -> KeyCap? {
        highlightedAlternate.map { alternates[$0] }
    }
    func holdDelayElapsed() {
        takeBackLetter()
        didHold = true
        popup = UIScrollView()
        openingAlternate = 0
        highlightedAlternate = 0
        updateSelection(at: lastLocation)
    }
"""

CHECKS = """
}

/// One row of keys over a composition that already holds "x".
@MainActor final class Board {
    var typed = "x"
    let window = Window()
    init(_ letters: [String], allowed: Bool = true) {
        for (index, letter) in letters.enumerated() {
            let key = CharacterButton(frame: CGRect(x: index * 60, y: 0, width: 60, height: 50))
            key.window = window
            key.cap = KeyCap(id: letter, title: letter, action: .code(letter))
            key.alternates = [KeyCap(id: "alt", title: "1", action: .literal("1"))]
            key.onSelect = { [unowned self] cap in
                switch cap.action {
                case .code(let text), .literal(let text): typed += text
                case .space: typed += " "
                default: break
                }
            }
            key.pressTyping = KeyboardPressTyping(
                isAllowed: { _ in allowed }, onType: { $0() },
                onTakeBack: { [unowned self] in typed.removeLast() })
            window.keys.append(key)
        }
    }
    func down(_ index: Int) {
        KeyRollover.keyDown(window.keys[index])
        precondition(window.keys[index].beginTracking(touch(index), with: nil))
    }
    func touch(_ index: Int, dx: Double = 0, dy: Double = 0) -> UITouch {
        let frame = window.keys[index].frame
        return UITouch(point: CGPoint(x: frame.midX + dx, y: frame.midY + dy))
    }
    func move(_ index: Int, dx: Double = 0, dy: Double = 0) {
        _ = window.keys[index].continueTracking(touch(index, dx: dx, dy: dy), with: nil)
    }
    func up(_ index: Int, dx: Double = 0, dy: Double = 0) {
        window.keys[index].endTracking(touch(index, dx: dx, dy: dy), with: nil)
    }
}

/// A space bar whose long press lists "1", with moving the cursor before it or left out.
@MainActor final class SpaceBoard {
    let board = Board(["a"])
    var moved = 0
    var key: CharacterButton { board.window.keys[0] }
    init(cursor: Bool, first: Bool = true) {
        key.cap = KeyCap(id: "space", title: "空格", action: .space)
        key.hasFlick = false
        key.pressTyping = nil
        key.listsCursor = cursor
        key.cursorComesFirst = cursor && first
        key.moveCursor = { [unowned self] in moved += $0 }
    }
    /// Touches the bar, holds it when `held`, follows `path` and lifts at its end.
    func press(held: Bool = true, _ path: [(dx: Double, dy: Double)] = [(0, 0)]) {
        board.down(0)
        if held { key.holdDelayElapsed() }
        for step in path { board.move(0, dx: step.dx, dy: step.dy) }
        board.up(0, dx: path.last!.dx, dy: path.last!.dy)
    }
}

@main struct Checks {
    @MainActor static func main() {
        func expect(_ board: Board, _ text: String, _ message: String) {
            precondition(board.typed == text, "\\(message): \\(board.typed)")
        }
        let idle = Board(["a"], allowed: false)
        idle.down(0)
        expect(idle, "x", "a letter that may not type at the press waits")
        idle.up(0)
        expect(idle, "xa", "and types at the release")

        let tap = Board(["a", "b"])
        tap.down(0)
        expect(tap, "xa", "a letter shows while its key is down")
        tap.up(0)
        expect(tap, "xa", "the release adds nothing")

        let cancelled = Board(["a"])
        cancelled.down(0)
        cancelled.window.keys[0].cancelTracking(with: nil)
        expect(cancelled, "x", "a cancelled touch leaves nothing")

        let hold = Board(["a"])
        hold.down(0)
        hold.window.keys[0].holdDelayElapsed()
        expect(hold, "x", "opening the alternates takes the letter back")
        hold.up(0)
        expect(hold, "x1", "the alternate replaces the letter")

        let flick = Board(["a"])
        flick.window.keys[0].flickTarget = KeyCap(id: "f", title: "7", action: .literal("7"))
        flick.down(0)
        flick.move(0, dy: 40)
        flick.up(0, dy: 40)
        expect(flick, "x7", "a flick replaces the letter")

        let voided = Board(["a"])
        voided.down(0)
        voided.move(0, dy: 40)
        voided.up(0, dy: 40)
        expect(voided, "x", "a flick with nothing to type leaves nothing")

        let slide = Board(["a", "b"])
        slide.window.keys[0].hasFlick = false
        slide.down(0)
        slide.move(0, dx: 60)
        expect(slide, "x", "leaving the key takes the letter back")
        slide.up(0, dx: 60)
        expect(slide, "xb", "the key under the finger types instead")

        let swipe = Board(["a"])
        let pair = ["a", "b"].map { KeyCap(id: $0, title: $0, action: .code($0)) }
        swipe.window.keys[0].letterSwipe = pair
        swipe.down(0)
        swipe.move(0, dx: 29)
        expect(swipe, "x", "a sideways pick takes the pressed letter back")
        swipe.up(0, dx: 29)
        expect(swipe, "xb", "the picked letter replaces it")

        let roll = Board(["a", "b"])
        roll.down(0)
        roll.down(1)
        roll.up(0)
        roll.up(1)
        expect(roll, "xab", "overlapping taps type once each, in press order")

        let crossed = Board(["a", "b"])
        crossed.down(0)
        crossed.move(0, dy: 40)
        crossed.down(1)
        expect(crossed, "xb", "a flick loses its own letter before the next key types")
        crossed.up(1)
        crossed.up(0, dy: 40)
        expect(crossed, "xb", "and nothing else")

        let slid = SpaceBoard(cursor: true)
        slid.press([(-14, 0), (-26, 0), (-38, 0)])
        expect(slid.board, "x", "a slide on the held bar types nothing")
        precondition(slid.moved == -2, "it moves the cursor: \\(slid.moved)")

        let still = SpaceBoard(cursor: true)
        still.press()
        expect(still.board, "x ", "a hold that neither slides nor chooses is a space")

        let rose = SpaceBoard(cursor: true)
        rose.press([(0, -30), (40, -30)])
        expect(rose.board, "x1", "a rise chooses, and a slide up there is not the cursor's")
        precondition(rose.moved == 0)

        let fell = SpaceBoard(cursor: true)
        fell.press([(0, -30), (0, 0), (14, 0), (26, 0)])
        expect(fell.board, "x", "back at the bar the finger may still move the cursor")
        precondition(fell.moved == 1)

        let second = SpaceBoard(cursor: true, first: false)
        second.press()
        expect(second.board, "x1", "an option in front of the cursor is picked by a still hold")

        let free = SpaceBoard(cursor: false)
        free.press(held: false, [(14, 0), (26, 0)])
        expect(free.board, "x", "a slide without a hold types nothing")
        precondition(free.moved == 1, "options do not take the bar's own slide away")
        print("press typing: ok")
    }
}
"""


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class PressTyping(unittest.TestCase):
    def test_letters_type_at_the_press_and_leave_with_other_gestures(self):
        key = (ROOT / "Apps/SharedKeyboard/AlternateCharacterKey.swift").read_text(encoding="utf-8")
        popup = (ROOT / "Apps/SharedKeyboard/AlternateCharacterKey+Popup.swift").read_text(encoding="utf-8")
        appearance = (ROOT / "Apps/SharedKeyboard/KeyboardAppearance.swift").read_text(encoding="utf-8")
        source = "\n".join([
            "import CandidateKit", "import CoreGraphics", "import Foundation", "import KeyboardCore",
            "import LayoutKit",
            section(key, "/// A key that acts on release.", "/// Ordered alternate KeyCaps"),
            section(appearance, "struct KeyboardPressTyping {", "extension EnvironmentValues"),
            DOUBLES,
            section(key, "        private var trackingBounds: CGRect {", "        // MARK: - Flick transition"),
            section(key, "        private func trackLetterSwipe() -> Bool {",
                    "        override func point(inside point: CGPoint"),
            section(popup, "    @objc func cancelPress() {", "    private func showAlternates()")
            .replace("@objc ", ""),
            CHECKS,
        ])
        with scratch_directory("press-typing") as directory:
            modules = production_modules()
            main = directory / "PressTyping.swift"
            main.write_text(source, encoding="utf-8")
            binary = directory / "probe"
            run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-I", str(modules),
                 "-L", str(modules), "-module-cache-path", str(directory / "module-cache"),
                 "-lKeyboardCore", "-lLayoutKit", "-lCandidateKit",
                 "-Xlinker", "-rpath", "-Xlinker", str(modules), str(main), "-o", str(binary)])
            self.assertIn("press typing: ok", run([str(binary)]))


if __name__ == "__main__":
    unittest.main()
