"""Unit tests for the shared SwiftPM RimeBridge test runner in swift_probe."""
import io
import os
import subprocess
import tempfile
import unittest
from contextlib import contextmanager, redirect_stdout
from pathlib import Path
from unittest import mock

import swift_probe
import test_learning_backup_format
import test_native_ime_coordinator
import test_songyan_lm_runtime_format


def _completed(stdout="", stderr="", returncode=0):
    return subprocess.CompletedProcess(args=[], returncode=returncode, stdout=stdout, stderr=stderr)


class RunRimeBridgeSwiftPMTests(unittest.TestCase):
    def _run_with_mocked_subprocess(self, responses, *, env_overrides=None, **runner_kwargs):
        seen_prefixes = []
        seen_calls = []
        staged_snapshot = {}

        @contextmanager
        def fake_scratch(prefix):
            seen_prefixes.append(prefix)
            with tempfile.TemporaryDirectory(prefix=prefix + "-") as tmp:
                yield Path(tmp)

        def fake_run(command, **kwargs):
            seen_calls.append((list(command), dict(kwargs)))
            if len(seen_calls) == 1:
                package_dir = Path(command[command.index("--package-path") + 1])
                staged_snapshot["package_dir"] = package_dir
                staged_snapshot["package_swift"] = (package_dir / "Package.swift").read_text(encoding="utf-8")
                staged_snapshot["sources"] = {
                    p.name: p.read_text(encoding="utf-8")
                    for p in (package_dir / "Sources/RimeBridge").iterdir()
                }
                staged_snapshot["tests"] = {
                    p.name: p.read_text(encoding="utf-8")
                    for p in (package_dir / "Tests/RimeBridgeTests").iterdir()
                }
                staged_snapshot["temporary_exists"] = (package_dir / "temporary").is_dir()
            return responses[len(seen_calls) - 1]

        base_env = {
            k: v for k, v in os.environ.items()
            if k not in ("CI_SWIFTPM_DISABLE_SANDBOX", "SWIFT_TEST_JOBS")
        }
        if env_overrides:
            base_env.update(env_overrides)

        defaults = {
            "prefix": "songyan-lm-runtime-format",
            "package_name": "SongyanLMRuntimeFormatGate",
            "source_files": ("SongyanLMRuntime.swift",),
            "test_files": ("SongyanLMRuntimeTests.swift",),
            "expected_test_class": "SongyanLMRuntimeTests",
            "summary_label": "SongyanLMRuntime",
        }
        defaults.update(runner_kwargs)

        stdout_buffer = io.StringIO()
        with (
            mock.patch.dict(os.environ, base_env, clear=True),
            mock.patch.object(swift_probe, "scratch_directory", side_effect=fake_scratch),
            mock.patch.object(swift_probe.subprocess, "run", side_effect=fake_run),
            redirect_stdout(stdout_buffer),
        ):
            swift_probe.run_rime_bridge_swiftpm_tests(self, **defaults)

        return seen_prefixes, seen_calls, staged_snapshot, stdout_buffer.getvalue()

    def test_happy_path_layout_flags_env_and_summary(self):
        discovery = _completed(
            stdout=(
                "RimeBridgeTests.SongyanLMRuntimeTests/testHeaderMagic\n"
                "RimeBridgeTests.SongyanLMRuntimeTests/testVersionCheck\n"
            )
        )
        execution = _completed(
            stdout=(
                "Test Case '-[RimeBridgeTests.SongyanLMRuntimeTests testHeaderMagic]' passed (0.001 seconds).\n"
                "Test Case '-[RimeBridgeTests.SongyanLMRuntimeTests testVersionCheck]' passed (0.002 seconds).\n"
                "Executed 2 tests, with 0 failures (0 unexpected) in 0.003 (0.004) seconds\n"
            )
        )

        prefixes, calls, staged, printed = self._run_with_mocked_subprocess([discovery, execution])

        self.assertEqual(prefixes, ["songyan-lm-runtime-format"])
        self.assertEqual(len(calls), 2)
        self.assertTrue(staged["temporary_exists"])
        self.assertIn('name: "SongyanLMRuntimeFormatGate"', staged["package_swift"])
        self.assertIn("SongyanLMRuntime.swift", staged["sources"])
        self.assertEqual(
            staged["sources"]["PureFormatBuildGuard.swift"],
            '#if canImport(RimeKit)\n#error("The pure format gate must not import RimeKit")\n#endif\n',
        )
        self.assertIn("SongyanLMRuntimeTests.swift", staged["tests"])

        package_dir = staged["package_dir"]
        expected_base_command = [
            "xcrun", "swift", "test", "--package-path", str(package_dir),
            "--scratch-path", str(package_dir / "build"),
            "--cache-path", str(package_dir / "cache"),
            "--config-path", str(package_dir / "configuration"),
            "--security-path", str(package_dir / "security"),
            "--manifest-cache", "local", "--disable-dependency-cache",
            "--disable-automatic-resolution", "--jobs", "4",
        ]
        self.assertEqual(calls[0][0], [*expected_base_command, "list"])
        self.assertEqual(calls[1][0], [*expected_base_command, "--skip-build"])

        for _, kwargs in calls:
            self.assertEqual(kwargs["timeout"], 180)
            self.assertTrue(kwargs["capture_output"])
            self.assertTrue(kwargs["text"])
            env = kwargs["env"]
            self.assertEqual(env["CLANG_MODULE_CACHE_PATH"], str(package_dir / "module-cache"))
            self.assertEqual(env["TMPDIR"], str(package_dir / "temporary") + os.sep)
            self.assertTrue(env["TMPDIR"].endswith(os.sep))

        self.assertIn("Verified 2 real SongyanLMRuntime tests across 1 suites\n", printed)

    def test_disable_sandbox_and_swift_test_jobs(self):
        discovery = _completed(stdout="RimeBridgeTests.NativeImeCoordinatorTests/testOrder\n")
        execution = _completed(
            stdout=(
                "Test Case '-[RimeBridgeTests.NativeImeCoordinatorTests testOrder]' passed (0.001 seconds).\n"
                "Executed 1 tests, with 0 failures (0 unexpected) in 0.001 (0.002) seconds\n"
            )
        )

        _, calls, staged, _ = self._run_with_mocked_subprocess(
            [discovery, execution],
            env_overrides={"CI_SWIFTPM_DISABLE_SANDBOX": "1", "SWIFT_TEST_JOBS": "2"},
            prefix="native-ime-coordinator",
            package_name="NativeImeCoordinatorGate",
            source_files=("NativeImeCoordinator.swift",),
            test_files=("NativeImeCoordinatorTests.swift",),
            expected_test_class="NativeImeCoordinatorTests",
            summary_label="NativeImeCoordinator",
            build_guard_name="PureCoordinatorBuildGuard.swift",
            build_guard_error="The pure coordinator gate must not import RimeKit",
        )

        self.assertIn("PureCoordinatorBuildGuard.swift", staged["sources"])
        self.assertNotIn("PureFormatBuildGuard.swift", staged["sources"])
        self.assertIn(
            '#error("The pure coordinator gate must not import RimeKit")',
            staged["sources"]["PureCoordinatorBuildGuard.swift"],
        )
        for cmd, _ in calls:
            jobs_index = cmd.index("--jobs")
            self.assertEqual(cmd[jobs_index + 1], "2")
            self.assertIn("--disable-sandbox", cmd)

    def test_missing_expected_test_class_fails(self):
        discovery = _completed(stdout="RimeBridgeTests.OtherTests/testSomething\n")

        with self.assertRaises(AssertionError) as context:
            self._run_with_mocked_subprocess(
                [discovery],
                expected_test_class="RimeLearningBackupTests",
                missing_class_message="The real learning test suite must be discovered",
            )
        self.assertIn("The real learning test suite must be discovered", str(context.exception))

    def test_empty_discovery_fails(self):
        discovery = _completed(stdout="")

        with self.assertRaises(AssertionError) as context:
            self._run_with_mocked_subprocess(
                [discovery],
                no_tests_message="No production learning tests were discovered",
            )
        self.assertIn("No production learning tests were discovered", str(context.exception))

    def test_discovery_to_execution_count_mismatch_fails(self):
        discovery = _completed(
            stdout=(
                "RimeBridgeTests.SongyanLMRuntimeTests/testOne\n"
                "RimeBridgeTests.SongyanLMRuntimeTests/testTwo\n"
            )
        )
        execution = _completed(
            stdout=(
                "Test Case '-[RimeBridgeTests.SongyanLMRuntimeTests testOne]' passed (0.001 seconds).\n"
                "Executed 1 tests, with 0 failures (0 unexpected) in 0.001 (0.002) seconds\n"
            )
        )

        with self.assertRaises(AssertionError) as context:
            self._run_with_mocked_subprocess([discovery, execution])
        self.assertIn("Not all discovered tests passed", str(context.exception))

    def test_discovery_to_execution_name_mismatch_fails(self):
        discovery = _completed(stdout="RimeBridgeTests.SongyanLMRuntimeTests/testOne\n")
        execution = _completed(
            stdout=(
                "Test Case '-[RimeBridgeTests.SongyanLMRuntimeTests testOther]' passed (0.001 seconds).\n"
                "Executed 1 tests, with 0 failures (0 unexpected) in 0.001 (0.002) seconds\n"
            )
        )

        with self.assertRaises(AssertionError) as context:
            self._run_with_mocked_subprocess([discovery, execution])
        self.assertIn("Test discovery/execution mismatch", str(context.exception))

    def test_refactored_scripts_delegate_with_expected_parameters(self):
        cases = (
            (
                test_learning_backup_format,
                test_learning_backup_format.LearningBackupFormatTests("test_production_snapshot_parser_and_files"),
                {
                    "prefix": "learning-backup-format",
                    "package_name": "LearningBackupFormatGate",
                    "source_files": ("RimeLearningBackup.swift",),
                    "test_files": ("RimeLearningBackupTests.swift",),
                    "expected_test_class": "RimeLearningBackupTests",
                    "summary_label": "learning",
                    "no_tests_message": "No production learning tests were discovered",
                    "missing_class_message": "The real learning test suite must be discovered",
                },
            ),
            (
                test_songyan_lm_runtime_format,
                test_songyan_lm_runtime_format.SongyanLMRuntimeFormatTests(
                    "test_production_model_header_parser_and_validators"
                ),
                {
                    "prefix": "songyan-lm-runtime-format",
                    "package_name": "SongyanLMRuntimeFormatGate",
                    "source_files": ("SongyanLMRuntime.swift",),
                    "test_files": ("SongyanLMRuntimeTests.swift",),
                    "expected_test_class": "SongyanLMRuntimeTests",
                    "summary_label": "SongyanLMRuntime",
                },
            ),
            (
                test_native_ime_coordinator,
                test_native_ime_coordinator.NativeImeCoordinatorProbeTests(
                    "test_production_two_stage_scheduler_and_value_types"
                ),
                {
                    "prefix": "native-ime-coordinator",
                    "package_name": "NativeImeCoordinatorGate",
                    "source_files": ("NativeImeCoordinator.swift",),
                    "test_files": ("NativeImeCoordinatorTests.swift",),
                    "expected_test_class": "NativeImeCoordinatorTests",
                    "summary_label": "NativeImeCoordinator",
                    "build_guard_name": "PureCoordinatorBuildGuard.swift",
                    "build_guard_error": "The pure coordinator gate must not import RimeKit",
                },
            ),
        )

        for module, instance, expected_kwargs in cases:
            with mock.patch.object(module, "run_rime_bridge_swiftpm_tests") as runner:
                getattr(instance, instance._testMethodName)()
                runner.assert_called_once_with(instance, **expected_kwargs)


if __name__ == "__main__":
    unittest.main()
