"""Songyan Pinyin immediate debounced auto-save & exit flush tests.

Verifies the SwiftUI settings view contract on all platforms and compiles the
production debounce/flush/serialization/rollback/reset slice out of
`SongyanPinyinSettingsCenter.swift` on macOS to drive it with scripted saves.
"""
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory, section

CENTER = "Apps/HostApp/SongyanPinyinSettingsCenter.swift"
VIEW = "Apps/HostApp/SongyanPinyinSettingsView.swift"


def extract_center_sections(text):
    state_helpers = section(text, "    var hasUnsavedChanges: Bool {", "\n    func load() async {")
    tier_apply = section(
        text,
        "    private func applyPerformanceTier(",
        "\n    // MARK: - Immediate non-tier setters & debounced auto-save",
    )
    debounced_save = section(
        text,
        "    // MARK: - Immediate non-tier setters & debounced auto-save",
        "\n    // MARK: - Labels",
    )
    return state_helpers, tier_apply, debounced_save


class SongyanPinyinSettingsContractTests(unittest.TestCase):
    def test_view_removes_manual_save_and_back_button_override(self):
        view_text = (ROOT / VIEW).read_text(encoding="utf-8")
        self.assertNotIn("navigationBarBackButtonHidden", view_text)
        self.assertNotIn("showingUnsavedAlert", view_text)
        self.assertNotIn('Button(String(localized: "保存"))', view_text)
        self.assertNotIn("resetDraftToDefaults", view_text)
        self.assertIn("showingResetConfirm", view_text)
        self.assertIn("center.resetToDefaults()", view_text)
        self.assertIn("center.canRetrySave", view_text)
        self.assertIn("center.retryLastSave()", view_text)
        for setter in (
            "center.setScriptMode(",
            "center.setTaiwanPhrases(",
            "center.setFullShape(",
            "center.setEnglishMixed(",
            "center.setEmojiEnabled(",
            "center.setCantoneseLexicon(",
            "center.setPunctuationMode(",
            "center.setPairedPunctuationStyle(",
            "center.setQuickDateTime(",
        ):
            self.assertIn(setter, view_text)

    def test_center_exposes_debounce_and_detached_exit_flush(self):
        center_text = (ROOT / CENTER).read_text(encoding="utf-8")
        self.assertIn("defaultDebounceNanoseconds: UInt64 = 600_000_000", center_text)
        self.assertIn("Task.detached(priority: .userInitiated)", center_text)
        state_helpers, tier_apply, debounced_save = extract_center_sections(center_text)
        self.assertIn("var hasUnsavedChanges: Bool", state_helpers)
        self.assertIn("performApplyPerformanceTier", tier_apply)
        self.assertIn("func stopOngoingTasks()", debounced_save)
        self.assertIn("func retryLastSave() async", debounced_save)
        self.assertIn("func resetToDefaults() async", debounced_save)


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class SongyanPinyinSettingsSaveDirectTests(unittest.TestCase):
    def test_debounced_save_coalescing_exit_flush_serialization_and_rollback(self):
        text = (ROOT / CENTER).read_text(encoding="utf-8")
        state_helpers, tier_apply, debounced_save = extract_center_sections(text)
        harness = SOURCE
        for marker, block in (
            ("// STATE_HELPERS", state_helpers),
            ("// TIER_APPLY", tier_apply),
            ("// DEBOUNCED_SAVE", debounced_save),
        ):
            if "func " not in block and "var " not in block:
                raise AssertionError("production block not found: " + marker)
            harness = harness.replace(marker, block)
        with scratch_directory("songyan-pinyin-settings-save") as directory:
            generated = directory / "SongyanPinyinSettingsSaveProbe.swift"
            generated.write_text(harness, encoding="utf-8")
            binary = compile_swift(
                directory,
                [generated, ROOT / "Packages/PackageManager/Sources/PackageManager/SongyanPinyinSettings.swift"],
                library=True,
            )
            print(run([str(binary)]), end="")


SOURCE = r'''
import Combine
import Foundation

// MARK: - Test doubles for production SongyanPinyinSettingsCenter slices

enum HostLog { static func append(_ line: String) {} }

struct RecipeFileResource: Sendable {}

enum UserKeyboardPublicationError: Error, LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        }
    }
}

enum RimePaths {
    static func neuralModelsDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("songyan-probe-lm", isDirectory: true)
    }
}

enum SongyanLMRuntime {
    struct Settings: Sendable {
        var activeModel: String? = nil
        var predictionEnabled: Bool = true
    }
    struct PruneResult: Sendable {}
    static func loadSettings(in dir: URL) -> Settings { Settings() }
    static func saveSettings(_ settings: Settings, in dir: URL) throws {}
}

struct PublishedKeyboard: Equatable, Sendable { let id: String }

struct SourcePublishedKeyboardProvider: Sendable {
    enum Source: Sendable { case package(String) }
    struct Activation: Sendable { let packageID: String? }
    struct Snapshot: Sendable {
        let activation: Activation?
        let roster: [PublishedKeyboard]
        let sourceKey: String
    }
    let source: Source
    func snapshot() async throws -> Snapshot {
        Snapshot(activation: nil, roster: [], sourceKey: "")
    }
}

@MainActor
final class SchemeImportCenter {
    static let shared = SchemeImportCenter()

    struct InstalledPackage {
        struct Schema { let id: String }
        let id: String
        let schemas: [Schema]
    }
    struct ManagedPatchResult {
        let installed: String?
    }

    var installedPackages: [InstalledPackage] = []
    var error: String? = nil
    var failNextApply = false
    var applyDelayNanoseconds: UInt64 = 0
    var activeCalls = 0
    var maxConcurrentCalls = 0
    var appliedSettings: [SongyanPinyinSettings] = []
    var applyGate: CheckedContinuation<Void, Never>?
    var gateNextApply = false

    func reset() {
        installedPackages = []
        error = nil
        failNextApply = false
        applyDelayNanoseconds = 0
        activeCalls = 0
        maxConcurrentCalls = 0
        appliedSettings = []
        applyGate = nil
        gateNextApply = false
    }

    func openApplyGate() {
        let gate = applyGate
        applyGate = nil
        gate?.resume()
    }

    func restoreGrammarDefaults(packageID: String) async -> Bool { true }
    func refresh() async {}

    func applySongyanPinyinSettings(
        packageID: String,
        settings: SongyanPinyinSettings,
        grammarFileResource: RecipeFileResource? = nil,
        removedResourcePaths: Set<String> = [],
        syncNeuralWiring: Bool = false,
        predictionEnabled: Bool = true
    ) async throws -> ManagedPatchResult {
        activeCalls += 1
        maxConcurrentCalls = max(maxConcurrentCalls, activeCalls)
        defer { activeCalls -= 1 }

        if gateNextApply {
            gateNextApply = false
            await withCheckedContinuation { continuation in
                applyGate = continuation
            }
        } else if applyDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: applyDelayNanoseconds)
        }

        if failNextApply {
            failNextApply = false
            throw UserKeyboardPublicationError.unavailable("disk full")
        }
        appliedSettings.append(settings)
        return ManagedPatchResult(installed: "ok")
    }

    func performReplaceKeyboards(
        packageID: String,
        requested: [PublishedKeyboard],
        viewedActivation: SourcePublishedKeyboardProvider.Activation?,
        viewedRoster: [PublishedKeyboard],
        viewedSourceKey: String
    ) async throws -> Bool { true }
}

@MainActor
final class SongyanPinyinSettingsCenter: ObservableObject {
    static let defaultDebounceNanoseconds: UInt64 = 600_000_000

    @Published private(set) var loading = false
    @Published private(set) var available = true
    @Published private(set) var saving = false
    @Published private(set) var saved: SongyanPinyinSettings = .default
    @Published var draft: SongyanPinyinSettings = .default
    @Published var displayedPerformanceTier: SongyanPinyinSettings.PerformanceTier = .off
    @Published private(set) var checkingTierFiles = false
    @Published private(set) var downloadingTier: SongyanPinyinSettings.PerformanceTier?
    @Published private(set) var applyingTier = false
    @Published private(set) var clearingModels = false
    @Published private(set) var userOwned: Set<SongyanPinyinSettings.FeatureGroup> = []
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?
    @Published private(set) var canRetrySave = false

    let packageID: String
    private let debounceNanoseconds: UInt64
    private var tierTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingOperation: Task<Void, Never>?
    private var lastFailedSettings: SongyanPinyinSettings?

    init(packageID: String, debounceNanoseconds: UInt64 = defaultDebounceNanoseconds) {
        self.packageID = packageID
        self.debounceNanoseconds = debounceNanoseconds
    }

    var tierBusy: Bool {
        checkingTierFiles || downloadingTier != nil || applyingTier || clearingModels
    }

    func seed(saved: SongyanPinyinSettings) {
        self.saved = saved
        self.draft = saved
        self.displayedPerformanceTier = saved.performanceTier
    }

    func triggerTierApplyForTest(_ tier: SongyanPinyinSettings.PerformanceTier) async {
        await applyPerformanceTier(tier, stagedGrammarResource: nil)
    }

    func refreshManagedModelStorage() async {}

    private struct Snapshot { let userOwned: Set<SongyanPinyinSettings.FeatureGroup> }
    private static func readSnapshot(packageID: String, schemaIDs: [String]) async -> Snapshot {
        Snapshot(userOwned: [])
    }

    private nonisolated static func syncNeuralSettings(
        for tier: SongyanPinyinSettings.PerformanceTier,
        in dir: URL
    ) throws -> SongyanLMRuntime.Settings {
        SongyanLMRuntime.Settings()
    }

    @discardableResult
    private nonisolated static func pruneSupersededManagedModels(
        for tier: SongyanPinyinSettings.PerformanceTier,
        in dir: URL
    ) throws -> SongyanLMRuntime.PruneResult {
        SongyanLMRuntime.PruneResult()
    }

    static func tierTitle(_ tier: SongyanPinyinSettings.PerformanceTier) -> String {
        switch tier {
        case .off: return "关闭"
        case .light: return "轻量"
        case .balance: return "均衡"
        }
    }

// STATE_HELPERS

// TIER_APPLY

// DEBOUNCED_SAVE
}

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected {
        fputs("FAIL: \(message) — expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct ProbeMain {
    @MainActor
    static func main() async {
        let imports = SchemeImportCenter.shared

        // 1. Debounce coalescing: 3 consecutive edits within debounce window -> 1 save
        imports.reset()
        let center1 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 80_000_000)
        center1.setEmojiEnabled(true)
        try? await Task.sleep(nanoseconds: 20_000_000)
        center1.setFullShape(true)
        try? await Task.sleep(nanoseconds: 20_000_000)
        center1.setScriptMode(.traditional)
        assertTrue(center1.draft.emojiEnabled && center1.draft.fullShape && center1.draft.scriptMode == .traditional,
                   "optimistic UI updates immediately")
        assertEqual(imports.appliedSettings.count, 0, "no save before debounce window elapses")
        try? await Task.sleep(nanoseconds: 140_000_000)
        assertEqual(imports.appliedSettings.count, 1, "3 edits coalesced into 1 save")
        assertTrue(imports.appliedSettings[0].emojiEnabled, "coalesced save includes emojiEnabled")
        assertTrue(imports.appliedSettings[0].fullShape, "coalesced save includes fullShape")
        assertEqual(imports.appliedSettings[0].scriptMode, .traditional, "coalesced save includes scriptMode")
        assertEqual(center1.saved, center1.draft, "saved matches draft after save")

        // 2. Revert within debounce window -> 0 saves
        imports.reset()
        let center2 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 60_000_000)
        center2.setEmojiEnabled(true)
        try? await Task.sleep(nanoseconds: 20_000_000)
        center2.setEmojiEnabled(false)
        try? await Task.sleep(nanoseconds: 120_000_000)
        assertEqual(imports.appliedSettings.count, 0, "reverted edit does not save")

        // 3. Exit flush via stopOngoingTasks() persists pending edit via Task.detached
        imports.reset()
        do {
            let center3 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 500_000_000)
            center3.setQuickDateTime(false)
            assertEqual(imports.appliedSettings.count, 0, "edit still pending before exit")
            center3.stopOngoingTasks()
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        assertEqual(imports.appliedSettings.count, 1, "exit flush persisted pending edit after center release")
        assertEqual(imports.appliedSettings[0].quickDateTime, false, "exit flush wrote updated quickDateTime")

        // 4. Failure rollback + retryLastSave()
        imports.reset()
        imports.failNextApply = true
        let center4 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 40_000_000)
        center4.setEmojiEnabled(true)
        try? await Task.sleep(nanoseconds: 120_000_000)
        assertEqual(center4.draft.emojiEnabled, false, "draft rolled back to saved on failure")
        assertEqual(center4.saved.emojiEnabled, false, "saved unchanged on failure")
        assertTrue(center4.canRetrySave, "canRetrySave enabled on failure")
        assertTrue(center4.failure != nil, "failure banner set on failure")
        await center4.retryLastSave()
        assertEqual(imports.appliedSettings.count, 1, "retry persisted failed settings")
        assertEqual(center4.saved.emojiEnabled, true, "saved updated after retry")
        assertEqual(center4.draft.emojiEnabled, true, "draft updated after retry")
        assertEqual(center4.canRetrySave, false, "canRetrySave cleared after retry")

        // 5. Serialization: pending/in-flight debounced save never overlaps with tier switch
        imports.reset()
        imports.gateNextApply = true
        let center5 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 30_000_000)
        center5.setEmojiEnabled(true)
        try? await Task.sleep(nanoseconds: 80_000_000)
        assertEqual(imports.activeCalls, 1, "debounced save is in flight")
        let tierTask = Task {
            await center5.triggerTierApplyForTest(.light)
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        assertEqual(imports.activeCalls, 1, "tier switch waits for in-flight save")
        imports.openApplyGate()
        await tierTask.value
        assertEqual(imports.maxConcurrentCalls, 1, "never more than 1 concurrent deployment")
        assertEqual(imports.appliedSettings.count, 2, "save and tier switch both completed sequentially")
        assertEqual(center5.saved.emojiEnabled, true, "emojiEnabled preserved across tier switch")
        assertEqual(center5.saved.performanceTier, .light, "performanceTier updated")

        // 6. Immediate resetToDefaults() preserves performanceTier and neuralPrediction
        imports.reset()
        let center6 = SongyanPinyinSettingsCenter(packageID: "songyan-pinyin", debounceNanoseconds: 500_000_000)
        center6.seed(saved: SongyanPinyinSettings(
            scriptMode: .traditional,
            fullShape: true,
            emojiEnabled: true,
            performanceTier: .balance,
            neuralPrediction: false))
        await center6.resetToDefaults()
        assertEqual(imports.appliedSettings.count, 1, "resetToDefaults persisted immediately")
        assertEqual(center6.saved.scriptMode, .simplified, "scriptMode reset to default")
        assertEqual(center6.saved.fullShape, false, "fullShape reset to default")
        assertEqual(center6.saved.emojiEnabled, false, "emojiEnabled reset to default")
        assertEqual(center6.saved.performanceTier, .balance, "performanceTier preserved on reset")
        assertEqual(center6.saved.neuralPrediction, false, "neuralPrediction preserved on reset")

        print("PASS: SongyanPinyinSettingsSaveDirectTests")
    }
}
'''
