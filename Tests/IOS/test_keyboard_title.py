"""Physical keyboard names use the shared catalog and preserve the input method
name before the layout name. User-authored labels remain unchanged."""

import json
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory

RULES = ROOT / "Apps/SharedKeyboard/KeyboardPanelRules.swift"
CATALOG = ROOT / "Resources/Localizable.xcstrings"
START = "// MARK: - Keyboard title"
KEYS = {
    "zhuyin41": "layout.name.zhuyin41",
    "cangjie26": "layout.name.cangjie26",
    "romaji26": "layout.name.romaji26",
}
LANGUAGES = ("zh-Hans", "zh-Hant", "ja", "en")


def production_source():
    text = RULES.read_text(encoding="utf-8")
    return "import Foundation\nimport KeyboardCore\n\n" + text[text.index(START) :]


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class KeyboardTitleTests(unittest.TestCase):
    def test_bundled_physical_boards_are_named_in_every_language(self):
        self.assertTrue(CATALOG.exists(), "the shared string catalog must exist")
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
        self.assertTrue(
            set(KEYS.values()).issubset(catalog["strings"]),
            "the shared catalog contains every bundled physical layout name",
        )
        for key in KEYS.values():
            self.assertEqual(sorted(catalog["strings"][key]["localizations"]), sorted(LANGUAGES), key)
        with scratch_directory("keyboard-title") as directory:
            # Beside the binary, so the process itself has these languages: without any, Foundation
            # reads every bundle in English.
            compiled = directory
            run(
                [
                    "xcrun",
                    "xcstringstool",
                    "compile",
                    str(CATALOG),
                    "-o",
                    str(compiled),
                    *[item for language in LANGUAGES for item in ("-l", language)],
                ]
            )
            source = directory / "Production.swift"
            source.write_text(production_source(), encoding="utf-8")
            probe = directory / "main.swift"
            probe.write_text(
                (ROOT / "Tests/IOS/Fixtures/keyboard-title-main.swift").read_text(encoding="utf-8"), encoding="utf-8"
            )
            binary = compile_swift(directory, [source, probe], dependencies=("KeyboardCore",))
            for language in LANGUAGES:
                output = run([str(binary), str(compiled), "-AppleLanguages", f"({language})"])
                resolved = {}
                for line in output.splitlines():
                    if line.startswith("NAME "):
                        _, name, value = line.split(" ", 2)
                        resolved[name] = value
                print(output, end="")
                self.assertEqual(set(resolved), set(KEYS), language)
                for name, key in KEYS.items():
                    expected = catalog["strings"][key]["localizations"][language]["stringUnit"]["value"]
                    self.assertEqual(resolved[name], expected, f"{language} {name}")


if __name__ == "__main__":
    unittest.main()
