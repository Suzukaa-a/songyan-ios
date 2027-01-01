"""Typed route-switch error classification, recovery mapping, and skin-styled details contract."""
import json
import sys
import unittest

from swift_probe import ROOT, recipe_store_source, run_swift, section

EXTENSION = ROOT / "Apps/KeyboardExtension"
PANEL = EXTENSION / "ExtensionKeyboardPanel.swift"
ROUTE = EXTENSION / "KeyboardViewController+Route.swift"
CATALOG = ROOT / "Resources/Localizable.xcstrings"

SWIFT_CHECKS = r'''
import Foundation

var failures: [String] = []

func check(_ condition: Bool, _ name: String, _ detail: String = "") {
    if condition {
        print("PASS \(name)")
    } else {
        failures.append(name + (detail.isEmpty ? "" : ": " + detail))
        print("FAIL \(name) \(detail)")
    }
}

let runtimeRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

// 1. Full Access required: preserves message, maps to .openHostApp, never save-retry.
do {
    let message = String(localized: "保存切换需要开启「允许完全访问」；已保留上次的选择")
    let error = KeyboardRecipeStore.StoreError(kind: .fullAccessRequired, message: message)
    for operation in [
        ExtensionRouteSwitchOperation.selectBuiltin,
        ExtensionRouteSwitchOperation.selectRecipe,
        ExtensionRouteSwitchOperation.selectOtherPackage,
    ] {
        let result = ExtensionRouteSwitchFailure.classify(error, for: operation)
        check(result.category == .fullAccessRequired, "fullAccess.category.\(operation)")
        check(result.message == message, "fullAccess.message.\(operation)", result.message)
        check(result.recovery == .openHostApp, "fullAccess.recovery.\(operation)", "\(result.recovery)")
        check(result.recovery != .saveBuiltin && result.recovery != .applyRecipe, "fullAccess.notSaveRetry.\(operation)")
    }
}

// 2. Host-app reactivation required (missing kept package): preserves message, maps to .openHostApp.
do {
    let message = String(localized: "找不到这个输入方案的已保存版本，请在「松烟」App 中重新使用它")
    let error = KeyboardRecipeStore.StoreError(kind: .hostAppReactivationRequired, message: message)
    let result = ExtensionRouteSwitchFailure.classify(error, for: .selectOtherPackage)
    check(result.category == .hostAppReactivationRequired, "missingKept.category")
    check(result.message == message, "missingKept.message", result.message)
    check(result.recovery == .openHostApp, "missingKept.recovery", "\(result.recovery)")
    check(result.recovery.title == UserTerminology.openHostApp, "missingKept.recoveryTitle", result.recovery.title)
}

// 3. Stale configuration: preserves message, maps to .reloadConfiguration.
do {
    let message = String(localized: "输入方案配置版本已更新，请刷新后重试")
    let error = KeyboardRecipeStore.StoreError(kind: .staleConfiguration, message: message)
    for operation in [
        ExtensionRouteSwitchOperation.selectBuiltin,
        ExtensionRouteSwitchOperation.selectRecipe,
        ExtensionRouteSwitchOperation.selectOtherPackage,
    ] {
        let result = ExtensionRouteSwitchFailure.classify(error, for: operation)
        check(result.category == .staleConfiguration, "stale.category.\(operation)")
        check(result.message == message, "stale.message.\(operation)", result.message)
        check(result.recovery == .reloadConfiguration, "stale.recovery.\(operation)", "\(result.recovery)")
    }
}

// 4. Unknown / transient error: never leaks raw path or error code, maps to operation's transient recovery.
do {
    let rawError = NSError(
        domain: NSCocoaErrorDomain,
        code: 512,
        userInfo: [NSLocalizedDescriptionKey: "Failed to write /var/mobile/Containers/Shared/active.json (errno 13)"]
    )
    let builtinResult = ExtensionRouteSwitchFailure.classify(rawError, for: .selectBuiltin)
    check(builtinResult.category == .transientSaveFailure, "unknown.builtin.category")
    check(builtinResult.recovery == .saveBuiltin, "unknown.builtin.recovery", "\(builtinResult.recovery)")
    check(!builtinResult.message.contains("/var/mobile"), "unknown.builtin.noPathLeak", builtinResult.message)
    check(!builtinResult.message.contains("512"), "unknown.builtin.noCodeLeak", builtinResult.message)

    let recipeResult = ExtensionRouteSwitchFailure.classify(rawError, for: .selectRecipe)
    check(recipeResult.category == .transientSaveFailure, "unknown.recipe.category")
    check(recipeResult.recovery == .applyRecipe, "unknown.recipe.recovery", "\(recipeResult.recovery)")

    let otherResult = ExtensionRouteSwitchFailure.classify(rawError, for: .selectOtherPackage)
    check(otherResult.category == .transientSaveFailure, "unknown.other.category")
    check(otherResult.recovery == .reloadConfiguration, "unknown.other.recovery", "\(otherResult.recovery)")
}

// 5. General StoreError with internal terminology falls back to safe localized message.
do {
    let leaky = KeyboardRecipeStore.StoreError(message: "recipe generation mismatch in schema")
    let result = ExtensionRouteSwitchFailure.classify(leaky, for: .selectBuiltin)
    check(result.category == .transientSaveFailure, "leaky.category")
    check(result.message == ExtensionRouteSwitchOperation.selectBuiltin.fallbackMessage, "leaky.fallback", result.message)
    check(result.recovery == .saveBuiltin, "leaky.recovery")
}

// 6. Real KeyboardRecipeStore.setEnabled errors classify accurately.
do {
    let storeRoot = runtimeRoot.appendingPathComponent("store-setEnabled", isDirectory: true)
    try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)

    // 6a. Enabling without an existing publication requires host-app reactivation.
    do {
        try KeyboardRecipeStore.setEnabled(true, rootURL: storeRoot)
        check(false, "store.setEnabled.noPublication.threw")
    } catch {
        let result = ExtensionRouteSwitchFailure.classify(error, for: .selectRecipe)
        check(result.category == .hostAppReactivationRequired, "store.setEnabled.noPublication.category")
        check(result.recovery == .openHostApp, "store.setEnabled.noPublication.recovery", "\(result.recovery)")
    }

    // 6b. Stale expectedGeneration classifies as staleConfiguration -> reloadConfiguration.
    do {
        try KeyboardRecipeStore.setEnabled(false, rootURL: storeRoot, expectedGeneration: "stale-gen")
        check(false, "store.setEnabled.stale.threw")
    } catch {
        let result = ExtensionRouteSwitchFailure.classify(error, for: .selectBuiltin)
        check(result.category == .staleConfiguration, "store.setEnabled.stale.category")
        check(result.recovery == .reloadConfiguration, "store.setEnabled.stale.recovery", "\(result.recovery)")
    }
}

// 7. Real KeyboardRecipeStore.keptPackageActivation missing kept generation classifies as hostAppReactivationRequired.
do {
    let storeRoot = runtimeRoot.appendingPathComponent("store-kept", isDirectory: true)
    try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
    let current = KeyboardRecipeStore.Activation(
        generation: "gen-a",
        revision: "1",
        recipeEnabled: true,
        publishedAt: Date(timeIntervalSince1970: 0),
        resourceKind: .userScheme,
        packageID: "pkg-a",
        schemas: [KeyboardSchemaDescriptor(id: "pinyin", name: "拼音")],
        selectedSchemaID: "pinyin",
        selectedLayout: .qwerty26,
        publishedKeyboards: [PublishedKeyboard(schemaID: "pinyin", layout: .qwerty26)],
        keyboardsBySource: ["scheme:pkg-b": [PublishedKeyboard(schemaID: "wubi", layout: .qwerty26)]],
        keptGenerations: nil
    )
    do {
        _ = try KeyboardRecipeStore.keptPackageActivation(
            from: current,
            rosterKey: "scheme:pkg-b",
            keyboard: PublishedKeyboard(schemaID: "wubi", layout: .qwerty26),
            root: storeRoot
        )
        check(false, "store.keptPackage.missing.threw")
    } catch {
        let result = ExtensionRouteSwitchFailure.classify(error, for: .selectOtherPackage)
        check(result.category == .hostAppReactivationRequired, "store.keptPackage.missing.category")
        check(result.recovery == .openHostApp, "store.keptPackage.missing.recovery", "\(result.recovery)")
    }
}

if !failures.isEmpty {
    fputs("Route error recovery probe failed:\n" + failures.joined(separator: "\n") + "\n", stderr)
    exit(1)
}
'''


class RouteErrorRecoveryContractTests(unittest.TestCase):
    def test_route_details_uses_skin_tokens_and_tools_components(self):
        panel_source = PANEL.read_text(encoding="utf-8")
        details_section = panel_source[panel_source.index("private var routeDetails:"):]
        self.assertNotIn("Color(uiColor: .secondarySystemBackground)", details_section)
        for token in (
            "KeyboardToolsTitleBar",
            "KeyboardToolsTitle",
            "KeyboardToolsDismissButton",
            "KeyboardToolsSection",
            "KeyboardToolsCard",
            "KeyboardToolsRow",
            'appearance.color("panel")',
            'appearance.text(on: "key")',
            "minHeight: 44",
            ".accessibilityAction(.escape)",
            "HostAppLink.settingsURL",
            "openHostApp(url)",
        ):
            self.assertIn(token, details_section, f"missing {token} in routeDetails")
        self.assertIn(".environment(\\.keyboardAppearance, activeAppearance)", panel_source)

    def test_route_controller_uses_typed_classification_and_clears_stale_error_on_reload(self):
        route_source = ROUTE.read_text(encoding="utf-8")
        self.assertEqual(route_source.count("ExtensionRouteSwitchFailure.classify("), 2)
        self.assertIn("kind: .fullAccessRequired", route_source)
        self.assertIn("kind: .hostAppReactivationRequired", route_source)
        self.assertIn("case .openHostApp:", route_source)
        reload_section = section(route_source, "case .reloadConfiguration:", "case .openHostApp:")
        self.assertIn("route.selectionError = nil", reload_section)
        self.assertIn("route.recovery = nil", reload_section)

    def test_localized_strings_exist_in_string_catalog(self):
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))["strings"]
        required_keys = [
            "保存切换需要开启「允许完全访问」；已保留上次的选择",
            "找不到这个输入方案的已保存版本，请在「松烟」App 中重新使用它",
            "输入方案配置版本已更新，请刷新后重试",
            "无法确认方案保存结果，请重新读取后重试。",
            "无法切换输入方案，请稍后重试。",
            "没能打开，请回到主屏幕，轻点「松烟」。",
            "状态详情",
            "操作",
            "完成",
            "返回键盘",
            "重新载入设置",
            "重新保存选择",
            "重新使用输入方案",
            "重新载入布局",
            "一切正常，可以返回键盘继续输入。",
        ]
        for key in required_keys:
            self.assertIn(key, catalog, f"missing localization key: {key}")
            localizations = catalog[key].get("localizations", {})
            for locale in ("zh-Hans", "zh-Hant", "ja", "en"):
                self.assertIn(locale, localizations, f"missing {locale} translation for {key}")


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class RouteErrorRecoverySwiftTests(unittest.TestCase):
    def test_error_classification_message_propagation_and_recovery_mapping(self):
        panel_source = PANEL.read_text(encoding="utf-8")
        recovery_enum = section(
            panel_source,
            "    enum Recovery: Equatable, Sendable {",
            "    @Published var message =",
        )
        classifier = section(
            panel_source,
            "// MARK: - Route switch failure classification",
            "// MARK: - Extension panel",
        )
        module = (
            recipe_store_source()
            + "\nenum ExtensionRouteStatus {\n"
            + recovery_enum
            + "}\n"
            + classifier
        )
        print(run_swift(module, SWIFT_CHECKS, prefix="route-error-recovery"), end="")


if __name__ == "__main__":
    unittest.main()
