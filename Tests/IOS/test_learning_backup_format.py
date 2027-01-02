"""Run the real learning snapshot tests offline without an iOS binary slice."""
import sys
import unittest

from swift_probe import run_rime_bridge_swiftpm_tests


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class LearningBackupFormatTests(unittest.TestCase):
    def test_production_snapshot_parser_and_files(self):
        run_rime_bridge_swiftpm_tests(self, "RimeLearningBackup")


if __name__ == "__main__":
    unittest.main()
