"""Context-filtering rules for InputOptionsView (and Settings search): Shuangpin hints show for
recognised Shuangpin and unrecognised custom schemes; Kana12 flick-only recognises explicit kana12
boards, older nil-board records paired to kana12, and user copies of the kana12 board."""
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory, section

COMPOSITION = ROOT / "Apps/HostApp/KeyboardCompositionView.swift"
INPUT_OPTIONS = ROOT / "Apps/HostApp/InputOptionsView.swift"
COMPOSITION_START = "extension KeyboardLayoutKind {"
COMPOSITION_END = "/// Names the keyboards a layout or page is paired with."
VISIBILITY_START = "/// Visibility rules for layout- and scheme-specific controls"
VISIBILITY_END = "struct InputOptionsView: View {"


def production_source():
    composition_text = COMPOSITION.read_text(encoding="utf-8")
    options_text = INPUT_OPTIONS.read_text(encoding="utf-8")
    return (
        "import CandidateKit\n"
        "import Foundation\n"
        "import KeyboardCore\n"
        "import LayoutKit\n\n"
        + section(composition_text, COMPOSITION_START, COMPOSITION_END)
        + "\n"
        + section(options_text, VISIBILITY_START, VISIBILITY_END)
    )


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class InputOptionsVisibilityTests(unittest.TestCase):
    def test_visibility_rules_cover_kana12_legacy_and_user_copies_and_unknown_shuangpin(self):
        checks = (ROOT / "Tests/IOS/Fixtures/input-options-visibility-main.swift").read_text(encoding="utf-8")
        with scratch_directory("input-options-visibility") as directory:
            source = directory / "Production.swift"
            source.write_text(production_source(), encoding="utf-8")
            probe = directory / "main.swift"
            probe.write_text(checks, encoding="utf-8")
            binary = compile_swift(
                directory, [source, probe], dependencies=("KeyboardCore", "LayoutKit", "CandidateKit"))
            output = run([str(binary)])
            print(output, end="")


if __name__ == "__main__":
    unittest.main()
