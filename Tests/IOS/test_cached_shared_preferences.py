"""Exercise the production cached shared preferences without installing either iOS app."""
import sys
import unittest

from swift_probe import ROOT, run_swift, section


def assemble_program():
    appearance = (ROOT / "Apps/SharedKeyboard/KeyboardAppearance.swift").read_text(encoding="utf-8")
    helper = section(
        appearance,
        "private final class CachedSharedPreference<Value: Sendable>: Sendable {",
        "/// The candidate text scale.",
    )
    text_size = section(appearance, "public enum CandidateTextSizePreferences {", "\n}\n") + "\n}"
    booleans = section(
        appearance,
        "public enum CandidateCommentPreferences {",
        "/// Where a keyboard starts splitting",
    )
    paths = (ROOT / "Apps/SharedKeyboard/RimePaths.swift").read_text(encoding="utf-8")
    overlay = (
        "public enum SharedPreferences {"
        + paths.split("public enum SharedPreferences {", 1)[1].split("\n}\n", 1)[0]
        + "\n}"
    )
    return (
        r'''
import CandidateKit
import Foundation
import os
enum KeyboardRecipeStore {
    static let groupID = "app.songyan.cached-pref-test." + UUID().uuidString
    static func sharedDefaults() -> UserDefaults? { UserDefaults(suiteName: groupID) }
    nonisolated(unsafe) static var canWriteSharedContainer = true
}
'''
        + overlay
        + "\n"
        + helper
        + "\n"
        + text_size
        + "\n"
        + booleans
        + r'''
let domain = KeyboardRecipeStore.groupID
let store = UserDefaults(suiteName: domain)!
defer { store.removePersistentDomain(forName: domain) }

// Defaults and read(from:) fallbacks when unset or wrong-typed.
precondition(CandidateTextSizePreferences.current == .standard)
precondition(CandidateCommentPreferences.read(from: store) == true)
precondition(CollapsedCandidateCommentPreferences.read(from: store) == true)
precondition(KeyGapScalingPreferences.read(from: store) == true)
precondition(SkinBackgroundPreferences.read(from: store) == false)
precondition(CandidateCommentPreferences.current == true)
precondition(CollapsedCandidateCommentPreferences.current == true)
precondition(KeyGapScalingPreferences.current == true)
precondition(SkinBackgroundPreferences.current == false)

store.set("not-a-bool", forKey: CandidateCommentPreferences.key)
store.set("not-a-bool", forKey: SkinBackgroundPreferences.key)
precondition(CandidateCommentPreferences.read(from: store) == true)
precondition(SkinBackgroundPreferences.read(from: store) == false)
store.removeObject(forKey: CandidateCommentPreferences.key)
store.removeObject(forKey: SkinBackgroundPreferences.key)

// Lazy cache: external UserDefaults writes are invisible until refresh().
store.set(CandidateTextSize.large.rawValue, forKey: CandidateTextSizePreferences.key)
store.set(false, forKey: CandidateCommentPreferences.key)
store.set(false, forKey: CollapsedCandidateCommentPreferences.key)
store.set(false, forKey: KeyGapScalingPreferences.key)
store.set(true, forKey: SkinBackgroundPreferences.key)

precondition(CandidateTextSizePreferences.current == .standard)
precondition(CandidateCommentPreferences.current == true)
precondition(CollapsedCandidateCommentPreferences.current == true)
precondition(KeyGapScalingPreferences.current == true)
precondition(SkinBackgroundPreferences.current == false)

// Refreshing one preference updates only its own cache.
CandidateTextSizePreferences.refresh()
precondition(CandidateTextSizePreferences.current == .large)
precondition(CandidateCommentPreferences.current == true)
precondition(SkinBackgroundPreferences.current == false)

CandidateCommentPreferences.refresh()
CollapsedCandidateCommentPreferences.refresh()
KeyGapScalingPreferences.refresh()
SkinBackgroundPreferences.refresh()
precondition(CandidateCommentPreferences.current == false)
precondition(CollapsedCandidateCommentPreferences.current == false)
precondition(KeyGapScalingPreferences.current == false)
precondition(SkinBackgroundPreferences.current == true)

// Unknown CandidateTextSize raw values resolve to .standard on refresh.
store.set("unknown_scale", forKey: CandidateTextSizePreferences.key)
CandidateTextSizePreferences.refresh()
precondition(CandidateTextSizePreferences.current == .standard)

// Write-through updates both the in-process cache and UserDefaults.
CandidateTextSizePreferences.current = .extraLarge
CandidateCommentPreferences.current = true
SkinBackgroundPreferences.current = false
precondition(CandidateTextSizePreferences.current == .extraLarge)
precondition(UserDefaults(suiteName: domain)!.string(forKey: CandidateTextSizePreferences.key) == "extra_large")
precondition(CandidateCommentPreferences.current == true)
precondition(UserDefaults(suiteName: domain)!.object(forKey: CandidateCommentPreferences.key) as? Bool == true)
precondition(SkinBackgroundPreferences.current == false)
precondition(UserDefaults(suiteName: domain)!.object(forKey: SkinBackgroundPreferences.key) as? Bool == false)

// Session fallback (keyboard extension without Full Access): writes stay in-process and do not
// mutate UserDefaults, and refresh() reads the session overlay value.
KeyboardRecipeStore.canWriteSharedContainer = false
CandidateTextSizePreferences.current = .small
CandidateCommentPreferences.current = false
SkinBackgroundPreferences.current = true

precondition(CandidateTextSizePreferences.current == .small)
precondition(UserDefaults(suiteName: domain)!.string(forKey: CandidateTextSizePreferences.key) == "extra_large")
precondition(CandidateCommentPreferences.current == false)
precondition(UserDefaults(suiteName: domain)!.object(forKey: CandidateCommentPreferences.key) as? Bool == true)
precondition(SkinBackgroundPreferences.current == true)
precondition(UserDefaults(suiteName: domain)!.object(forKey: SkinBackgroundPreferences.key) as? Bool == false)

CandidateTextSizePreferences.refresh()
CandidateCommentPreferences.refresh()
SkinBackgroundPreferences.refresh()
precondition(CandidateTextSizePreferences.current == .small)
precondition(CandidateCommentPreferences.current == false)
precondition(SkinBackgroundPreferences.current == true)

// Restoring write access clears the session overlay on write-through.
KeyboardRecipeStore.canWriteSharedContainer = true
CandidateTextSizePreferences.current = .large
CandidateCommentPreferences.current = true
precondition(UserDefaults(suiteName: domain)!.string(forKey: CandidateTextSizePreferences.key) == "large")
precondition(UserDefaults(suiteName: domain)!.object(forKey: CandidateCommentPreferences.key) as? Bool == true)

print("cached shared preference checks passed")
'''
    )


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class CachedSharedPreferencesTests(unittest.TestCase):
    def test_lazy_read_write_through_session_fallback_and_refresh(self):
        print(
            run_swift(
                "",
                assemble_program(),
                prefix="cached-shared-preferences",
                dependencies=("KeyboardCore", "LayoutKit", "CandidateKit"),
            ),
            end="",
        )


if __name__ == "__main__":
    unittest.main()
