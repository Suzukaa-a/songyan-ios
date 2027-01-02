"""Run the real NativeImeCoordinator two-stage scheduler tests offline without an iOS binary slice."""
import sys
import unittest

from swift_probe import run_rime_bridge_swiftpm_tests


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class NativeImeCoordinatorProbeTests(unittest.TestCase):
    def test_production_two_stage_scheduler_and_value_types(self):
        run_rime_bridge_swiftpm_tests(
            self,
            prefix="native-ime-coordinator",
            package_name="NativeImeCoordinatorGate",
            source_files=("NativeImeCoordinator.swift",),
            test_files=("NativeImeCoordinatorTests.swift",),
            expected_test_class="NativeImeCoordinatorTests",
            summary_label="NativeImeCoordinator",
            build_guard_name="PureCoordinatorBuildGuard.swift",
            build_guard_error="The pure coordinator gate must not import RimeKit",
        )


if __name__ == "__main__":
    unittest.main()
