"""Exercise ScriptAddonCenter's metadata cache against the real ScriptAddonStore and
production ScriptAddonCenter.swift, counting scriptBytes reads and parseDeclarations calls.
"""

import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Swift")
class ScriptAddonCenterCacheTests(unittest.TestCase):
    def test_caches_parsed_declarations_and_invalidates_on_script_mutations(self):
        kit_dir = ROOT / "Packages/ScriptAddonKit/Sources/ScriptAddonKit"
        center_source = (ROOT / "Apps/HostApp/ScriptAddonCenter.swift").read_text(encoding="utf-8")
        self.assertIn("import ScriptAddonKit\n", center_source)
        store_source = (kit_dir / "ScriptAddonStore.swift").read_text(encoding="utf-8")
        read_line = "        return try Data(contentsOf: scriptURL(id: id))"
        self.assertIn(read_line, store_source)

        with scratch_directory("script-addon-center-cache") as directory:
            center_copy = directory / "ScriptAddonCenter.swift"
            center_copy.write_text(
                center_source.replace("import ScriptAddonKit\n", ""), encoding="utf-8"
            )
            store_copy = directory / "ScriptAddonStore.swift"
            store_copy.write_text(
                store_source.replace(
                    read_line,
                    "        ProbeCounters.scriptBytesReads += 1\n" + read_line,
                    1,
                ),
                encoding="utf-8",
            )
            probe_file = directory / "Probe.swift"
            probe_file.write_text(PROBE_SOURCE, encoding="utf-8")

            sources = [
                *[p for p in sorted(kit_dir.glob("*.swift")) if p.name != "ScriptAddonStore.swift"],
                store_copy,
                center_copy,
                probe_file,
            ]
            binary = compile_swift(directory, sources, library=True)
            runtime = directory / "runtime"
            runtime.mkdir()
            print(run([str(binary), str(runtime)]), end="")


PROBE_SOURCE = r'''
import Foundation
import OSLog

enum ProbeCounters {
    static var scriptBytesReads = 0
    static var parseDeclarationsCalls = 0

    static func reset() {
        scriptBytesReads = 0
        parseDeclarationsCalls = 0
    }
}

extension Logger {
    static let scriptAddon = Logger(subsystem: "probe", category: "script")
}

enum KeyboardRecipeStore {
    static let groupID = "probe.group"
    static func sharedContainerURL() -> URL? { nil }
}

let SONGYAN_SCRIPT_SHIPPED_SOURCE_BYTES: UInt32 = 262_144
let SONGYAN_SCRIPT_SHIPPED_INPUT_TEXT_BYTES: UInt32 = 65_536
let SONGYAN_SCRIPT_SHIPPED_HEAP_BYTES: UInt32 = 8_388_608
let SONGYAN_SCRIPT_SHIPPED_DURATION_MS: UInt32 = 30_000
let SONGYAN_SCRIPT_SHIPPED_COMPUTE_MS: UInt32 = 4_000
let SONGYAN_SCRIPT_SHIPPED_REQUEST_COUNT: UInt32 = 4
let SONGYAN_SCRIPT_SHIPPED_RESPONSE_BYTES: UInt32 = 65_536

struct ScriptAddonBridge: Sendable {
    enum BridgeError: Error, Equatable {
        case invalidConfiguration
        case header(message: String, line: Int)
        case runtime(message: String, line: Int)
        case cancelled
    }

    final class RunCancellation: @unchecked Sendable {
        func cancel() {}
    }

    struct TryRunResult: Equatable {
        var outputs: [String]
        var logs: [String]
        var failure: ScriptAddonFailure?
    }

    func parseDeclarations(source: Data) throws -> ScriptDeclarations {
        ProbeCounters.parseDeclarationsCalls += 1
        guard let text = String(data: source, encoding: .utf8) else {
            throw BridgeError.header(message: "invalid utf8", line: 1)
        }
        var apiVersion: Int?
        var name: String?
        var summary: String?
        var connectHosts: [String] = []
        var needsAudio = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("//") else { break }
            let comment = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if comment.hasPrefix("@api ") {
                apiVersion = Int(comment.dropFirst(5).trimmingCharacters(in: .whitespaces))
            } else if comment.hasPrefix("@name ") {
                name = String(comment.dropFirst(6).trimmingCharacters(in: .whitespaces))
            } else if comment.hasPrefix("@summary ") {
                summary = String(comment.dropFirst(9).trimmingCharacters(in: .whitespaces))
            } else if comment.hasPrefix("@connect ") {
                connectHosts.append(
                    String(comment.dropFirst(9).trimmingCharacters(in: .whitespaces)).lowercased())
            } else if comment == "@input audio" {
                needsAudio = true
            }
        }
        guard let apiVersion, let name else {
            throw BridgeError.header(message: "missing header", line: 1)
        }
        return ScriptDeclarations(
            apiVersion: apiVersion, name: name, summary: summary, connectHosts: connectHosts,
            settings: [], secrets: [], needsAudio: needsAudio)
    }

    func tryRun(
        source: Data, inputText: String?, settingsJSON: String?, limits: ScriptAddonLimits,
        cancellation: RunCancellation? = nil, onLog: @Sendable (String) -> Void
    ) throws -> TryRunResult {
        TryRunResult(outputs: [inputText ?? ""], logs: [], failure: nil)
    }
}

final class MemorySecretStore: ScriptSecretStore, @unchecked Sendable {
    private var values: [String: String] = [:]

    func setSecret(_ value: String, for key: String, scriptID: String) throws {
        values["\(scriptID).\(key)"] = value
    }

    func secret(for key: String, scriptID: String) throws -> String? {
        values["\(scriptID).\(key)"]
    }

    func deleteSecret(for key: String, scriptID: String) throws {
        values.removeValue(forKey: "\(scriptID).\(key)")
    }

    func deleteAllSecrets(scriptID: String) throws {
        values = values.filter { !$0.key.hasPrefix("\(scriptID).") }
    }
}

func makeScript(name: String, summary: String = "Summary", connect: String? = nil, audio: Bool = false) -> Data {
    var lines = ["// @api 1", "// @name \(name)", "// @summary \(summary)"]
    if let connect { lines.append("// @connect \(connect)") }
    if audio { lines.append("// @input audio") }
    lines.append("export default async ({ text }) => text;")
    return Data(lines.joined(separator: "\n").utf8)
}

@main
struct Probe {
    @MainActor
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let center = ScriptAddonCenter(root: root, secrets: MemorySecretStore())

        // Stage and confirm two scripts.
        precondition(center.stage(source: makeScript(name: "Alpha", summary: "First")))
        center.confirm(center.pending!, settings: [:], secretValues: [:])
        precondition(center.stage(source: makeScript(name: "Beta", summary: "Second", audio: true)))
        center.confirm(center.pending!, settings: [:], secretValues: [:])
        precondition(center.addons.count == 2)

        // 1. Repeated queries after reload() read and parse each script at most once.
        center.reload()
        ProbeCounters.reset()

        for _ in 0..<12 {
            for addon in center.addons {
                _ = try center.declarations(for: addon.state.id)
                _ = center.needsReconfirmation(addon)
                _ = center.isAvailable(addon)
                _ = center.availabilityNote(addon)
            }
        }
        precondition(
            ProbeCounters.scriptBytesReads == 2,
            "expected 2 scriptBytes reads, got \(ProbeCounters.scriptBytesReads)")
        precondition(
            ProbeCounters.parseDeclarationsCalls == 2,
            "expected 2 parseDeclarations calls, got \(ProbeCounters.parseDeclarationsCalls)")
        precondition(!center.needsReconfirmation(center.addons[0]))
        precondition(center.availabilityNote(center.addons[0]) == nil)
        precondition(center.availabilityNote(center.addons[1]) != nil)

        // 2. State-only mutations (setEnabled, reorder, saveSettings, reconfirm) do not re-read scripts.
        ProbeCounters.reset()
        center.setEnabled(false, addon: center.addons[0])
        center.reorder(from: IndexSet(integer: 0), to: 2)
        center.saveSettings(addon: center.addons[0], settings: ["k": "v"], secrets: [:])
        center.reconfirm(addon: center.addons[0])
        for addon in center.addons {
            _ = try center.declarations(for: addon.state.id)
            _ = center.needsReconfirmation(addon)
            _ = center.availabilityNote(addon)
        }
        precondition(
            ProbeCounters.scriptBytesReads == 0,
            "state-only mutations must not read script.js, got \(ProbeCounters.scriptBytesReads)")
        precondition(
            ProbeCounters.parseDeclarationsCalls == 0,
            "state-only mutations must not re-parse declarations, got \(ProbeCounters.parseDeclarationsCalls)")

        // 3. saveEdited with unchanged declarations evicts cache and refreshes on next read.
        let alpha = center.addons.first { (try? center.declarations(for: $0.state.id).name) == "Alpha" }!
        let editedBody = Data((String(decoding: makeScript(name: "Alpha", summary: "First"), as: UTF8.self) + "\n// edited\n").utf8)
        ProbeCounters.reset()
        center.saveEdited(addon: alpha, source: editedBody)
        // saveEdited parses the incoming buffer once; subsequent query must re-read from disk once.
        precondition(ProbeCounters.scriptBytesReads == 0)
        precondition(ProbeCounters.parseDeclarationsCalls == 1)
        _ = try center.declarations(for: alpha.state.id)
        precondition(ProbeCounters.scriptBytesReads == 1)
        precondition(ProbeCounters.parseDeclarationsCalls == 2)

        // 4. External on-disk edit is detected after reload() (default invalidatingScripts: true).
        let changedOnDisk = makeScript(name: "Alpha", summary: "First", connect: "evil.example.com")
        try changedOnDisk.write(to: alpha.scriptURL)
        center.reload()
        ProbeCounters.reset()
        let reloadedAlpha = center.addons.first { $0.state.id == alpha.state.id }!
        precondition(center.needsReconfirmation(reloadedAlpha), "external edit must trigger reconfirmation")
        precondition(ProbeCounters.scriptBytesReads == 1)
        precondition(ProbeCounters.parseDeclarationsCalls == 1)

        // Reconfirming clears the warning without re-reading script.js.
        ProbeCounters.reset()
        center.reconfirm(addon: reloadedAlpha)
        let confirmedAlpha = center.addons.first { $0.state.id == alpha.state.id }!
        precondition(!center.needsReconfirmation(confirmedAlpha))
        precondition(ProbeCounters.scriptBytesReads == 0)
        precondition(ProbeCounters.parseDeclarationsCalls == 0)

        // 5. Malformed script.js is never cached: declarations throws and needsReconfirmation returns true.
        try Data("not a valid header".utf8).write(to: reloadedAlpha.scriptURL)
        center.reload()
        ProbeCounters.reset()
        let brokenAlpha = center.addons.first { $0.state.id == alpha.state.id }!
        precondition(center.needsReconfirmation(brokenAlpha))
        precondition((try? center.declarations(for: brokenAlpha.state.id)) == nil)
        precondition(ProbeCounters.scriptBytesReads == 2, "failures must not be cached")
        precondition(ProbeCounters.parseDeclarationsCalls == 2, "failures must not be cached")

        // 6. Deleting an addon evicts it and removes it from addons.
        center.delete(addon: brokenAlpha)
        precondition(center.addons.count == 1)
        precondition((try? center.declarations(for: brokenAlpha.state.id)) == nil)

        print("ok script-addon-center-cache")
    }
}
'''


if __name__ == "__main__":
    unittest.main()
