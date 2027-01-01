"""Route switch StoreError message propagation and needsHostApp recovery tests."""
import sys
import unittest

from swift_probe import ROOT, recipe_store_source, run_swift

ROUTE = ROOT / "Apps/KeyboardExtension/KeyboardViewController+Route.swift"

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
try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)

// 1. StoreError requiring the host app preserves its message and sets needsHostApp.
do {
    try KeyboardRecipeStore.setEnabled(true, rootURL: runtimeRoot)
    check(false, "needsHostApp.threw")
} catch let error as KeyboardRecipeStore.StoreError {
    check(error.needsHostApp, "needsHostApp.flag")
    check(!error.message.isEmpty, "needsHostApp.message", error.message)
} catch {
    check(false, "needsHostApp.isStoreError", "\(error)")
}

// 2. StoreError not requiring the host app (stale generation) leaves needsHostApp false.
do {
    try KeyboardRecipeStore.setEnabled(false, rootURL: runtimeRoot, expectedGeneration: "stale-gen")
    check(false, "stale.threw")
} catch let error as KeyboardRecipeStore.StoreError {
    check(!error.needsHostApp, "stale.notNeedsHostApp")
    check(!error.message.isEmpty, "stale.message", error.message)
} catch {
    check(false, "stale.isStoreError", "\(error)")
}

if !failures.isEmpty {
    fputs("Route error recovery probe failed:\n" + failures.joined(separator: "\n") + "\n", stderr)
    exit(1)
}
'''


class RouteErrorRecoveryTests(unittest.TestCase):
    def test_route_catch_blocks_use_store_error_message_and_needs_host_app(self):
        source = ROUTE.read_text(encoding="utf-8")
        self.assertEqual(source.count("storeError?.needsHostApp == true ? .openHostApp"), 2)
        self.assertIn('storeError?.message ?? String(localized: "无法确认方案保存结果，请重新读取后重试。")', source)
        self.assertIn('storeError?.message ?? String(localized: "无法切换输入方案，请稍后重试。")', source)

    @unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
    def test_store_error_needs_host_app_flag(self):
        print(run_swift(recipe_store_source(), SWIFT_CHECKS, prefix="route-error-recovery"), end="")


if __name__ == "__main__":
    unittest.main()
