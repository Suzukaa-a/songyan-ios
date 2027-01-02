"""Glyphs on the system keyboard surface are judged against it, not against the skin's `panel`."""
import re
import sys
import unittest

from swift_probe import ROOT, run_swift, section

APPEARANCE = ROOT / "Apps/SharedKeyboard/KeyboardAppearance.swift"
SKIN = ROOT / "Packages/SkinKit/Sources/SkinKit"
DOCUMENT = ROOT / "Packages/AppearanceKit/Sources/AppearanceKit/AppearanceDocument.swift"

# UIKit's colour and the tray sampler (backgrounds stay off) are the only seams.
SEAMS = """import Foundation
import ImageIO
import SwiftUI
import os

struct UIColor: Equatable {
    let red, green, blue, alpha: Double
    init(red: Double, green: Double, blue: Double, alpha: Double) {
        (self.red, self.green, self.blue, self.alpha) = (red, green, blue, alpha)
    }
    static let black = UIColor(red: 0, green: 0, blue: 0, alpha: 1)
    static let clear = UIColor(red: 0, green: 0, blue: 0, alpha: 0)
}
extension Color { init(uiColor: UIColor) { self.init(red: uiColor.red, green: uiColor.green, blue: uiColor.blue) } }
enum SkinBackgroundTray { static func samples(of skin: SkinDefinition, dark: Bool) -> [SkinColor] { [] } }
"""

CHECKS = """
func ratio(_ color: UIColor, dark: Bool) -> Double {
    func hex(_ v: Double) -> Int { Int((v * 255).rounded()) }
    let value = SkinColor(hex: String(format: "#%02X%02X%02X", hex(color.red), hex(color.green), hex(color.blue)))!
    return value.contrast(on: SkinDefinition.systemSurface(dark: dark))
}

// A light variant with a dark panel, and a dark variant with a light one.
var skin = SkinDefinition(id: "probe", name: "probe")
var light = SkinDefinition.Variant()
light.colors = [
    "panel": "#101820", "key": "#203040", "text": "#FFFFFF", "secondaryText": "#D0D8E0",
    "accent": "#FFD060", "accentText": "#FFFFFF",
]
var dark = SkinDefinition.Variant()
dark.colors = [
    "panel": "#F4F0E8", "key": "#FFFFFF", "text": "#101010", "secondaryText": "#404040",
    "accent": "#503000", "accentText": "#000000",
]
skin.variants.light = light
skin.variants.dark = dark

func preset(_ light: [String: String], _ dark: [String: String]) -> SkinDefinition {
    var result = SkinDefinition(id: "preset", name: "preset")
    var (first, second) = (SkinDefinition.Variant(), SkinDefinition.Variant())
    (first.colors, second.colors) = (light, dark)
    (result.variants.light, result.variants.dark) = (first, second)
    return result
}

for isDark in [false, true] {
    for (index, builtin) in presets.enumerated() {
        let plain = Appearance(skin: builtin, dark: isDark)
        precondition(plain.text(on: "surface") == plain.text(on: "panel"), "preset \\(index) text, dark \\(isDark)")
        precondition(
            plain.text(on: "surface", secondary: true) == plain.text(on: "panel", secondary: true),
            "preset \\(index) secondary, dark \\(isDark)")
        precondition(plain.uiAccentOnSurface == plain.palette.accentForeground, "preset \\(index) accent, dark \\(isDark)")
    }
    let bare = Appearance(skin: skin, dark: isDark)
    precondition(ratio(bare.text(on: "surface"), dark: isDark) >= 4.5, "text, dark \\(isDark)")
    precondition(ratio(bare.text(on: "surface", secondary: true), dark: isDark) >= 4.5, "secondary, dark \\(isDark)")
    precondition(ratio(bare.uiAccentOnSurface, dark: isDark) >= 3, "accent, dark \\(isDark)")
    // On a painted panel the authored colours stay.
    var painted = bare
    painted.paintsPanel = true
    precondition(painted.text(on: "surface") == bare.text(on: "panel"))
    precondition(painted.uiAccentOnSurface == bare.palette.accentForeground)
    precondition(bare.text(on: "panel") != bare.text(on: "surface"))

    // The default appearance and its copies look the same on either.
    for builtin in [SkinDefinition.systemDefault, SkinDefinition.systemDefault.copy(), SkinDefinition(id: "new", name: "new")] {
        let plain = Appearance(skin: builtin, dark: isDark)
        precondition(plain.text(on: "surface") == plain.text(on: "panel"), "\\(builtin.name) text")
        precondition(
            plain.text(on: "surface", secondary: true) == plain.text(on: "panel", secondary: true),
            "\\(builtin.name) secondary")
        precondition(plain.uiAccentOnSurface == plain.palette.accentForeground, "\\(builtin.name) accent")
    }
}

// An authored colour that already reads on the surface is kept.
var legible = SkinDefinition(id: "legible", name: "legible")
var kept = SkinDefinition.Variant()
kept.colors = ["panel": "#101820", "key": "#FFFFFF", "text": "#402060", "accent": "#7A2E8E"]
legible.variants.light = kept
let authored = Appearance(skin: legible, dark: false)
precondition(authored.text(on: "surface") == UIColor(red: 0x40 / 255.0, green: 0x20 / 255.0, blue: 0x60 / 255.0, alpha: 1))
precondition(authored.uiAccentOnSurface == UIColor(red: 0x7A / 255.0, green: 0x2E / 255.0, blue: 0x8E / 255.0, alpha: 1))
print("surface contrast ok")
"""


def production():
    text = APPEARANCE.read_text(encoding="utf-8")
    palette = section(text, "private final class KeyboardPalette", "\n/// Process-wide font cache")
    roles = section(text, "    /// A choice on the 9-key rail", "    /// Key labels and controls.")
    accents = section(text, "    /// Accent for glyphs with no fill", "    /// Every skin's key size")
    appearance = (
        "struct Appearance {\n    let skin: SkinDefinition\n    let palette: KeyboardPalette\n"
        "    var paintsPanel = false\n"
        "    init(skin: SkinDefinition, dark: Bool) {\n"
        "        self.skin = skin\n"
        "        palette = KeyboardPalette.resolve(skin: skin, dark: dark, tray: false)\n    }\n"
        + roles + accents + "}\n")
    palette = palette.replace("private final class", "final class")
    skin = "".join(
        (SKIN / name).read_text(encoding="utf-8").replace("import Foundation\n", "")
        for name in ["SkinDefinition.swift", "KeyContrast.swift", "KeyboardAppearancePolicy.swift"])
    return SEAMS + skin.replace("import ImageIO\n", "") + palette + appearance


def presets():
    text = section(DOCUMENT.read_text(encoding="utf-8"), "static let builtinPresets", "static let builtinPresetIDs")
    variants = [re.sub(r"\s+", " ", v) for v in re.findall(r"(?:light|dark): (\[[^\]]*?)\s*,?\s*\]", text)]
    assert variants and len(variants) % 2 == 0, variants
    pairs = zip(variants[::2], variants[1::2])
    return "let presets = [" + ", ".join(f"preset({light}], {dark}])" for light, dark in pairs) + "]\n"


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class SurfaceContrastProductionTests(unittest.TestCase):
    def test_surface_glyphs_read_on_the_system_surface(self):
        output = run_swift(production(), presets() + CHECKS, prefix="surface-contrast")
        self.assertIn("surface contrast ok", output)


if __name__ == "__main__":
    unittest.main()
