import Foundation
import KeyboardCore
import LayoutKit
import UIKit

/// Layout facts the authored page shell (chrome != nil) resolves before drawing anything.
///
/// The root width is the real key-area width of the keyboard, and the split activation is settled
/// exactly once against it: a row inside a rail-narrowed main area must never re-apply the
/// automatic width threshold, or a split keyboard would silently re-join below 600pt of inner width.
struct KeyboardAuthoredPageMetrics: Equatable {
    static let spacing: Double = 4
    static let minimumKeyHeight: Double = 44

    let rootWidth: Double
    let keyHeight: Double
    let rowsHeight: Double
    let bottomHeight: Double
    let leadingWidth: Double
    let trailingWidth: Double
    let mainWidth: Double
    let bottomWidth: Double
    let leadingRailHeight: Double
    let trailingRailHeight: Double
    let totalHeight: Double

    init(
        rootWidth: Double, keyHeight: Double, rowCount: Int,
        hasLeading: Bool, hasTrailing: Bool, hasBottom: Bool, hasTrailingSpansBottom: Bool,
        leadingWidth: Double?, trailingWidth: Double?
    ) {
        let width = rootWidth.isFinite ? max(0, rootWidth) : 0
        let height = keyHeight.isFinite ? max(0, keyHeight) : 0
        let spacing = Self.spacing
        let rows = Double(max(0, rowCount))
        // A materialized keypad/category page left the rail widths nil so its shell keeps the
        // built-in phone keypad geometry it was copied from.
        let defaultRail = PhoneKeypadMetrics.resolve(width: width, rowHeight: height).railWidth
        var leading = hasLeading ? Self.railWidth(leadingWidth ?? defaultRail, rootWidth: width) : 0
        var trailing = hasTrailing ? Self.railWidth(trailingWidth ?? defaultRail, rootWidth: width) : 0
        // Keep a usable main area: shrink both rails together instead of overflowing the shell.
        let minimumMain = min(width, PhoneKeypadMetrics.minimumTouchTarget * 3 + spacing * 2)
        let gaps = (leading > 0 ? spacing : 0) + (trailing > 0 ? spacing : 0)
        if leading + trailing > width - gaps - minimumMain {
            let allowed = max(0, width - gaps - minimumMain)
            let total = leading + trailing
            if total > 0 {
                let keptLeading = allowed * leading / total
                leading = keptLeading
                trailing = allowed - keptLeading
            }
        }
        self.rootWidth = width
        self.keyHeight = height
        self.leadingWidth = leading
        self.trailingWidth = trailing
        mainWidth = max(0, width - (leading > 0 ? leading + spacing : 0) - (trailing > 0 ? trailing + spacing : 0))
        rowsHeight = rows > 0 ? rows * (height + spacing) - spacing : 0
        bottomHeight = hasBottom ? height : 0
        bottomWidth =
            hasTrailing && hasTrailingSpansBottom ? max(0, width - trailing - spacing) : width
        leadingRailHeight = hasLeading ? rowsHeight : 0
        trailingRailHeight =
            hasTrailing
            ? (hasTrailingSpansBottom ? rowsHeight + (hasBottom ? spacing + bottomHeight : 0) : rowsHeight)
            : 0
        totalHeight = rowsHeight + (hasBottom ? spacing + bottomHeight : 0)
    }

    /// A keypad can fit four operators beside its three digit rows, including compact heights.
    /// Longer rails still scroll instead of shrinking every extra key into the same space.
    func railMinimumKeyHeight(keyCount: Int, isKeypad: Bool) -> Double {
        guard isKeypad else { return Self.minimumKeyHeight }
        let slots = Double(max(3, min(4, keyCount)))
        return min(Self.minimumKeyHeight, max(0, (rowsHeight + Self.spacing) / slots - Self.spacing))
    }

    private static func railWidth(_ value: Double, rootWidth: Double) -> Double {
        let finite = value.isFinite ? value : 0
        return min(max(0, finite), rootWidth)
    }
}

/// One authored action and the stable key path it belongs to. The renderer routes every tap via the
/// key cap's stable id, never via a label, so an author may rename a control without changing what it does.
struct KeyboardPageAuthoredActionTable {
    struct Entry: Equatable {
        let path: KeyboardPageKeyPath
        let action: LayoutAction
        /// A long-press option: on an English letter page it types an explicit variant instead of
        /// the plain code, exactly like a built-in page keycap.
        let isAlternate: Bool
    }

    private var entries: [String: Entry]

    init(page: KeyboardPageDefinition) {
        var entries: [String: Entry] = [:]
        for (rowIndex, row) in page.rows.enumerated() {
            for (keyIndex, key) in row.keys.enumerated() {
                Self.insert(key, path: .row(rowIndex, key: keyIndex), into: &entries)
            }
        }
        for region in KeyboardPageChrome.Region.allCases {
            for (index, key) in (page.chrome?.keys(in: region) ?? []).enumerated() {
                Self.insert(key, path: .chrome(region, key: index), into: &entries)
            }
        }
        self.entries = entries
    }

    /// One key outside the page's own regions (a category's authored content): the visible face
    /// and its long-press options come from the key, and the caller routes the returned action.
    init(singleKey key: LayoutKey, path: KeyboardPageKeyPath) {
        var entries: [String: Entry] = [:]
        Self.insert(key, path: path, into: &entries)
        self.entries = entries
    }

    private static func insert(
        _ key: LayoutKey, path: KeyboardPageKeyPath, into entries: inout [String: Entry]
    ) {
        entries[capID(path)] = Entry(path: path, action: key.action, isAlternate: false)
        for (index, option) in (key.longPress ?? []).enumerated() {
            entries[optionCapID(path, index)] = Entry(path: path, action: option.action, isAlternate: true)
        }
    }

    func entry(for capID: String) -> Entry? { entries[capID] }

    static func capID(_ path: KeyboardPageKeyPath) -> String {
        switch path {
        case .row(let row, let key): return "page-row-\(row)-\(key)"
        case .chrome(let region, let key): return "page-chrome-\(region.rawValue)-\(key)"
        }
    }

    static func optionCapID(_ path: KeyboardPageKeyPath, _ index: Int) -> String {
        "\(capID(path))-option-\(index)"
    }
}

/// Every live fact an authored page key face reads. Automatic keys draw their native title and
/// state from here; an author label (titleMode == .custom) only replaces the title, never the state.
struct KeyboardPageAuthoredState: Equatable {
    /// The page the keyboard is showing, so a return-to-letters language key knows its meaning.
    var page: KeyboardPage
    var kind: KeyboardPageKind
    var isEnglishMode: Bool
    var shiftState: ShiftState
    var returnTitle: String
    /// Spoken Return name; empty keeps the visible title.
    var returnAccessibilityLabel = ""
    var isReturnEnabled: Bool
    var symbolLocked: Bool
    var isComposing: Bool
    var hasGlobe: Bool
    /// The layouts a jump key may open now; a jump to any other is not drawn. Previews draw them all.
    var jumpLayouts = Set(LayoutInput.Builtin.allCases)
    /// A phone-shaped page (keypad/category) names the symbol page 符号, a 123 row page uses #+=.
    var isPhoneStyled: Bool
    /// Effective panel symbol branch, not the raw controller state. Automatic paired faces and
    /// the language key title/action read this.
    var usesASCIIPunctuation = false
    /// Explicit category decision. A trailing rail alone must never tag a keypad/row page as the
    /// categorized grid (that changes the language key's return/toggle semantics).
    var usesCategorySymbolPage = false
    /// The scheme's input language for automatic faces; author labels never read it.
    var script: KeyLabelScript = .simplifiedChinese
    var languageFace: LanguageKeyFace = .byScript

    var shiftActive: Bool { shiftState.isActive }

    /// The shared policy used for automatic language/page faces. The runtime passes the resolved
    /// category decision and effective symbol branch; previews pass the page's own defaults.
    var controlPolicy: KeyboardControlPolicy {
        KeyboardControlPolicy(
            page: page, isEnglishMode: isEnglishMode, hasGlobe: hasGlobe,
            isPhoneLayout: isPhoneStyled, usesASCIIPunctuation: usesASCIIPunctuation,
            includesBottomEnter: true, usesCategorySymbolPage: usesCategorySymbolPage,
            script: script, languageFace: languageFace)
    }

    /// The real title of a key: the authored label for .custom, otherwise the live native title.
    /// A nil titleMode keeps per-action semantics (see below).
    func title(for key: LayoutKey) -> String {
        switch key.titleMode {
        case .custom:
            return key.label
        case .automatic:
            return automaticTitle(for: key)
        case nil:
            // Without a title mode, Return draws the live host/composition title whatever label it
            // stores, while space draws its label; copying a page must not freeze Return into a
            // stale label.
            return key.action.type == .enter ? returnTitle : key.label
        }
    }

    func languageCurrentSideIsFirst(for key: LayoutKey) -> Bool? {
        KeyboardPageControlFace.languageCurrentSideIsFirst(for: key, policy: controlPolicy)
    }

    private func automaticTitle(for key: LayoutKey) -> String {
        switch key.action.type {
        case .enter: return returnTitle
        case .space: return key.automaticSpaceTitle(policy: controlPolicy, isComposing: isComposing)
        case .literal:
            return key.literalFaceTitle(usesASCIIPunctuation: usesASCIIPunctuation)
        default:
            return KeyboardPageControlFace.title(for: key, policy: controlPolicy) ?? key.label
        }
    }

    /// Native disabled state. clearInput (重输) only clears a live composition.
    func isEnabled(_ key: LayoutKey) -> Bool {
        if key.action.type == .clearInput { return isComposing }
        if key.action.type == .voice { return !isComposing }
        if key.action.type == .shift { return isEnglishMode }
        if key.action.type == .globe { return hasGlobe }
        return true
    }

    /// Spoken Return name: composition confirms, otherwise the visible action word.
    var returnAccessibility: String {
        returnAccessibilityLabel.isEmpty ? returnTitle : returnAccessibilityLabel
    }

    /// Extra accessible value for automatic controls (the visible face stays the native one).
    func accessibilityValue(for key: LayoutKey) -> String? {
        guard key.titleMode == .automatic else { return nil }
        switch key.action.type {
        case .symbolLock: return symbolLocked ? String(localized: "已开启") : String(localized: "已关闭")
        case .shift:
            // Shift draws a glyph in every language, so the spoken state is interface copy.
            return shiftState == .locked
                ? String(localized: "大写锁定")
                : (shiftState == .once ? String(localized: "下一字母大写") : String(localized: "小写"))
        default: return nil
        }
    }
}

/// Automatic faces of the page UI controls. Authored pages and main-layout definition keys read
/// this one table, so a control never carries two names.
enum KeyboardPageControlFace {
    /// The emphasised side of an automatic 中/英 face; nil for any other key or a custom label.
    static func languageCurrentSideIsFirst(for key: LayoutKey, policy: KeyboardControlPolicy) -> Bool? {
        guard key.action.type == .languageSwitch, key.titleMode == .automatic else { return nil }
        return policy.languageCurrentSideIsFirst(for: key.action.languageSwitchBehavior)
    }

    /// The native title of a page UI control, or nil for any other action.
    static func title(for key: LayoutKey, policy: KeyboardControlPolicy) -> String? {
        switch key.action.type {
        case .pageSwitch:
            switch key.action.pageSwitchTarget {
            case .letters: return policy.languageTitle(for: .letters)
            case .numeric: return KeyLabelPolicy.numericPageTitle
            case .symbols: return policy.symbolPageTitle
            case nil: return key.label
            }
        case .layoutPageSwitch: return key.action.layoutPageJump?.pageLabel ?? key.label
        case .languageSwitch: return policy.languageTitle(for: key.action.languageSwitchBehavior)
        case .symbolLock: return KeyLabelPolicy.symbolLockTitle(script: policy.script)
        case .symbolLibrary: return policy.symbolLibraryTitle
        case .clearInput: return KeyLabelPolicy.clearInputTitle(script: policy.script)
        case .shift: return KeyLabelPolicy.shiftTitle(script: policy.script)
        case .voice: return KeyLabelPolicy.voiceTitle(script: policy.script)
        default: return nil
        }
    }

    /// The spoken name of a layout action, or nil for text/kana input actions.
    static func accessibilityLabel(
        for action: LayoutAction, policy: KeyboardControlPolicy,
        isComposing: Bool = false, returnAccessibilityLabel: String? = nil,
        fallbackLabel: String? = nil
    ) -> String? {
        switch action.type {
        case .globe: return String(localized: "切换系统输入法")
        case .backspace: return String(localized: "退格")
        case .enter:
            if let returnAccessibilityLabel, !returnAccessibilityLabel.isEmpty {
                return returnAccessibilityLabel
            }
            return KeyLabelPolicy.returnAccessibilityLabel(isComposing: isComposing, intent: .lineBreak)
        case .space:
            return KeyLabelPolicy.spaceAccessibilityLabel(script: policy.script, isComposing: isComposing)
        case .shift: return String(localized: "上档键")
        case .modeSwitch: return String(localized: "切换键盘布局")
        case .pageSwitch:
            guard let target = action.pageSwitchTarget else { return fallbackLabel }
            return policy.pageSwitchAccessibilityLabel(for: target, isBundledPhonePad: policy.isBundledPhonePad)
        case .layoutPageSwitch:
            guard let jump = action.layoutPageJump else { return fallbackLabel }
            let name = KeyboardLayoutKind(rawValue: jump.layout.rawValue)?.userTitle ?? jump.layout.rawValue
            let pageName =
                jump.page == .symbols ? String(localized: "符号页") : String(localized: "数字符号页")
            return String(localized: "切换到\(name)并打开\(pageName)")
        case .languageSwitch: return policy.languageAccessibilityLabel(for: action.languageSwitchBehavior)
        case .symbolLock: return String(localized: "锁定符号页")
        case .symbolLibrary: return KeyLabelPolicy.symbolLibraryAccessibilityLabel()
        case .clearInput: return String(localized: "清空当前输入")
        case .voice: return String(localized: "语音输入")
        case .moveCursor: return String(localized: "移动光标")
        case .kanaModifier: return String(localized: "kana.modify")
        case .cursorLeft: return String(localized: "kana.cursorLeft")
        case .code, .literal, .kana: return nil
        }
    }

    /// The spoken name of a page UI control, or nil for any other action.
    static func accessibilityLabel(
        for key: LayoutKey, policy: KeyboardControlPolicy,
        isComposing: Bool = false, returnAccessibilityLabel: String? = nil
    ) -> String? {
        accessibilityLabel(
            for: key.action, policy: policy,
            isComposing: isComposing, returnAccessibilityLabel: returnAccessibilityLabel,
            fallbackLabel: title(for: key, policy: policy))
    }

    /// The spoken VoiceOver custom-action name for a long-press option: text actions prefix
    /// `"输入 "`, while control actions announce their localized command name directly.
    static func accessibilityActionName(
        for option: LayoutOption, policy: KeyboardControlPolicy,
        isComposing: Bool = false, returnAccessibilityLabel: String? = nil
    ) -> String {
        switch option.action.type {
        case .code, .literal, .kana:
            return String(localized: "输入 \(option.label)")
        default:
            return accessibilityLabel(
                for: option.action, policy: policy,
                isComposing: isComposing, returnAccessibilityLabel: returnAccessibilityLabel,
                fallbackLabel: option.label) ?? option.label
        }
    }
}

/// The UI-layer dispatch of an authored page. New actions (shift/page switch/language/lock/clear)
/// never become an engine KeyAction; the panel maps them onto controller entries or page state.
struct KeyboardPageAuthoredActions {
    var perform: (KeyboardPageKeyPath, LayoutAction, Bool) -> Void
    /// A primary (short-press) authored control action.
    func primary(_ path: KeyboardPageKeyPath, _ action: LayoutAction) {
        perform(path, action, false)
    }
    /// Shift's double tap locks the case; every other action routes through perform.
    var performShiftDoubleTap: (KeyboardPageKeyPath) -> Void
    var moveCursor: ((Int) -> Void)?
    var systemKeyboardSwitch: ((UIView, UIEvent) -> Void)?
    /// Native space decoration (current keyboard name and its transient switch hint).
    var spaceLayoutName: String?
    var spaceHintName: String?
    var spaceHintToken: UUID?
    /// The native language long-press menu (published keyboards, then More tools). A languageSwitch
    /// key with no authored long press keeps that system menu instead of losing it.
    var languageMenuAlternates: [KeyCap] = []
    var handleLanguageMenu: ((KeyCap) -> Void)? = nil
    /// Native repeating delete: receives whether this call is a repeat, so authored pages keep the
    /// native rule of no haptic/sound per repeat.
    var performNativeDelete: ((KeyboardPageKeyPath, Bool) -> Void)? = nil
}

extension LayoutAction.Kind {
    /// Page-level controls the host dispatches itself; they never become an engine key action.
    /// The kana kinds belong here too: a row, the modifier and the composition caret are resolved
    /// by the kana handler, so an edited board's stored kana key keeps working through the same
    /// page/definition dispatcher instead of needing a fake engine codeword.
    var isPageUI: Bool {
        switch self {
        case .shift, .pageSwitch, .languageSwitch, .symbolLock, .symbolLibrary, .clearInput, .layoutPageSwitch,
            .kana, .kanaModifier, .cursorLeft, .voice, .moveCursor:
            return true
        default: return false
        }
    }
}

extension LayoutAction {
    /// The single ASCII letter this literal key types, or nil for symbols and multi-character text.
    var singleASCIILetter: String? {
        // A bilingual pair is typed through literalValue on every branch; it must never fall back
        // to the English single-letter code path (value=a, asciiValue=★ stays a literal).
        guard type == .literal, asciiValue == nil, let value = value, value.utf8.count == 1,
            let character = value.first, character.isLetter, character.isASCII
        else { return nil }
        return value
    }
}
