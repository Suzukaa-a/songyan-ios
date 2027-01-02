// Checks for KeyboardOptionsView's Full Access capability gating; the wrapper prepends
// the production preferences store and gating helpers extracted from KeyboardOptionsView.swift.

extension KeyboardFeedbackPreferences {
    /// Points the store at an isolated suite.
    static func injectDefaultsForTesting(_ store: UserDefaults) {
        defaultsOverride = store
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    precondition(actual == expected, message + " (expected \(expected), got \(actual))")
}

let domain = "test.keyboard.feedback.gating." + UUID().uuidString
let suite = UserDefaults(suiteName: domain)!
KeyboardFeedbackPreferences.injectDefaultsForTesting(suite)

// Establish known persisted baseline with Full Access active.
KeyboardRecipeStore.canWriteSharedContainer = true
KeyboardFeedbackPreferences.soundEnabled = true
KeyboardFeedbackPreferences.hapticEnabled = false
KeyboardFeedbackPreferences.soundLevel = .medium
KeyboardFeedbackPreferences.hapticLevel = .soft

// Without Full Access (read-only container + feedback unavailable): all four handlers must skip
// writes so neither UserDefaults nor SharedPreferences session storage mutates.
KeyboardRecipeStore.canWriteSharedContainer = false
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackToggle(sound: true, current: true, feedbackAvailable: false),
    nil,
    "sound toggle skipped without Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackToggle(sound: false, current: false, feedbackAvailable: false),
    nil,
    "haptic toggle skipped without Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackLevelCycle(sound: true, current: .medium, feedbackAvailable: false),
    nil,
    "sound level cycle skipped without Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackLevelCycle(sound: false, current: .soft, feedbackAvailable: false),
    nil,
    "haptic level cycle skipped without Full Access")

expectEqual(KeyboardFeedbackPreferences.soundEnabled, true, "sound preference unchanged without Full Access")
expectEqual(KeyboardFeedbackPreferences.hapticEnabled, false, "haptic preference unchanged without Full Access")
expectEqual(KeyboardFeedbackPreferences.soundLevel, .medium, "sound level unchanged without Full Access")
expectEqual(KeyboardFeedbackPreferences.hapticLevel, .soft, "haptic level unchanged without Full Access")
expectEqual(suite.object(forKey: KeyboardFeedbackPreferences.soundKey) as? Bool, true, "sound key untouched")
expectEqual(suite.object(forKey: KeyboardFeedbackPreferences.hapticKey) as? Bool, false, "haptic key untouched")
expectEqual(suite.string(forKey: KeyboardFeedbackPreferences.soundLevelKey), "medium", "sound level key untouched")
expectEqual(suite.string(forKey: KeyboardFeedbackPreferences.hapticLevelKey), "soft", "haptic level key untouched")

// With Full Access active: all four handlers persist the updated values.
KeyboardRecipeStore.canWriteSharedContainer = true
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackToggle(sound: true, current: true, feedbackAvailable: true),
    false,
    "sound toggle persists with Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackToggle(sound: false, current: false, feedbackAvailable: true),
    true,
    "haptic toggle persists with Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackLevelCycle(sound: true, current: .medium, feedbackAvailable: true),
    .strong,
    "sound level cycle persists with Full Access")
expectEqual(
    KeyboardOptionsFeedbackGating.applyFeedbackLevelCycle(sound: false, current: .soft, feedbackAvailable: true),
    .medium,
    "haptic level cycle persists with Full Access")

expectEqual(KeyboardFeedbackPreferences.soundEnabled, false, "sound preference updated with Full Access")
expectEqual(KeyboardFeedbackPreferences.hapticEnabled, true, "haptic preference updated with Full Access")
expectEqual(KeyboardFeedbackPreferences.soundLevel, .strong, "sound level updated with Full Access")
expectEqual(KeyboardFeedbackPreferences.hapticLevel, .medium, "haptic level updated with Full Access")
expectEqual(suite.object(forKey: KeyboardFeedbackPreferences.soundKey) as? Bool, false, "sound key persisted")
expectEqual(suite.object(forKey: KeyboardFeedbackPreferences.hapticKey) as? Bool, true, "haptic key persisted")
expectEqual(suite.string(forKey: KeyboardFeedbackPreferences.soundLevelKey), "strong", "sound level key persisted")
expectEqual(suite.string(forKey: KeyboardFeedbackPreferences.hapticLevelKey), "medium", "haptic level key persisted")

print("feedback capability gating checks passed")
