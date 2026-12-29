import Darwin
import ScriptAddonKit
import XCTest

// The shared contract and runner are compiled into this bundle from Tools/Script/src. main.c is
// compiled with -Dmain=songyan_script_cli_main, so the exact command-line path used on macOS is
// callable here; the tests feed it the same arguments the shell runners do and compare its bytes.
@_silgen_name("songyan_script_cli_main")
private func scriptCLIMain(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

final class ScriptContractTests: XCTestCase {
    private var resourceRoot: URL!
    private var scratch: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        resourceRoot = try XCTUnwrap(Bundle(for: Self.self).resourceURL)
        scratch = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ScriptContractTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        try super.tearDownWithError()
    }

    /// Runs the shared command-line entry in this process and returns its exit code and stdout.
    private func runCLI(_ arguments: [String]) throws -> (status: Int32, output: Data) {
        // argv[0] is the program name, as in a real process; the subcommand starts at argv[1].
        let arguments = ["songyan-script"] + arguments
        let outputURL = scratch.appendingPathComponent("stdout-\(UUID().uuidString).json")
        XCTAssertTrue(FileManager.default.createFile(atPath: outputURL.path, contents: nil))
        let descriptor = open(outputURL.path, O_WRONLY | O_TRUNC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let saved = dup(STDOUT_FILENO)
        XCTAssertGreaterThanOrEqual(saved, 0)
        dup2(descriptor, STDOUT_FILENO)
        close(descriptor)
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        let status = argv.withUnsafeMutableBufferPointer { buffer in
            scriptCLIMain(Int32(arguments.count), buffer.baseAddress)
        }
        fflush(stdout)
        dup2(saved, STDOUT_FILENO)
        close(saved)
        for pointer in argv where pointer != nil { free(pointer) }
        return (status, (try? Data(contentsOf: outputURL)) ?? Data())
    }

    private func caseDirectories(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func readText(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func expect(
        name: String, expected: Data, expectedStatus: Int32, actualStatus: Int32,
        actualOutput: Data, failures: inout [String]
    ) {
        if actualStatus != expectedStatus {
            failures.append("\(name): exit \(actualStatus), expected \(expectedStatus)")
            return
        }
        if actualOutput != expected {
            let actualText = String(data: actualOutput, encoding: .utf8) ?? "<non UTF-8>"
            let expectedText = String(data: expected, encoding: .utf8) ?? "<non UTF-8>"
            failures.append("\(name): output differs\n--- expected\n\(expectedText)\n--- actual\n\(actualText)")
        }
    }

    private func expectedStatus(for expected: Data) -> Int32 {
        if expected.range(of: Data("\"cliError\"".utf8)) != nil { return 64 }
        if expected.range(of: Data("\"ok\": false".utf8)) != nil { return 1 }
        return 0
    }

    func testContractCasesMatchSharedExpectations() throws {
        let cases = try caseDirectories(in: resourceRoot.appendingPathComponent("tests/cases"))
        // Pinned to the shared directory, like the Android runner: a sync that silently drops case
        // folders must fail here instead of staying green with fewer checks.
        XCTAssertEqual(cases.count, 39, "contract case count must match Tools/Script/tests/cases")
        var failures: [String] = []
        for caseURL in cases {
            let name = caseURL.lastPathComponent
            var script = caseURL.appendingPathComponent("script.js")
            if !FileManager.default.fileExists(atPath: script.path) {
                script = resourceRoot.appendingPathComponent("examples/\(name).js")
            }
            let capabilities = readText(caseURL.appendingPathComponent("capabilities.txt")) ?? "text"
            let result = try runCLI(["header", "--script", script.path, "--capabilities", capabilities])
            let expected = try Data(contentsOf: caseURL.appendingPathComponent("expected.json"))
            expect(
                name: name, expected: expected, expectedStatus: expectedStatus(for: expected),
                actualStatus: result.status, actualOutput: result.output, failures: &failures)
        }
        print("contract cases: \(cases.count). (shared Tools/Script/tests/cases)")
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    private func executionArguments(for caseURL: URL) throws -> [String] {
        let name = caseURL.lastPathComponent
        var arguments = ["run"]
        let scriptsFile = caseURL.appendingPathComponent("scripts.txt")
        if FileManager.default.fileExists(atPath: scriptsFile.path) {
            let relatives = try String(contentsOf: scriptsFile, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            for relative in relatives {
                arguments += ["--script", caseURL.appendingPathComponent(relative).path]
            }
        } else {
            var script = caseURL.appendingPathComponent("script.js")
            if !FileManager.default.fileExists(atPath: script.path) {
                script = resourceRoot.appendingPathComponent("examples/\(name).js")
            }
            arguments += ["--script", script.path]
        }
        let optionalFiles: [(String, String)] = [
            ("input.txt", "--text-file"),
            ("settings.json", "--settings-file"),
            ("fetch.txt", "--fetch"),
        ]
        for (file, flag) in optionalFiles {
            let url = caseURL.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) { arguments += [flag, url.path] }
        }
        if let logLimit = readText(caseURL.appendingPathComponent("logLimit.txt")) {
            arguments += ["--log-limit", logLimit]
        }
        if FileManager.default.fileExists(atPath: caseURL.appendingPathComponent("cancel.txt").path) {
            arguments.append("--cancel-pending")
        }
        if let wait = readText(caseURL.appendingPathComponent("hostWait.txt")) {
            arguments += ["--host-wait-ms", wait]
        }
        arguments += ["--capabilities", readText(caseURL.appendingPathComponent("capabilities.txt")) ?? "text"]

        var limits: [String: String] = [
            "sourceBytes": "1048576",
            "heapBytes": "8388608",
            "durationMs": "4000",
            "computeMs": "4000",
            "requestCount": "8",
            "responseBytes": "1048576",
            "inputTextBytes": "20000",
        ]
        let limitsFile = caseURL.appendingPathComponent("limits.txt")
        if let text = try? String(contentsOf: limitsFile, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                if limits[key] != nil { limits[key] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
        }
        let flags: [(String, String)] = [
            ("sourceBytes", "--source-bytes"),
            ("heapBytes", "--heap-bytes"),
            ("durationMs", "--duration-ms"),
            ("computeMs", "--compute-ms"),
            ("requestCount", "--request-count"),
            ("responseBytes", "--response-bytes"),
            ("inputTextBytes", "--input-text-bytes"),
        ]
        for (key, flag) in flags { arguments += [flag, limits[key] ?? ""] }
        return arguments
    }

    /// The shared address rule table, run through the same CLI command the macOS harness uses.
    func testAddressRuleMatchesSharedTable() throws {
        let table = try String(
            contentsOf: resourceRoot.appendingPathComponent("tests/address-cases.txt"), encoding: .utf8)
        var failures: [String] = []
        var count = 0
        for line in table.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let columns = trimmed.split(separator: "|", omittingEmptySubsequences: false)
            guard columns.count == 3 else {
                failures.append("malformed: \(trimmed)")
                continue
            }
            let head = columns[0].split(separator: " ", omittingEmptySubsequences: true)
            guard head.count == 2 else {
                failures.append("malformed: \(trimmed)")
                continue
            }
            var arguments = ["address", "--url", String(head[1])]
            for host in columns[1].split(separator: " ") { arguments += ["--connect", String(host)] }
            for value in columns[2].split(separator: " ") { arguments += ["--setting-url", String(value)] }
            let result = try runCLI(arguments)
            let actual = String(decoding: result.output, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if actual != String(head[0]) { failures.append("\(head[1]): \(actual), expected \(head[0])") }
            count += 1
        }
        XCTAssertGreaterThan(count, 0)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testExecutionCasesMatchSharedExpectations() throws {
        let cases = try caseDirectories(in: resourceRoot.appendingPathComponent("tests/execution/cases"))
        // Pinned to the shared directory, like the Android runner.
        XCTAssertEqual(
            cases.count, 58, "execution case count must match Tools/Script/tests/execution/cases")
        var failures: [String] = []
        for caseURL in cases {
            let name = caseURL.lastPathComponent
            let arguments = try executionArguments(for: caseURL)
            let result = try runCLI(arguments)
            let expected = try Data(contentsOf: caseURL.appendingPathComponent("expected.json"))
            expect(
                name: name, expected: expected, expectedStatus: expectedStatus(for: expected),
                actualStatus: result.status, actualOutput: result.output, failures: &failures)
        }
        print("execution cases: \(cases.count). (shared Tools/Script/tests/execution/cases)")
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    func testDeclarationsMappingFromParsedHeader() {
        let richSource = """
            // @api 1
            // @name 翻译助手
            // @description 调用远程接口翻译文本
            // @connect API.Example.COM
            // @connect backup.example.org
            // @setting endpoint url 接口地址
            // @setting tone choice 语气
            // @option tone 正式
            // @option tone 轻松
            // @setting prompt text 提示词
            // @secret api_key API 密钥
            // @input audio
            // @timeout 90
            export default async ({ text }) => [text];
            """
        var richHeader = songyan_script_header()
        var richError = songyan_script_header_error()
        let richBytes = Array(richSource.utf8)
        let richStatus = richBytes.withUnsafeBytes { raw in
            songyan_script_header_parse(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self), richBytes.count,
                &richHeader, &richError)
        }
        XCTAssertEqual(richStatus, SONGYAN_SCRIPT_OK)
        defer { songyan_script_header_free(&richHeader) }

        let rich = ScriptBridgeMarshalling.declarations(from: richHeader)
        XCTAssertEqual(rich.apiVersion, 1)
        XCTAssertEqual(rich.name, "翻译助手")
        XCTAssertEqual(rich.summary, "调用远程接口翻译文本")
        XCTAssertEqual(rich.connectHosts, ["api.example.com", "backup.example.org"])
        XCTAssertEqual(
            rich.settings,
            [
                ScriptDeclarations.Setting(key: "endpoint", kind: .url, label: "接口地址"),
                ScriptDeclarations.Setting(
                    key: "tone", kind: .choice, label: "语气", options: ["正式", "轻松"]),
                ScriptDeclarations.Setting(key: "prompt", kind: .text, label: "提示词"),
            ])
        XCTAssertEqual(rich.secrets, [ScriptDeclarations.Secret(key: "api_key", label: "API 密钥")])
        XCTAssertTrue(rich.needsAudio)
        XCTAssertEqual(rich.timeoutSeconds, 90)

        let minimalSource = """
            // @api 1
            // @name 最小脚本
            export default async ({ text }) => [text];
            """
        var minimalHeader = songyan_script_header()
        var minimalError = songyan_script_header_error()
        let minimalBytes = Array(minimalSource.utf8)
        let minimalStatus = minimalBytes.withUnsafeBytes { raw in
            songyan_script_header_parse(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self), minimalBytes.count,
                &minimalHeader, &minimalError)
        }
        XCTAssertEqual(minimalStatus, SONGYAN_SCRIPT_OK)
        defer { songyan_script_header_free(&minimalHeader) }

        let minimal = ScriptBridgeMarshalling.declarations(from: minimalHeader)
        XCTAssertEqual(minimal.apiVersion, 1)
        XCTAssertEqual(minimal.name, "最小脚本")
        XCTAssertNil(minimal.summary)
        XCTAssertEqual(minimal.connectHosts, [])
        XCTAssertEqual(minimal.settings, [])
        XCTAssertEqual(minimal.secrets, [])
        XCTAssertFalse(minimal.needsAudio)
        XCTAssertNil(minimal.timeoutSeconds)
    }

    func testOutputsDecodingFromRunResult() {
        let empty = songyan_script_run_result()
        XCTAssertEqual(ScriptBridgeMarshalling.outputs(from: empty), [])

        var first = Array("你好，松烟！🚀".utf8).map(CChar.init(bitPattern:))
        var zeroLength: [CChar] = [0]
        var truncated = Array("hello-ignored".utf8).map(CChar.init(bitPattern:))

        first.withUnsafeMutableBufferPointer { firstBuffer in
            zeroLength.withUnsafeMutableBufferPointer { zeroBuffer in
                truncated.withUnsafeMutableBufferPointer { truncatedBuffer in
                    var pointers: [UnsafeMutablePointer<CChar>?] = [
                        firstBuffer.baseAddress,
                        zeroBuffer.baseAddress,
                        nil,
                        truncatedBuffer.baseAddress,
                    ]
                    var lengths: [Int] = [firstBuffer.count, 0, 5, 5]

                    pointers.withUnsafeMutableBufferPointer { outputsBuffer in
                        lengths.withUnsafeMutableBufferPointer { lengthsBuffer in
                            var nilLengths = songyan_script_run_result()
                            nilLengths.outputs = outputsBuffer.baseAddress
                            nilLengths.output_lengths = nil
                            nilLengths.output_count = outputsBuffer.count
                            XCTAssertEqual(ScriptBridgeMarshalling.outputs(from: nilLengths), [])

                            var nilOutputs = songyan_script_run_result()
                            nilOutputs.outputs = nil
                            nilOutputs.output_lengths = lengthsBuffer.baseAddress
                            nilOutputs.output_count = outputsBuffer.count
                            XCTAssertEqual(ScriptBridgeMarshalling.outputs(from: nilOutputs), [])

                            var zeroCount = songyan_script_run_result()
                            zeroCount.outputs = outputsBuffer.baseAddress
                            zeroCount.output_lengths = lengthsBuffer.baseAddress
                            zeroCount.output_count = 0
                            XCTAssertEqual(ScriptBridgeMarshalling.outputs(from: zeroCount), [])

                            var valid = songyan_script_run_result()
                            valid.outputs = outputsBuffer.baseAddress
                            valid.output_lengths = lengthsBuffer.baseAddress
                            valid.output_count = outputsBuffer.count
                            XCTAssertEqual(
                                ScriptBridgeMarshalling.outputs(from: valid),
                                ["你好，松烟！🚀", "", "", "hello"])
                        }
                    }
                }
            }
        }
    }

    func testHeaderErrorMessageDecoding() {
        var parsedHeader = songyan_script_header()
        var parsedError = songyan_script_header_error()
        let invalidSource = Array("// @unknown value\nexport default () => [];\n".utf8)
        let status = invalidSource.withUnsafeBytes { raw in
            songyan_script_header_parse(
                raw.baseAddress?.assumingMemoryBound(to: CChar.self), invalidSource.count,
                &parsedHeader, &parsedError)
        }
        songyan_script_header_free(&parsedHeader)
        XCTAssertEqual(status, SONGYAN_SCRIPT_ERROR_HEADER)
        XCTAssertEqual(parsedError.line, 1)
        XCTAssertFalse(ScriptBridgeMarshalling.headerErrorMessage(from: parsedError).isEmpty)

        var nulTerminated = songyan_script_header_error()
        withUnsafeMutableBytes(of: &nulTerminated.message) { raw in
            for index in 0..<raw.count { raw[index] = UInt8(ascii: "x") }
            let messageBytes = Array("missing @name".utf8)
            raw.copyBytes(from: messageBytes)
            raw[messageBytes.count] = 0
        }
        XCTAssertEqual(
            ScriptBridgeMarshalling.headerErrorMessage(from: nulTerminated),
            "missing @name")

        let emptyError = songyan_script_header_error()
        XCTAssertEqual(ScriptBridgeMarshalling.headerErrorMessage(from: emptyError), "")

        var fullBufferError = songyan_script_header_error()
        let fullLength = MemoryLayout.size(ofValue: fullBufferError.message)
        withUnsafeMutableBytes(of: &fullBufferError.message) { raw in
            for index in 0..<raw.count { raw[index] = UInt8(ascii: "A") }
        }
        XCTAssertEqual(
            ScriptBridgeMarshalling.headerErrorMessage(from: fullBufferError),
            String(repeating: "A", count: fullLength))
    }
}
