# AGENTS.md

Guidance for contributors and coding agents working in `songyan-ios`. See [CONTRIBUTING.md](CONTRIBUTING.md) and [ARCHITECTURE.md](ARCHITECTURE.md) for project rules and module boundaries.

## Pre-commit setup

Install [`pre-commit`](https://pre-commit.com/) and register the repository hooks once after cloning:

```bash
pre-commit install
```

Run all configured hooks across the entire repository at any time:

```bash
pre-commit run --all-files
```

The default `pre-commit` stage runs fast checks on staged files only:
- Trailing whitespace, end-of-file newline, merge-conflict markers, YAML (excluding Rime `.dict.yaml`), and JSON syntax checks.
- `xcrun swift-format lint --strict --configuration .swift-format` on staged Swift files.
- `shellcheck` on staged `.sh` scripts (configured by `.shellcheckrc`).
- `ruff check` on staged Python files (configured by `pyproject.toml`).

Heavy builds (Swift package compilation, simulator XCTests, and Release device builds) are intentionally excluded from `pre-commit` and must be run before pushing or opening a pull request.

## Local lint and test commands

| Command | Purpose | Notes |
| --- | --- | --- |
| `make lint` (or `Tools/CI/ci.sh lint`) | Runs `swift-format lint --strict`, `shellcheck`, and `ruff check .` on tracked sources | Fails closed with a non-zero exit code if `shellcheck` or `ruff` is missing. |
| `make format` (or `Tools/CI/ci.sh format`) | Formats tracked Swift sources and applies safe `ruff` fixes | Run before `make lint`. |
| `make structure` | Runs `python3 -m unittest discover -s Tests/ProjectStructure -p 'test_*.py' -v` | Fast check for documentation links, project graph, identity consistency, and string catalogs. |
| `make fast` (or `make test`) | Runs `Tools/CI/ci.sh packages` and `Tools/CI/ci.sh probes` | Offline clean-checkout tests without a simulator runtime; requires full Xcode. |
| `make script-tests` | Runs `Tools/CI/scripts/script-tests.sh` | Runs shared script contract/execution cases in an iOS Simulator. |
| `Tools/CI/scripts/build-app.sh Release device` | Unsigned Release device build (warnings as errors) | Follow with `Tools/CI/scripts/check-device-app.sh .local/ci/app-builds/Release-device/DerivedData/Build/Products/Release-iphoneos/HostApp.app`. |
| `make extended` | Runs `fast`, extended probes, native harnesses, and Debug simulator/device builds | Requires a macOS engine prefix from `Tools/BuildRime`. |
| `make release` | Runs `extended`, `export-rimekit.py --check`, and Release simulator/device builds | Release candidate verification. |

## CI parity (`.github/workflows/ci.yml`)

Every pull request and push to `main` (excluding docs-only changes) runs these GitHub Actions jobs on `xcode-27`:

1. **`Lint`**: Installs `shellcheck` and runs `Tools/CI/ci.sh lint`.
2. **`Tests (packages)`**: Builds the pinned OpenCC localization converter (`bash Tools/CI/scripts/build-localization-opencc.sh`) and runs `Tools/CI/ci.sh packages`.
3. **`Tests (probes)`**: Runs `Tools/CI/ci.sh probes`.
4. **`Script Tests`**: Runs `Tools/CI/scripts/script-tests.sh`.
5. **`Build (Release, device)`**: Runs `Tools/CI/scripts/build-app.sh "Release" "device"` and `Tools/CI/scripts/check-device-app.sh ".local/ci/app-builds/Release-device/DerivedData/Build/Products/Release-iphoneos/HostApp.app"`.

## Guardrails

- Never edit `Packages/*/Vendored/` by hand.
- Keep `README.md`, `README.zh-CN.md`, `ARCHITECTURE.md`, `DEBUG.md`, and `CONTRIBUTING.md` local Markdown links valid (`Tests/ProjectStructure/test_documentation_links.py`).
- Do not bypass hooks (`--no-verify`) or suppress lint rules to make checks pass.
