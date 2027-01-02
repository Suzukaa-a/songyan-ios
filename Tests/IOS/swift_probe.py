"""Shared compiler and scratch lifecycle for production-source Swift probes."""
import fcntl
import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile
from contextlib import contextmanager
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "Packages/KeyboardCore/Sources/KeyboardCore"


def section(text, start, end):
    begin = text.index(start)
    return text[begin:text.index(end, begin + len(start))]


def type_sources(directory, stem):
    """`Stem.swift` and its `Stem+*.swift` extension files, main file first."""
    return [directory / f"{stem}.swift", *sorted(directory.glob(f"{stem}+*.swift"))]


def type_source_text(directory, stem):
    return "\n".join(path.read_text(encoding="utf-8") for path in type_sources(directory, stem))


def kana_surface_contract(directory):
    """The kana surface's plain view-action contract, copied from its production view file.

    The controller stores the queued navigation callback typed by `Kana12ViewAction`, so a probe
    that compiles the controller without SwiftUI still needs the two value enums the surface
    declares. They are pure values, so the declarations themselves are the fixture.
    """
    view = (ROOT / "Apps/SharedKeyboard/Kana12KeyboardView.swift").read_text(encoding="utf-8")
    contract = section(view, "/// A flick direction on a kana key.", "/// One kana key of the 4x3 grid")
    target = directory / "Kana12SurfaceContract.swift"
    target.write_text(contract, encoding="utf-8")
    return target


def controller_sources(directory):
    """Every production KeyboardController file, with UIKit swapped for the macOS QuartzCore seam."""
    # The macOS probes use the production rail and snapshot types directly.
    # The remaining RimeBridge sources link the iOS-only RimeKit XCFramework.
    paths = [ROOT / "Packages/RimeBridge/Sources/RimeBridge/NativeImeCoordinator.swift"]
    for source in type_sources(ROOT / "Apps/SharedKeyboard", "KeyboardController"):
        target = directory / source.name
        contents = source.read_text(encoding="utf-8").replace("import UIKit", "import QuartzCore")
        contents = contents.replace("import QuickContentKit", "").replace("import RimeBridge", "")
        target.write_text(contents, encoding="utf-8")
        paths.append(target)
    paths.append(kana_surface_contract(directory))
    paths.extend((ROOT / "Packages/QuickContentKit/Sources/QuickContentKit").rglob("*.swift"))
    paths.append(production_modules() / "SourceResources.swift")
    return paths


def swift_environment():
    env = dict(os.environ)
    if "DEVELOPER_DIR" not in env and env.get("XCODE_DEV_DIR"):
        env["DEVELOPER_DIR"] = env["XCODE_DEV_DIR"]
    return env


@contextmanager
def scratch_directory(prefix):
    scratch = ROOT / ".scratch"
    scratch.mkdir(exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix=prefix + "-", dir=scratch))
    try:
        yield directory
    finally:
        # macOS 15+ ships /usr/bin/trash; starting the Swift interpreter instead costs about a
        # second per probe.
        if Path("/usr/bin/trash").exists():
            command = ["/usr/bin/trash", str(directory)]
        else:
            command = [
                "swift", "-e",
                "import Foundation; var destination: NSURL?; try FileManager.default.trashItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), resultingItemURL: &destination)",
                str(directory),
            ]
        subprocess.run(command, check=True, capture_output=True)


def run(command, **kwargs):
    if os.environ.get("CI_SWIFTPM_DISABLE_SANDBOX") == "1" and list(command[:2]) == ["xcrun", "swiftc"]:
        command = [*command[:2], "-disable-sandbox", *command[2:]]
    result = subprocess.run(command, capture_output=True, text=True,
                            env=swift_environment(), timeout=180, **kwargs)
    if result.returncode:
        raise AssertionError(
            f"Command failed ({result.returncode}): {' '.join(map(str, command))}\n"
            + result.stdout + result.stderr)
    return result.stdout


def run_rime_bridge_swiftpm_tests(
    test_case,
    *,
    prefix,
    package_name,
    source_files,
    test_files,
    expected_test_class,
    summary_label,
    build_guard_name="PureFormatBuildGuard.swift",
    build_guard_error="The pure format gate must not import RimeKit",
    no_tests_message=None,
    missing_class_message=None,
):
    with scratch_directory(prefix) as directory:
        source = directory / "Sources/RimeBridge"
        tests = directory / "Tests/RimeBridgeTests"
        source.mkdir(parents=True)
        tests.mkdir(parents=True)
        for filename in source_files:
            shutil.copyfile(
                ROOT / "Packages/RimeBridge/Sources/RimeBridge" / filename,
                source / filename,
            )
        for filename in test_files:
            shutil.copyfile(
                ROOT / "Packages/RimeBridge/Tests/RimeBridgeTests" / filename,
                tests / filename,
            )
        (source / build_guard_name).write_text(
            f'#if canImport(RimeKit)\n#error("{build_guard_error}")\n#endif\n',
            encoding="utf-8",
        )
        (directory / "Package.swift").write_text(
            f"""// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "{package_name}",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "RimeBridge"),
        .testTarget(name: "RimeBridgeTests", dependencies: ["RimeBridge"]),
    ]
)
""",
            encoding="utf-8",
        )
        command = [
            "xcrun", "swift", "test", "--package-path", str(directory),
            "--scratch-path", str(directory / "build"),
            "--cache-path", str(directory / "cache"),
            "--config-path", str(directory / "configuration"),
            "--security-path", str(directory / "security"),
            "--manifest-cache", "local", "--disable-dependency-cache",
            "--disable-automatic-resolution", "--jobs", os.environ.get("SWIFT_TEST_JOBS", "4"),
        ]
        if os.environ.get("CI_SWIFTPM_DISABLE_SANDBOX") == "1":
            command.append("--disable-sandbox")
        environment = swift_environment()
        environment["CLANG_MODULE_CACHE_PATH"] = str(directory / "module-cache")
        temporary = directory / "temporary"
        temporary.mkdir()
        environment["TMPDIR"] = str(temporary) + os.sep
        discovery = subprocess.run([*command, "list"], capture_output=True, text=True,
                                   env=environment, timeout=180)
        discovery_output = discovery.stdout + discovery.stderr
        test_case.assertEqual(discovery.returncode, 0, discovery_output)
        discovered = re.findall(
            r"^RimeBridgeTests\.([A-Za-z_][A-Za-z0-9_]*)/(test[A-Za-z0-9_]+)$",
            discovery.stdout, flags=re.MULTILINE,
        )
        empty_message = no_tests_message or f"No {summary_label} tests were discovered"
        test_case.assertTrue(discovered, f"{empty_message}\n" + discovery_output)
        test_case.assertEqual(len(set(discovered)), len(discovered), discovery_output)
        classes = {name for name, _ in discovered}
        missing_message = missing_class_message or f"{expected_test_class} must be discovered"
        test_case.assertIn(expected_test_class, classes, f"{missing_message}\n" + discovery_output)
        result = subprocess.run([*command, "--skip-build"], capture_output=True, text=True,
                                env=environment, timeout=180)
        output = result.stdout + result.stderr
        test_case.assertEqual(result.returncode, 0, output)
        # Darwin SwiftPM does not consistently implement --xunit-output for XCTest.
        passed = re.findall(
            r"^Test Case '-\[RimeBridgeTests\.([A-Za-z_][A-Za-z0-9_]*) (test[A-Za-z0-9_]+)\]' passed \(",
            output, flags=re.MULTILINE,
        )
        test_case.assertEqual(len(passed), len(discovered), "Not all discovered tests passed\n" + output)
        test_case.assertEqual(len(set(passed)), len(passed), "Duplicate test execution\n" + output)
        test_case.assertEqual(set(passed), set(discovered), "Test discovery/execution mismatch\n" + output)
        test_case.assertIn(f"Executed {len(discovered)} tests, with 0 failures (0 unexpected)", output)
        print(f"Verified {len(discovered)} real {summary_label} tests across {len(classes)} suites")
        print(output, end="" if output.endswith("\n") else "\n")


MODULES = (("KeyboardCore", ()), ("LayoutKit", ()), ("QuickContentKit", ()),
           ("CandidateKit", ("KeyboardCore", "LayoutKit")))
# Packages match their Package.swift (Swift 6); probe mains stay Swift 5 for their global test doubles.
MODULE_FLAGS = ("-swift-version", "6", "-parse-as-library", "-emit-library", "-emit-module")


@lru_cache(maxsize=1)
def toolchain_identity():
    # Versions/builds detect Xcode upgrades at the same path. Keep the resolved
    # compiler and SDK paths too: module imports and #filePath depend on paths.
    return {
        "compiler": run(["xcrun", "--find", "swiftc"]).strip(),
        "version": run(["xcrun", "swiftc", "-version"]),
        "sdk": run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).strip(),
        "sdkVersion": run(["xcrun", "--sdk", "macosx", "--show-sdk-version"]).strip(),
        "sdkBuild": run(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"]).strip(),
        "architecture": platform.machine(),
    }


def module_cache_key(sources, identity, environment):
    inputs = {
        "implementation": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "toolchain": identity,
        "flags": MODULE_FLAGS,
        "modules": MODULES,
        "environment": {name: environment.get(name, "") for name in
                        ("DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS", "SWIFT_EXEC", "PATH",
                         "CI_SWIFTPM_DISABLE_SANDBOX")},
        "sources": [(str(path), hashlib.sha256(content).hexdigest())
                    for path, content in sources],
    }
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def module_artifacts():
    return [f"{name}{suffix}" if suffix != ".dylib" else f"lib{name}.dylib"
            for name, _ in MODULES
            for suffix in (".swiftmodule", ".swiftdoc", ".swiftsourceinfo", ".dylib")]


def module_cache_is_valid(directory):
    try:
        recorded = json.loads((directory / "complete.json").read_text())
        expected = module_artifacts()
        return (set(recorded) == set(expected)
                and all(hashlib.sha256((directory / name).read_bytes()).hexdigest() == recorded[name]
                        for name in expected))
    except (OSError, ValueError, TypeError):
        return False


def module_sources():
    paths = {path for name, _ in MODULES
             for path in (ROOT / f"Packages/{name}/Sources/{name}").rglob("*.swift")}
    paths.update((ROOT / "Packages").glob("*/Sources/*/Resources/*.xcstrings"))
    return [(path, path.read_bytes()) for path in sorted(paths)]


def production_modules():
    """Reuse exact production modules; every caller still builds/runs its probe."""
    sources = module_sources()
    identity = toolchain_identity()
    key = module_cache_key(sources, identity, swift_environment())
    directory = ROOT / ".local/swift-probes/modules" / key
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / "build.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if module_sources() != sources:
            raise AssertionError("Production module sources changed while waiting for the build lock; rerun the gate")
        if module_cache_is_valid(directory):
            return directory
        # Never leave a success marker for a failed/partial rebuild.
        marker = directory / "complete.json"
        marker.unlink(missing_ok=True)
        for name, dependencies in MODULES:
            paths = [path for path, _ in sources
                     if path.suffix == ".swift" and path.is_relative_to(ROOT / f"Packages/{name}/Sources/{name}")]
            catalogs = [path for path, _ in sources
                        if path.suffix == ".xcstrings" and path.is_relative_to(ROOT / f"Packages/{name}/Sources/{name}")]
            if catalogs:
                bundle = directory / f"{name}.bundle"
                bundle.mkdir(exist_ok=True)
                (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleDevelopmentRegion": "zh-Hans"}))
                for catalog in catalogs:
                    run(["xcrun", "xcstringstool", "compile", str(catalog), "--output-directory", str(bundle)])
                accessor = directory / f"{name}-resources.swift"
                accessor.write_text(
                    "import Foundation\nextension Bundle { static let module = Bundle(path: "
                    + json.dumps(str(bundle)) + ")! }\n")
                paths.append(accessor)
            run(["xcrun", "swiftc", *MODULE_FLAGS, "-module-name", name,
                 "-sdk", identity["sdk"], "-I", str(directory), "-L", str(directory),
                 "-module-cache-path", str(directory / "module-cache"),
                 *[f"-l{dependency}" for dependency in dependencies], *map(str, paths),
                 "-emit-module-path", str(directory / f"{name}.swiftmodule"),
                 "-o", str(directory / f"lib{name}.dylib")])
        # Inline host probes share one compilation unit, so their package keys share one bundle.
        # Their assertions use the source language; localized-package tests exercise other locales.
        source_bundle = directory / "SourceResources.bundle"
        source_bundle.mkdir(exist_ok=True)
        (source_bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleDevelopmentRegion": "zh-Hans"}))
        strings = {}
        for path, content in sources:
            if path.suffix != ".xcstrings":
                continue
            for key, entry in json.loads(content)["strings"].items():
                strings[key] = {"localizations": {"zh-Hans": entry["localizations"]["zh-Hans"]}}
        catalog_directory = directory / "source-resources"
        catalog_directory.mkdir(exist_ok=True)
        catalog = catalog_directory / "Localizable.xcstrings"
        catalog.write_text(json.dumps({"sourceLanguage": "zh-Hans", "strings": strings, "version": "1.0"}))
        run(["xcrun", "xcstringstool", "compile", str(catalog), "--output-directory", str(source_bundle)])
        (directory / "SourceResources.swift").write_text(
            "import Foundation\nextension Bundle { static let module = Bundle(path: "
            + json.dumps(str(source_bundle)) + ")! }\n")
        if module_sources() != sources:
            raise AssertionError("Production module sources changed during compilation; rerun the gate")
        hashes = {name: hashlib.sha256((directory / name).read_bytes()).hexdigest()
                  for name in module_artifacts()}
        temporary = directory / "complete.json.tmp"
        temporary.write_text(json.dumps(hashes, sort_keys=True) + "\n")
        temporary.replace(marker)
    return directory


def compile_swift(directory, sources, *, library=False, dependencies=()):
    sources = list(sources)
    text = "\n".join(Path(path).read_text() for path in sources)
    for package, helper in (("PackageManager", "PackageText"), ("QuickContentKit", "QuickContentText"), ("RimeBridge", "RimeText")):
        helper_source = ROOT / f"Packages/{package}/Sources/{package}/{helper}.swift"
        if f"{helper}." in text and f"enum {helper}" not in text and helper_source not in sources:
            sources.append(helper_source)
            text += helper_source.read_text()
    if ".module" in text and "extension Bundle" not in text:
        sources.append(production_modules() / "SourceResources.swift")
    binary = directory / "probe"
    flags = ["-parse-as-library"] if library else []
    if dependencies:
        modules = production_modules()
        flags += ["-I", str(modules), "-L", str(modules),
                  *[f"-l{name}" for name in dependencies],
                  "-Xlinker", "-rpath", "-Xlinker", str(modules)]
    run(["xcrun", "swiftc", "-swift-version", "5", *flags,
         *map(str, sources), "-o", str(binary)])
    return binary


def run_swift(module, checks, *, prefix, library=False, dependencies=()):
    with scratch_directory(prefix) as directory:
        source = directory / "Production.swift"
        main = directory / ("Probe.swift" if library else "main.swift")
        source.write_text(module, encoding="utf-8")
        main.write_text(checks, encoding="utf-8")
        binary = compile_swift(directory, [source, main], library=library, dependencies=dependencies)
        runtime = directory / "runtime"
        runtime.mkdir()
        return run([str(binary), str(runtime)])


def without_imports(text):
    return "".join(line for line in text.splitlines(keepends=True) if not line.startswith("import "))


def recipe_store_source():
    shared = ROOT / "Apps/SharedKeyboard"
    paths = (shared / "RimePaths.swift").read_text()
    engine_types = (CORE / "Engine/EngineTypes.swift").read_text()
    declarations = [
        (CORE / "Layout/KeyboardLayout.swift").read_text().split("// MARK: - Key actions and keycaps", 1)[0],
        section(engine_types, "public struct KeyboardSchemaDescriptor",
                "\npublic struct KeyboardSelectionChange"),
    ]
    for path in [
        "Engine/SchemaKeyProfile.swift", "Engine/KeyboardResourceSet.swift", "Support/GrammarModelPath.swift",
        "Engine/PublishedKeyboard.swift", "Engine/PublishedKeyboardRoster.swift",
        "Engine/KeyboardPublicationSource.swift", "Engine/UserKeyboardPublicationTransaction.swift",
        "Support/InterfacePunctuation.swift", "Support/UserTerminology.swift", "Support/RefreshCoordination.swift",
        "Support/BoundedFileRead.swift", "Support/ProductionInputAvailability.swift",
        "Engine/KeyboardRouteIdentity.swift", "Support/InputLanguage.swift",
        "Support/OtherPackageKeyboard.swift", "Support/AppGroupResolution.swift",
    ]:
        declarations.append((CORE / path).read_text())
    declarations.append(section(paths, "extension KeyboardRecipeStore {", "\n// MARK: - DIY"))
    for name in ["KeyboardRecipeStore.swift", "KeyboardRecipeStore+Publication.swift",
                 "GrammarRuntimeReceiptStore.swift", "EngineOpQueue.swift"]:
        declarations.append(without_imports((shared / name).read_text()))
    declarations.append((ROOT / "Apps/SharedKeyboard/KeyboardLog.swift").read_text().replace("import OSLog\n", ""))
    shim = (ROOT / "Tests/IOS/Fixtures/RimeConfigShim.swift").read_text()
    return "import Foundation\nimport CryptoKit\nimport OSLog\n" + shim + "\n" + "\n".join(declarations)
