# Contributing to Songyan

Thanks for helping. Songyan (松烟) is an iOS keyboard built on the RIME engine. This file covers setup, gates, and the project rules.

## Prerequisites

- macOS with full Xcode 27 or later (select it with `xcode-select` or `DEVELOPER_DIR`).
- Python 3.11 or later; the gates and helper scripts use only the standard library.
- For `make lint`: `shellcheck` (`brew install shellcheck`) and pinned `ruff` (used directly when the version matches `RUFF_VERSION` in [Tools/CI/ci.sh](Tools/CI/ci.sh), or through `uvx` or `pipx`). `swift-format` ships with Xcode.
- To run on a device under your own Apple team, create the git-ignored `Config/Local.xcconfig` and override any of `SONGYAN_BUNDLE_ID`, `SONGYAN_APP_GROUP` and `DEVELOPMENT_TEAM` from [Config/Identity.xcconfig](Config/Identity.xcconfig).
- The app runs on iOS 17.0 and later. The engine ships only an arm64 simulator slice, so the simulator needs an Apple silicon Mac. The prebuilt engine (`Packages/RimeBridge/Vendored/RimeKit.xcframework`) is committed, so building the app never compiles librime.
- To rebuild the engine: `Tools/BuildRime` (macOS) and `Tools/BuildRimeIOS` (iOS slices) build librime and its plugins from the sources pinned in `Tools/BuildRime/VERSIONS.env`; `Tools/BuildRimeIOS/scripts/43-build-rimekit.py` builds the XCFramework and `Tools/BuildRimeIOS/scripts/export-rimekit.py` installs it and records its checksums.
- To run on a simulator use `make sim-stage`. It signs ad hoc, so the App Group works without a developer account. Unsigned builds (`make build-simulator`, CI) carry no entitlements and must not be used to run the app. See [DEBUG.md](DEBUG.md).

## Repository layout

| Path | Content |
| --- | --- |
| `Apps/HostApp` | host app (scheme management, import, settings) |
| `Apps/KeyboardExtension` | keyboard extension |
| `Apps/SharedKeyboard` | sources compiled into both targets |
| `Packages/` | Swift packages (KeyboardCore, LayoutKit, CandidateKit, PackageManager, RimeBridge, ...) |
| `Tools/`, `Tests/` | CI scripts, engine build tooling, tests |

[ARCHITECTURE.md](ARCHITECTURE.md) is the index of modules, targets, dependencies, data flows and storage paths. Read it before changing a boundary.

## Gates

Run the gate that matches your change. CI runs `make lint`, `make ime-tests`, `make fixtures` (with `pyyaml`), `make fast`, `make grammar-window`, simulator XCTest suites (`script-tests`, `rimebridge-tests`), and an unsigned Release device build on every pull request (changes that touch only docs are skipped), and all of them must pass. The Debug device build runs when CI is started by hand and for every release.

| Command | Runs | Use it when |
| --- | --- | --- |
| `make fast` (or `make test`) | structure tests, Swift package tests, offline iOS probes (`test_*.py` and `extended_*.py`) | before every pull request |
| `make ime-tests` | standalone C++20 `songyan_ime` host tests ([test_songyan_ime.cc](Tools/BuildRimeIOS/tests/test_songyan_ime.cc)) | native `songyan_ime` C++ engine changes |
| `make fixtures` | built-in package schema and fixture static validator ([validate_fixtures.py](Tests/EngineFixtures/Builtin/validate_fixtures.py); pass `--require-yaml` with `pyyaml` for full YAML checks) | built-in schema, dictionary, or fixture changes |
| `make grammar-window` | plain and ASan+UBSan grammar-window bounds harness ([36-grammar-window-harness.sh](Tools/BuildRimeIOS/scripts/36-grammar-window-harness.sh)) | grammar validation or [rime_grammar_bounds.h](Tools/BuildRimeIOS/src/rime_grammar_bounds.h) changes |
| `make lint` | `swift-format lint --strict`, `shellcheck`, `ruff check` on tracked files | before every pull request; `make format` fixes most findings |
| `make structure` | only `Tests/ProjectStructure` | project file, identity, documentation or Info.plist changes |
| `make rimebridge-tests` | `RimeBridgeTests` in an arm64 iOS Simulator (`xcodebuild test`) | `Packages/RimeBridge` or engine bridge changes |
| `make extended` | `fast` plus native harnesses, unsigned Debug simulator and device builds, and simulator XCTest suites (`script-tests`, `rimebridge-tests`) | engine bridge, T9, grammar or build changes; native harnesses need a macOS engine prefix from `Tools/BuildRime` (see `NATIVE_ENGINE_ROOT` in [ci.sh](Tools/CI/ci.sh)) |
| `make release` | `extended` plus the installed-engine check and Release builds | release candidates |

If you cannot run a gate, say so in the pull request and list what remains unverified.

## Project rules

- Do not edit `Packages/*/Vendored/`. Engine artifacts are produced by [Tools/BuildRimeIOS](Tools/BuildRimeIOS); the slice checksums are recorded in [RimeKitArtifact.json](Packages/RimeBridge/RimeKitArtifact.json) and must not be changed by hand.
- Do not add `PackageManager` to the `KeyboardExtension` target.
- A new `Apps/SharedKeyboard/*.swift` file must be in both targets' Sources phase, exactly once each ([test_pbx_object_graph.py](Tests/ProjectStructure/test_pbx_object_graph.py) checks this).
- Each target keeps its own `PrivacyInfo.xcprivacy`; do not cross-reference them.
- Bundle ids, App Group, entitlements and `declaredGroupID` in `RimePaths.swift` must agree ([test_project_identity_consistency.py](Tests/ProjectStructure/test_project_identity_consistency.py)); change them through `Config/Identity.xcconfig`.
- The engine is a process-wide singleton. Create, start and destroy it only through `EngineOwnershipCoordinator` and `EngineOpQueue`; never add a parallel instance.
- Engine operations run on the serial engine queue. Reads of `active.json`, layouts and appearance go through `KeyboardResourceReadQueue`; no synchronous disk reads on the main thread.
- The keyboard extension itself does not initiate network requests. The only code in it that goes online is a script the user added and ran, and only the hosts its confirmation page lists; the extension's Rime, layout and UI code stay offline. A networking script still needs Full Access, and its request goes through the host callback (URLSession) rather than the script engine.
- The engine is not the only native module. The P10 script runtime — pinned QuickJS-ng plus the shared C bridge in [Tools/Script](Tools/Script) — is compiled into the keyboard extension and into `HostApp` for the in-app try box, and is still only used inside those two processes. Do not load it in a third process or add a second JavaScript parser; the C header is the single contract.
- Script capabilities have a gate. A new capability must be implementable on both platforms, come with new shared cases in [Tools/Script/tests](Tools/Script/tests) that both ends run, and be written into the interface version; a capability only one platform can implement belongs in that platform's Addon instead. Scripts get no references between scripts, no persistent storage, no UI drawing, no streaming output, no runtime parameters and no automatic updates.
- When a capability cannot be proven, fail closed and fall back to native Rime behavior. Do not fake success or show placeholder UI.
- Ranking and segmentation are the engine's job. The front end must not re-rank or re-segment candidates. The nine-key preedit shows letters for display only; commits always come from the engine.
- The recommended catalogue's archives are pinned to upstream commits with SHA-256 digests that match the Android catalogue; change an entry in both repositories together.
- Paths in `README.md`, `ARCHITECTURE.md`, `DEBUG.md` and this file must exist ([test_documentation_links.py](Tests/ProjectStructure/test_documentation_links.py)). When you add or move files, update the tables in [ARCHITECTURE.md](ARCHITECTURE.md).

## Interface text

- The interface lives in the String Catalogs under [Resources](Resources) and in each package that shows user-visible text, with Simplified Chinese as the source language. Every key also has Traditional Chinese (`zh-Hant`), Japanese (`ja`), and English (`en`) values marked translated. [test_string_catalogs.py](Tests/ProjectStructure/test_string_catalogs.py) checks that coverage, the format placeholders, that Japanese and English are not the Simplified text left unchanged, and that no new raw Chinese literal appears in production Swift outside a SwiftUI `Text`.
- `zh-Hant` values are never authored by hand: change `zh-Hans` and run [gen_zh_hant_strings.py](Tools/Localization/gen_zh_hant_strings.py). It converts with the pinned OpenCC 1.4.2 and the shipped `s2twp` data and the shared Taiwan wording table in [zh-Hant-overrides.json](Tools/Localization/zh-Hant-overrides.json); `--check` compares the committed catalogs. Japanese and English are written by hand. `make structure` runs the catalog gate.

## Code style

- Comments and identifiers are in English; match the surrounding style.
- Formatting follows [.swift-format](.swift-format) (4-space indent, 120 columns) and [.editorconfig](.editorconfig) (UTF-8, LF, final newline, no trailing whitespace; 2 spaces for shell, YAML and JSON). Python follows the ruff settings in [pyproject.toml](pyproject.toml). Run `make format` before committing and `make lint` to check.
- Keep changes focused. Add or update tests with the code they cover, and prefer behavior tests over tests that grep source text.

## Commits and pull requests

Use short conventional commits, for example `fix(candidates): keep reading row height stable`, `feat(layout): ...`, `refactor(...)`, `docs(...)`, `build(...)`, `test(...)`. Describe what changed and why in the pull request, and name the gates you ran.

A change users can notice adds one line under `## 未发布` in [CHANGELOG.md](CHANGELOG.md), in the same commit, in Chinese (新增, 改进, 修复) and the same entries in English (New, Improved, Fixed), one plain sentence each, using the names the app shows in that language. That section becomes the notes of the next release. Changes to tests, CI, refactoring or docs need no entry.

## Releases

`main` is the development branch. A release is an annotated tag on a commit of `main`:

```sh
git tag -s v0.2.0 -m "v0.2.0"
git push origin v0.2.0
```

[release.yml](.github/workflows/release.yml) then runs lint, tests and the Debug device build, builds the app with version `0.2.0` (the build number is the commit count), and publishes a GitHub Release with an ad-hoc signed IPA; its notes are the `## 0.2.0` section of [CHANGELOG.md](CHANGELOG.md), and a version without one is refused. A pre-release is published by running the Release workflow by hand on `main` (Actions → Release → Run workflow): it is named after the latest release plus the commit count, such as `0.2.0 (1234)`, and tagged `v0.2.0-1234`; its notes are the `## 未发布` section of the changelog. The IPA is meant for installers that re-sign it under your own Apple ID, such as AltStore or Sideloadly.

## Security

Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md), not in a public issue.

## License

Songyan is licensed under [GPL-3.0-only](LICENSE). By submitting a contribution, you agree that your contribution is licensed under the same terms and grant the copyright holder (Suzukaa-a) a perpetual, worldwide, royalty-free right to also distribute your contribution in official app store releases (including the Apple App Store and Google Play) and under authorized license exceptions. Third-party components and their licenses are listed in [Resources/Legal/ThirdPartyNotices.txt](Resources/Legal/ThirdPartyNotices.txt) (engine and shared data, also used by the Android app) and [Resources/Legal/ThirdPartyNotices-iOS.txt](Resources/Legal/ThirdPartyNotices-iOS.txt) (iOS-only components); do not add a dependency without updating the matching file.
