"""Run the real learning snapshot tests offline without an iOS binary slice."""
import sys
import unittest

from swift_probe import run_rime_bridge_swiftpm_tests


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class LearningBackupFormatTests(unittest.TestCase):
    def test_production_snapshot_parser_and_files(self):
        run_rime_bridge_swiftpm_tests(
            self,
            prefix="learning-backup-format",
            package_name="LearningBackupFormatGate",
            source_files=("RimeLearningBackup.swift",),
            test_files=("RimeLearningBackupTests.swift",),
            expected_test_class="RimeLearningBackupTests",
            summary_label="learning",
            no_tests_message="No production learning tests were discovered",
            missing_class_message="The real learning test suite must be discovered",
        )


if __name__ == "__main__":
    unittest.main()
