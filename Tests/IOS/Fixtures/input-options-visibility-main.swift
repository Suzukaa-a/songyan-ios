import CandidateKit
import Foundation
import KeyboardCore
import LayoutKit

// Verifies InputOptionsVisibility compiled directly from Apps/HostApp/InputOptionsView.swift
// against KeyboardCore, LayoutKit, and CandidateKit.

var failures = 0

func check(_ value: @autoclosure () -> Bool, _ label: String) {
    if value() {
        print("PASS: " + label)
    } else {
        failures += 1
        print("FAIL: " + label)
    }
}

let schemes = [
    KeyboardSchemaDescriptor(id: "kagiroi", name: "Japanese"),
    KeyboardSchemaDescriptor(id: "songyan_pinyin", name: "Quanpin"),
    KeyboardSchemaDescriptor(id: "songyan_flypy", name: "Xiaohe"),
    KeyboardSchemaDescriptor(id: "songyan_jyutping", name: "Jyutping"),
    KeyboardSchemaDescriptor(id: "bopomofo_tw", name: "Zhuyin"),
    KeyboardSchemaDescriptor(id: "cangjie5", name: "Cangjie"),
    KeyboardSchemaDescriptor(id: "jyut6ping3", name: "Cantonese"),
    KeyboardSchemaDescriptor(id: "rime_ice", name: "RimeIce"),
    KeyboardSchemaDescriptor(id: "my_custom_sp", name: "Personal"),
]

// MARK: - Kana12 visibility (explicit board, legacy nil board, user copy, customized override)

let baseRegistry = try LayoutRegistry()
let explicitKana = PublishedKeyboard(schemaID: "kagiroi", layout: .qwerty26, board: "kana12")
let explicitRomaji = PublishedKeyboard(schemaID: "kagiroi", layout: .qwerty26, board: "romaji26")
let legacyKagiroi = PublishedKeyboard(schemaID: "kagiroi", layout: .qwerty26)
let pinyin26 = PublishedKeyboard(schemaID: "songyan_pinyin", layout: .qwerty26)

check(
    InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [explicitKana], descriptors: schemes, in: baseRegistry),
    "explicit board == kana12 shows kana flick-only")
check(
    !InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [explicitRomaji], descriptors: schemes, in: baseRegistry),
    "explicit romaji26 hides kana flick-only")
check(
    !InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [legacyKagiroi], descriptors: schemes, in: baseRegistry),
    "legacy nil-board kagiroi without saved pairing defaults to romaji26 and hides kana flick-only")
check(
    !InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [pinyin26], descriptors: schemes, in: baseRegistry),
    "non-Japanese keyboard hides kana flick-only")
check(
    InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: true, keyboards: [pinyin26], descriptors: schemes, in: baseRegistry),
    "customized kana flick-only stays visible even without a kana12 keyboard")

// Older record with board == nil whose saved pairing points to kana12.
var legacyPairedRegistry = try LayoutRegistry()
let kagiroiKey = KeyboardCompositionKey(inputMethodID: "kagiroi", layout: .qwerty26)
try legacyPairedRegistry.setComposition(KeyboardComposition(mainLayoutID: "kana12"), for: kagiroiKey.rawValue)
check(
    InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [legacyKagiroi], descriptors: schemes, in: legacyPairedRegistry),
    "older record with nil board paired to kana12 shows kana flick-only")

// User copy of the kana12 board: both explicit board ID and older nil-board pairing.
var copyRegistry = try LayoutRegistry()
let userKanaCopy = try copyRegistry.copy(BuiltinLayouts.kana12, name: "My Kana")
let copiedBoardKeyboard = PublishedKeyboard(schemaID: "kagiroi", layout: .qwerty26, board: userKanaCopy.id)
check(
    InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [copiedBoardKeyboard], descriptors: schemes, in: copyRegistry),
    "user copy of kana12 with explicit board ID shows kana flick-only")

try copyRegistry.setComposition(KeyboardComposition(mainLayoutID: userKanaCopy.id), for: kagiroiKey.rawValue)
check(
    InputOptionsVisibility.showsKanaFlickOnly(
        isCustomized: false, keyboards: [legacyKagiroi], descriptors: schemes, in: copyRegistry),
    "older record with nil board paired to user copy of kana12 shows kana flick-only")

// MARK: - Shuangpin hints visibility (known Shuangpin, known non-Shuangpin, unknown custom scheme)

check(
    InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["songyan_flypy"], descriptors: schemes),
    "known Shuangpin schema shows Shuangpin hints")
check(
    InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["double_pinyin_mspy"], descriptors: schemes),
    "RIME double_pinyin schema shows Shuangpin hints")
check(
    !InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["songyan_pinyin", "songyan_jyutping"], descriptors: schemes),
    "recognised quanpin and jyutping schemas hide Shuangpin hints")
check(
    !InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["kagiroi", "bopomofo_tw", "cangjie5", "jyut6ping3", "rime_ice"],
        descriptors: schemes),
    "recognised non-Shuangpin families and full-pinyin schemas hide Shuangpin hints")
check(
    InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["my_custom_sp"], descriptors: schemes),
    "unrecognised custom-named schema keeps Shuangpin hints visible")
check(
    InputOptionsVisibility.showsShuangpinHints(
        isEnabled: false, schemaIDs: ["songyan_pinyin", "my_custom_sp"], descriptors: schemes),
    "mix of known non-Shuangpin and unrecognised schema keeps Shuangpin hints visible")
check(
    InputOptionsVisibility.showsShuangpinHints(
        isEnabled: true, schemaIDs: ["songyan_pinyin"], descriptors: schemes),
    "enabled Shuangpin hints stays visible on known non-Shuangpin schema")

// MARK: - Reading placement visibility

check(
    InputOptionsVisibility.showsReadingPlacement(
        storedValue: ReadingPlacement.row.rawValue,
        keyboards: [PublishedKeyboard(schemaID: "songyan_pinyin", layout: .merged14)]),
    "14-key layout shows reading placement")
check(
    InputOptionsVisibility.showsReadingPlacement(
        storedValue: ReadingPlacement.row.rawValue,
        keyboards: [PublishedKeyboard(schemaID: "songyan_pinyin", layout: .merged18)]),
    "18-key layout shows reading placement")
check(
    !InputOptionsVisibility.showsReadingPlacement(
        storedValue: ReadingPlacement.row.rawValue,
        keyboards: [pinyin26]),
    "26-key layout hides reading placement at default value")
check(
    InputOptionsVisibility.showsReadingPlacement(
        storedValue: ReadingPlacement.candidateBar.rawValue,
        keyboards: [pinyin26]),
    "customized reading placement stays visible on 26-key layout")

if failures > 0 {
    fputs("\(failures) visibility check(s) failed\n", stderr)
    exit(1)
}
