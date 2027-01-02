"""Run the real SongyanLMRuntime header-inspection tests offline without an iOS binary slice."""
import sys
import unittest

from swift_probe import run_rime_bridge_swiftpm_tests


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class SongyanLMRuntimeFormatTests(unittest.TestCase):
    def test_production_model_header_parser_and_validators(self):
        run_rime_bridge_swiftpm_tests(
            self,
            prefix="songyan-lm-runtime-format",
            package_name="SongyanLMRuntimeFormatGate",
            source_files=("SongyanLMRuntime.swift",),
            test_files=("SongyanLMRuntimeTests.swift",),
            expected_test_class="SongyanLMRuntimeTests",
            summary_label="SongyanLMRuntime",
        )


if __name__ == "__main__":
    unittest.main()
