#!/usr/bin/env python3
"""Contract for the pinned songyan-pinyin manifest and fail-closed fetcher.

Tools/CI/songyan-pinyin.env pins an immutable release tag, URL and SHA-256 digest for
songyan-pinyin.zip. Tools/CI/scripts/fetch-songyan-pinyin.sh must never fall back to a
mutable /releases/latest/download URL or skip SHA-256 verification when the expected
digest is missing, malformed or mismatched.
"""

import hashlib
import os
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "Tools/CI/songyan-pinyin.env"
SCRIPT = ROOT / "Tools/CI/scripts/fetch-songyan-pinyin.sh"

REQUIRED_ARCHIVE_FILES = (
    "songyan_pinyin.schema.yaml",
    "default.yaml",
    "dicts/songyan_hotwords.dict.yaml",
    "dicts/songyan_en_hotwords.dict.yaml",
)


def make_pinyin_zip(path: Path, payload: str = "v1") -> str:
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for member in REQUIRED_ARCHIVE_FILES:
            zf.writestr(member, f"# {member} {payload}\n")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_manifest(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if sep:
            values[key.strip()] = value.strip()
    return values


def run_fetch(env_overrides: dict[str, str | None], *args: str) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    for key in (
        "SONGYAN_PINYIN_ZIP",
        "SONGYAN_PINYIN_URL",
        "SONGYAN_PINYIN_SHA256",
        "SONGYAN_PINYIN_MANIFEST",
        "SONGYAN_PINYIN_CACHE_DIR",
    ):
        env.pop(key, None)
    for key, value in env_overrides.items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = value
    return subprocess.run(
        ["bash", str(SCRIPT), *args],
        capture_output=True,
        text=True,
        env=env,
    )


class FetchSongyanPinyinTests(unittest.TestCase):
    def test_manifest_pins_version_url_and_sha256(self):
        self.assertTrue(MANIFEST.is_file(), f"missing manifest: {MANIFEST}")
        manifest = parse_manifest(MANIFEST)

        version = manifest.get("SONGYAN_PINYIN_VERSION", "")
        url_template = manifest.get("SONGYAN_PINYIN_URL", "")
        sha256 = manifest.get("SONGYAN_PINYIN_SHA256", "")

        self.assertRegex(version, r"^v[0-9]+\.[0-9]+\.[0-9]+$")
        expanded_url = url_template.replace("${SONGYAN_PINYIN_VERSION}", version)
        self.assertNotIn("/releases/latest/", expanded_url)
        self.assertEqual(
            expanded_url,
            f"https://github.com/Suzukaa-a/songyan-pinyin/releases/download/{version}/songyan-pinyin.zip",
        )
        self.assertRegex(sha256, r"^[0-9a-f]{64}$")

        script_source = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("/releases/latest/", script_source)
        self.assertNotIn("SHA256SUMS.txt", script_source)

    def test_downloads_and_verifies_matching_checksum(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            source_zip = tmp_path / "source.zip"
            expected_sha = make_pinyin_zip(source_zip, payload="pinned")
            cache_dir = tmp_path / "cache"

            result = run_fetch(
                {
                    "SONGYAN_PINYIN_URL": source_zip.as_uri(),
                    "SONGYAN_PINYIN_SHA256": expected_sha,
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                }
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            dest = cache_dir / "songyan-pinyin.zip"
            self.assertEqual(result.stdout.strip(), str(dest))
            self.assertEqual(hashlib.sha256(dest.read_bytes()).hexdigest(), expected_sha)

    def test_reuses_matching_cache_and_redownloads_stale_or_refreshed_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            source_zip = tmp_path / "source.zip"
            expected_sha = make_pinyin_zip(source_zip, payload="new-release")
            cache_dir = tmp_path / "cache"
            cache_dir.mkdir()
            dest = cache_dir / "songyan-pinyin.zip"

            # Matching cache is reused without needing the download URL to succeed.
            dest.write_bytes(source_zip.read_bytes())
            reused = run_fetch(
                {
                    "SONGYAN_PINYIN_URL": (tmp_path / "missing.zip").as_uri(),
                    "SONGYAN_PINYIN_SHA256": expected_sha,
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                }
            )
            self.assertEqual(reused.returncode, 0, reused.stderr)
            self.assertEqual(reused.stdout.strip(), str(dest))

            # Stale cache with a different digest must be replaced by re-downloading.
            stale_sha = make_pinyin_zip(dest, payload="old-release")
            self.assertNotEqual(stale_sha, expected_sha)
            replaced = run_fetch(
                {
                    "SONGYAN_PINYIN_URL": source_zip.as_uri(),
                    "SONGYAN_PINYIN_SHA256": expected_sha,
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                }
            )
            self.assertEqual(replaced.returncode, 0, replaced.stderr)
            self.assertEqual(hashlib.sha256(dest.read_bytes()).hexdigest(), expected_sha)

            # --refresh forces a re-download even when the cache already matches.
            refreshed = run_fetch(
                {
                    "SONGYAN_PINYIN_URL": (tmp_path / "missing.zip").as_uri(),
                    "SONGYAN_PINYIN_SHA256": expected_sha,
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                },
                "--refresh",
            )
            self.assertNotEqual(refreshed.returncode, 0)

    def test_rejects_checksum_mismatch_without_leaving_partial_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            source_zip = tmp_path / "source.zip"
            actual_sha = make_pinyin_zip(source_zip, payload="tampered")
            wrong_sha = ("0" if actual_sha[0] != "0" else "1") + actual_sha[1:]
            cache_dir = tmp_path / "cache"

            result = run_fetch(
                {
                    "SONGYAN_PINYIN_URL": source_zip.as_uri(),
                    "SONGYAN_PINYIN_SHA256": wrong_sha,
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                }
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("checksum mismatch", result.stderr)
            self.assertFalse((cache_dir / "songyan-pinyin.zip").exists())
            self.assertEqual(list(cache_dir.glob("*.tmp.*")), [])

    def test_rejects_empty_or_malformed_expected_sha(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            source_zip = tmp_path / "source.zip"
            make_pinyin_zip(source_zip, payload="cached")
            cache_dir = tmp_path / "cache"
            cache_dir.mkdir()
            (cache_dir / "songyan-pinyin.zip").write_bytes(source_zip.read_bytes())

            for bad_sha in ("", "not-a-sha", "a" * 63, "A" * 64):
                with self.subTest(bad_sha=bad_sha):
                    result = run_fetch(
                        {
                            "CI": "1",
                            "SONGYAN_PINYIN_URL": source_zip.as_uri(),
                            "SONGYAN_PINYIN_SHA256": bad_sha,
                            "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                        }
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("SHA-256", result.stderr)

            empty_manifest = tmp_path / "empty-sha.env"
            empty_manifest.write_text(
                f"SONGYAN_PINYIN_VERSION=v1.0.7\n"
                f"SONGYAN_PINYIN_URL={source_zip.as_uri()}\n"
                f"SONGYAN_PINYIN_SHA256=\n",
                encoding="utf-8",
            )
            from_manifest = run_fetch(
                {
                    "CI": "1",
                    "SONGYAN_PINYIN_MANIFEST": str(empty_manifest),
                    "SONGYAN_PINYIN_CACHE_DIR": str(cache_dir),
                }
            )
            self.assertNotEqual(from_manifest.returncode, 0)
            self.assertIn("SHA-256", from_manifest.stderr)

    def test_local_zip_override_validates_and_returns_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            valid_zip = tmp_path / "local.zip"
            make_pinyin_zip(valid_zip, payload="local-dev")

            ok = run_fetch({"SONGYAN_PINYIN_ZIP": str(valid_zip)})
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertEqual(ok.stdout.strip(), str(valid_zip))

            incomplete_zip = tmp_path / "incomplete.zip"
            with zipfile.ZipFile(incomplete_zip, "w") as zf:
                zf.writestr("default.yaml", "# incomplete\n")
            bad = run_fetch({"SONGYAN_PINYIN_ZIP": str(incomplete_zip)})
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("archive missing", bad.stderr)


if __name__ == "__main__":
    unittest.main()
