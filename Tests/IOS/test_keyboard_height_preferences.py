"""Exercise the production keyboard height preferences with and without shared-container write access."""
import sys
import unittest

from swift_probe import ROOT, run_swift, section


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class KeyboardHeightPreferencesTests(unittest.TestCase):
    def test_persistence_with_and_without_shared_container_writes(self):
        appearance = (ROOT / "Apps/SharedKeyboard/KeyboardAppearance.swift").read_text(encoding="utf-8")
        preference = section(appearance, "public enum KeyboardHeightPreferences {", "\n}\n") + "\n}"
        paths = (ROOT / "Apps/SharedKeyboard/RimePaths.swift").read_text(encoding="utf-8")
        overlay = section(paths, "public enum SharedPreferences {", "\n}\n") + "\n}"
        geometry = (ROOT / "Packages/CandidateKit/Sources/CandidateKit/KeyboardPanelGeometry.swift").read_text(
            encoding="utf-8"
        )
        preset = section(geometry, "public enum KeyboardHeightPreset:", "\n}\n") + "\n}"
        program = r'''
import Foundation
import os
enum KeyboardRecipeStore {
    static let groupID = "app.songyan.height-test." + UUID().uuidString
    static func sharedDefaults() -> UserDefaults? { UserDefaults(suiteName: groupID) }
    nonisolated(unsafe) static var canWriteSharedContainer = true
}
''' + preset + "\n" + overlay + "\n" + preference + r'''
let key = KeyboardHeightPreferences.presetKey
let domain = KeyboardRecipeStore.groupID
let store = UserDefaults(suiteName: domain)!
defer { store.removePersistentDomain(forName: domain) }

// Default state when nothing is stored.
precondition(KeyboardHeightPreferences.current == .standard)
precondition(KeyboardHeightPreferences.currentPercent == 100)

// With Full Access (canWriteSharedContainer == true): writes persist to the App Group store.
KeyboardHeightPreferences.setPercent(115)
precondition(KeyboardHeightPreferences.currentPercent == 115)
precondition(KeyboardHeightPreferences.current == .standard)
precondition(UserDefaults(suiteName: domain)?.string(forKey: key) == "115")

// HostApp @AppStorage / direct store writes remain compatible.
store.set("compact", forKey: key)
precondition(KeyboardHeightPreferences.current == .compact)
precondition(KeyboardHeightPreferences.currentPercent == 89)

KeyboardHeightPreferences.setPercent(100)
precondition(KeyboardHeightPreferences.current == .standard)
precondition(KeyboardHeightPreferences.currentPercent == 100)
precondition(UserDefaults(suiteName: domain)?.string(forKey: key) == "standard")

// Without Full Access (canWriteSharedContainer == false): writes stay in-process and survive reloads.
KeyboardRecipeStore.canWriteSharedContainer = false
KeyboardHeightPreferences.setPercent(115)
precondition(KeyboardHeightPreferences.currentPercent == 115)
precondition(KeyboardHeightPreferences.current == .standard)
precondition(UserDefaults(suiteName: domain)?.string(forKey: key) == "standard")
// Re-reading on subsequent presentations (onAppear / hostBindingTick) keeps the in-process value.
let reloadedPreset = KeyboardHeightPreferences.current
let reloadedPercent = KeyboardHeightPreferences.currentPercent
precondition(reloadedPreset == .standard)
precondition(reloadedPercent == 115)

// Resetting back to 100% without Full Access overrides a non-default store value in-process.
store.set("125", forKey: key)
KeyboardHeightPreferences.setPercent(100)
precondition(KeyboardHeightPreferences.currentPercent == 100)
precondition(KeyboardHeightPreferences.current == .standard)
precondition(UserDefaults(suiteName: domain)?.string(forKey: key) == "125")

// Re-enabling writes flushes to UserDefaults and clears the session override.
KeyboardRecipeStore.canWriteSharedContainer = true
KeyboardHeightPreferences.setPercent(108)
precondition(KeyboardHeightPreferences.currentPercent == 108)
precondition(UserDefaults(suiteName: domain)?.string(forKey: key) == "108")

print("height preference checks passed")
'''
        print(run_swift("", program, prefix="height-preferences"), end="")


if __name__ == "__main__":
    unittest.main()
