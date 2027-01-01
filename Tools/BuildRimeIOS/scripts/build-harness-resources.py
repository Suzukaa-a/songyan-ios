#!/usr/bin/env python3
"""Compile actual Hans package catalogs for flat native harnesses.

Usage: build-harness-resources.py OUTPUT_DIRECTORY [--backend]
"""
import json
import pathlib
import plistlib
import subprocess
import sys

root = pathlib.Path(__file__).resolve().parents[3]
out = pathlib.Path(sys.argv[1]).resolve()
bundle = out / "HarnessResources.bundle"
bundle.mkdir(parents=True, exist_ok=True)
(bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleDevelopmentRegion": "zh-Hans"}))
strings = {}
for catalog in sorted((root / "Packages").glob("*/Sources/*/Resources/*.xcstrings")):
    for key, entry in json.loads(catalog.read_text())["strings"].items():
        source = entry.get("localizations", {}).get("zh-Hans")
        if source:
            strings[key] = {"localizations": {"zh-Hans": source}}
catalog = out / "HarnessResources.xcstrings"
catalog.write_text(json.dumps({"sourceLanguage": "zh-Hans", "strings": strings, "version": "1.0"}))
subprocess.run(["xcrun", "xcstringstool", "compile", str(catalog), "--output-directory", str(bundle)], check=True)
(out / "HarnessResources.swift").write_text(
    "import Foundation\nextension Bundle { static let module = Bundle(path: "
    + json.dumps(str(bundle)) + ")! }\n")

if "--backend" in sys.argv[2:]:
    # The standalone probes link one module and have no App Group. Use the
    # real serial queue without ever opening a developer's installed models.
    keyboard = root / "Apps/SharedKeyboard"
    sources = [
        *sorted((root / "Packages/KeyboardCore/Sources/KeyboardCore").rglob("*.swift")),
        *sorted((root / "Packages/RimeBridge/Sources/RimeBridge").glob("*.swift")),
        keyboard / "RimeBackend.swift",
        keyboard / "KeyboardLog.swift",
        keyboard / "OptionStore.swift",
        keyboard / "EngineOpQueue.swift",
    ]
    for source in sources:
        text = source.read_text().replace("import KeyboardCore\n", "").replace("import RimeBridge\n", "")
        (out / source.name).write_text(text)
    (out / "HarnessStorage.swift").write_text("""import Foundation
enum RimePaths {
    static func neuralModelsDirectory() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("NeuralModels")
    }
}
public enum GrammarRuntimeReceiptStore {
    public struct Context {}
    public static func record(context: Context, sourceSchemaID: String,
                              runtimeSchemaID: String, loadedLanguage: String?) throws {}
}
""")
