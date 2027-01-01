"""Execute production KeyboardPageControlFace and AlternateCharacterKeyAccessibility rules."""

import sys
import unittest

from swift_probe import ROOT, production_modules, run, scratch_directory, section


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class HeldKeyAccessibilityTests(unittest.TestCase):
    def test_control_face_spoken_names_and_alternate_key_accessibility(self):
        chrome = (ROOT / "Apps/SharedKeyboard/KeyboardAuthoredPageChrome.swift").read_text(encoding="utf-8")
        control_face = section(
            chrome,
            "enum KeyboardPageControlFace {",
            "/// The UI-layer dispatch of an authored page.",
        )

        alt_key = (ROOT / "Apps/SharedKeyboard/AlternateCharacterKey.swift").read_text(encoding="utf-8")
        ax_resolver = alt_key[alt_key.index("struct AlternateCharacterKeyAccessibility: Equatable {") :]

        checks = r'''
let policy = KeyboardControlPolicy(
    page: .letters, isEnglishMode: false, hasGlobe: true,
    isPhoneLayout: false, usesASCIIPunctuation: false,
    usesCategorySymbolPage: false, script: .simplifiedChinese)

// MARK: - KeyboardPageControlFace: every LayoutAction.Kind case

let expectedControlLabels: [(LayoutAction, String)] = [
    (LayoutAction(.globe), String(localized: "切换系统输入法")),
    (LayoutAction(.backspace), String(localized: "退格")),
    (LayoutAction(.enter), KeyLabelPolicy.returnAccessibilityLabel(isComposing: false, intent: .lineBreak)),
    (LayoutAction(.space), KeyLabelPolicy.spaceAccessibilityLabel(script: .simplifiedChinese, isComposing: false)),
    (LayoutAction(.shift), String(localized: "上档键")),
    (LayoutAction(.modeSwitch), String(localized: "切换键盘布局")),
    (LayoutAction(.pageSwitch, value: "numeric"),
     policy.pageSwitchAccessibilityLabel(for: .numeric, isBundledPhonePad: false)),
    (LayoutAction(.pageSwitch, value: "symbols"),
     policy.pageSwitchAccessibilityLabel(for: .symbols, isBundledPhonePad: false)),
    (LayoutAction(.pageSwitch, value: "letters"),
     policy.pageSwitchAccessibilityLabel(for: .letters, isBundledPhonePad: false)),
    (LayoutAction(.layoutPageSwitch, value: "phone9:numeric"),
     String(localized: "切换到\(KeyboardLayoutKind.phone9.userTitle)并打开\(String(localized: "数字符号页"))")),
    (LayoutAction(.languageSwitch), policy.languageAccessibilityLabel(for: nil)),
    (LayoutAction(.symbolLock), String(localized: "锁定符号页")),
    (LayoutAction(.symbolLibrary), KeyLabelPolicy.symbolLibraryAccessibilityLabel()),
    (LayoutAction(.clearInput), String(localized: "清空当前输入")),
    (LayoutAction(.voice), String(localized: "语音输入")),
    (LayoutAction(.moveCursor), String(localized: "移动光标")),
    (LayoutAction(.kanaModifier), String(localized: "kana.modify")),
    (LayoutAction(.cursorLeft), String(localized: "kana.cursorLeft")),
]

for (action, expected) in expectedControlLabels {
    let spoken = KeyboardPageControlFace.accessibilityLabel(for: action, policy: policy)
    precondition(spoken == expected, "accessibilityLabel mismatch for \(action.type): got \(String(describing: spoken)), expected \(expected)")

    let option = LayoutOption(action)
    let actionName = KeyboardPageControlFace.accessibilityActionName(for: option, policy: policy)
    precondition(actionName == expected, "accessibilityActionName mismatch for \(action.type): got \(String(describing: actionName)), expected \(expected)")
    precondition(!(actionName ?? "").hasPrefix("输入 "), "non-text action \(action.type) must not use text-entry prefix: \(String(describing: actionName))")
}

// Explicit return accessibility label takes precedence when provided.
let sendReturn = KeyboardPageControlFace.accessibilityLabel(
    for: LayoutAction(.enter), policy: policy, returnAccessibilityLabel: "发送")
precondition(sendReturn == "发送", "explicit returnAccessibilityLabel should win")

// Text/kana actions return nil for both control accessibilityLabel and option accessibilityActionName
// so AlternateCharacterKey falls back to its own "输入 …" formatter without per-rebuild work.
for textAction in [LayoutAction(.code, value: "a"), LayoutAction(.literal, value: "，"), LayoutAction(.kana, value: "a")] {
    precondition(
        KeyboardPageControlFace.accessibilityLabel(for: textAction, policy: policy) == nil,
        "text/kana action \(textAction.type) should not claim a control label")
    let option = LayoutOption(label: "x", action: textAction)
    precondition(
        KeyboardPageControlFace.accessibilityActionName(for: option, policy: policy) == nil,
        "text/kana action \(textAction.type) should return nil for accessibilityActionName")
}

// MARK: - AlternateCharacterKeyAccessibility: labels, traits, hints, and custom actions

// 1. Held control key uses cap.accessibilityLabel over raw glyph title, preserves explicit
// control action names, and falls back to "输入 …" when accessibilityActionName is nil.
let globeCap = KeyCap(
    id: "globe", title: "🌐", action: .switchKeyboard,
    accessibilityLabel: String(localized: "切换系统输入法"))
let backspaceOption = KeyCap(
    id: "opt-0", title: "⌫", action: .backspace,
    accessibilityActionName: String(localized: "退格"))
let literalOption = KeyCap(id: "opt-1", title: "，", action: .literal("，"))
let heldGlobe = AlternateCharacterKeyAccessibility.resolve(
    cap: globeCap, alternates: [backspaceOption, literalOption])
precondition(heldGlobe.label == String(localized: "切换系统输入法"), "globe must announce localized control name")
precondition(!heldGlobe.isAdjustable, "non-cursor key must not be adjustable")
precondition(
    heldGlobe.actions == [
        .select(name: String(localized: "退格"), cap: backspaceOption),
        .select(name: String(localized: "输入 ，"), cap: literalOption),
    ],
    "custom actions must preserve explicit action names")

// 2. Cursor-only key (holdsCursor, no alternates) keeps .adjustable and VoiceOver adjustable hint.
let cursorOnlyHold = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "k", title: "a", action: .code("a")),
    alternates: [], holdsCursor: true, slidesFreely: false)
precondition(cursorOnlyHold.isAdjustable, "cursor-only holdsCursor key must retain .adjustable")
precondition(cursorOnlyHold.hint == String(localized: "上下轻扫移动光标"), "cursor-only hold hint mismatch")
precondition(cursorOnlyHold.actions.isEmpty, "cursor-only key should not duplicate cursor steps in custom actions")

// 3. Cursor-only spacebar (slidesFreely, no alternates) keeps .adjustable and VoiceOver adjustable hint.
let cursorOnlySpace = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "space", title: "空格", action: .space),
    alternates: [], holdsCursor: false, slidesFreely: true)
precondition(cursorOnlySpace.isAdjustable, "cursor-only slidesFreely key must retain .adjustable")
precondition(cursorOnlySpace.hint == String(localized: "上下轻扫移动光标"), "cursor-only space hint mismatch")
precondition(cursorOnlySpace.actions.isEmpty, "cursor-only space should have no custom actions")

// 4. Multi-action cursor key (holdsCursor + alternates) omits .adjustable and appends cursor custom actions.
let multiCursorHold = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "k", title: "a", action: .code("a")),
    alternates: [literalOption], holdsCursor: true, slidesFreely: false)
precondition(!multiCursorHold.isAdjustable, "multi-action holdsCursor key must omit .adjustable")
precondition(
    multiCursorHold.hint == String(localized: "使用辅助功能操作移动光标或选择其他选项"),
    "multi-action cursor hint must describe VoiceOver custom actions")
precondition(
    multiCursorHold.actions == [
        .select(name: String(localized: "输入 ，"), cap: literalOption),
        .moveCursor(name: String(localized: "向右移动光标"), step: 1),
        .moveCursor(name: String(localized: "向左移动光标"), step: -1),
    ],
    "multi-action cursor key must append right/left cursor actions")

// 5. Multi-action spacebar (slidesFreely + alternates) omits .adjustable and appends cursor custom actions.
let multiCursorSpace = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "space", title: "空格", action: .space),
    alternates: [backspaceOption], holdsCursor: false, slidesFreely: true)
precondition(!multiCursorSpace.isAdjustable, "multi-action slidesFreely key must omit .adjustable")
precondition(
    multiCursorSpace.hint == String(localized: "使用辅助功能操作移动光标或选择其他选项"),
    "multi-action space hint mismatch")
precondition(
    multiCursorSpace.actions == [
        .select(name: String(localized: "退格"), cap: backspaceOption),
        .moveCursor(name: String(localized: "向右移动光标"), step: 1),
        .moveCursor(name: String(localized: "向左移动光标"), step: -1),
    ],
    "multi-action space must expose alternates and cursor actions")

// 6. Cursor + letterSwipe (no alternates) also omits .adjustable and exposes both swipes and cursor actions.
let swipeA = KeyCap(id: "sw-a", title: "a", action: .code("a"))
let swipeB = KeyCap(id: "sw-b", title: "b", action: .code("b"))
let multiCursorSwipe = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "ab", title: "ab", action: .code("a")),
    alternates: [], letterGroup: ["a", "b"], letterSwipe: [swipeA, swipeB],
    holdsCursor: true, slidesFreely: false)
precondition(!multiCursorSwipe.isAdjustable, "cursor key with letterSwipe must omit .adjustable")
precondition(multiCursorSwipe.label == "a b", "merged letterGroup label must stay space-separated")
precondition(
    multiCursorSwipe.actions == [
        .select(name: String(localized: "输入 a"), cap: swipeA),
        .select(name: String(localized: "输入 b"), cap: swipeB),
        .moveCursor(name: String(localized: "向右移动光标"), step: 1),
        .moveCursor(name: String(localized: "向左移动光标"), step: -1),
    ],
    "cursor key with letterSwipe must expose swipes and cursor actions")

// 7. Picker / explicit selection fallbacks stay intact when accessibilityActionName is nil.
let quickSym = KeyCap(id: "qs-0", title: "？", action: .literal("？"))
let explicitSelection = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "qs", title: "，", action: .literal("，")),
    alternates: [quickSym], requiresExplicitAlternateSelection: true)
precondition(
    explicitSelection.actions == [.select(name: String(localized: "设为快捷符号：？"), cap: quickSym)],
    "explicit alternate selection fallback mismatch")

let pickerCap = KeyCap(id: "kb-0", title: "全拼", action: .cycleLayout)
let picker = AlternateCharacterKeyAccessibility.resolve(
    cap: KeyCap(id: "lang", title: "中/英", action: .cycleLayout),
    alternates: [pickerCap], layoutPicker: true, otherPackageName: { _ in "松烟" })
precondition(
    picker.actions == [.select(name: String(localized: "切换到「松烟」的「全拼」"), cap: pickerCap)],
    "layoutPicker package fallback mismatch")
'''

        with scratch_directory("held-key-ax") as scratch:
            source = scratch / "main.swift"
            source.write_text(
                "import Foundation\nimport KeyboardCore\nimport LayoutKit\n\n"
                + control_face
                + "\n\n"
                + ax_resolver
                + "\n\n"
                + checks,
                encoding="utf-8",
            )
            modules = production_modules()
            binary = scratch / "probe"
            run(
                [
                    "xcrun",
                    "swiftc",
                    "-I",
                    str(modules),
                    "-L",
                    str(modules),
                    "-lKeyboardCore",
                    "-lLayoutKit",
                    "-Xlinker",
                    "-rpath",
                    "-Xlinker",
                    str(modules),
                    str(source),
                    "-o",
                    str(binary),
                ]
            )
            run([str(binary)])


if __name__ == "__main__":
    unittest.main()
