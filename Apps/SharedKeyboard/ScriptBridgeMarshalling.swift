import Foundation
import ScriptAddonKit

/// Pure C-to-Swift marshalling helpers for the shared C script runtime (`Tools/Script`).
/// Compiled into `HostApp`, `KeyboardExtension`, and `ScriptContractTests` so header
/// declarations, confirmation digests, run outputs, and header parse errors stay identical
/// across targets.
enum ScriptBridgeMarshalling {
    /// Mirrors the shared C parser's header into `ScriptAddonKit`'s value type.
    static func declarations(from header: songyan_script_header) -> ScriptDeclarations {
        let hosts: [String] =
            header.connects.map { connects in
                (0..<header.connect_count).compactMap { index in
                    connects[index].map { String(cString: $0) }
                }
            } ?? []
        let settings: [ScriptDeclarations.Setting] =
            header.settings.map { settingsPointer in
                (0..<header.setting_count).map { index -> ScriptDeclarations.Setting in
                    let setting = settingsPointer[index]
                    let kind: ScriptDeclarations.SettingKind =
                        switch setting.kind {
                        case SONGYAN_SCRIPT_SETTING_URL: .url
                        case SONGYAN_SCRIPT_SETTING_CHOICE: .choice
                        default: .text
                        }
                    let options: [String] =
                        setting.options.map { optionsPointer in
                            (0..<setting.option_count).compactMap { optionIndex in
                                optionsPointer[optionIndex].map { String(cString: $0) }
                            }
                        } ?? []
                    return ScriptDeclarations.Setting(
                        key: setting.key.map { String(cString: $0) } ?? "",
                        kind: kind,
                        label: setting.label.map { String(cString: $0) } ?? "",
                        options: options)
                }
            } ?? []
        let secrets: [ScriptDeclarations.Secret] =
            header.secrets.map { secretsPointer in
                (0..<header.secret_count).map { index in
                    let secret = secretsPointer[index]
                    return ScriptDeclarations.Secret(
                        key: secret.key.map { String(cString: $0) } ?? "",
                        label: secret.label.map { String(cString: $0) } ?? "")
                }
            } ?? []
        return ScriptDeclarations(
            apiVersion: Int(header.api),
            name: header.name.map { String(cString: $0) } ?? "",
            summary: header.description.map { String(cString: $0) },
            connectHosts: hosts,
            settings: settings,
            secrets: secrets,
            needsAudio: header.needs & SONGYAN_SCRIPT_CAPABILITY_AUDIO.rawValue != 0,
            timeoutSeconds: header.timeout_seconds > 0 ? Int(header.timeout_seconds) : nil)
    }

    /// Decodes the UTF-8 output strings of a completed run result.
    static func outputs(from result: songyan_script_run_result) -> [String] {
        guard let outputs = result.outputs, let lengths = result.output_lengths, result.output_count > 0 else {
            return []
        }
        return (0..<result.output_count).map { index in
            guard let bytes = outputs[index] else { return "" }
            let length = lengths[index]
            guard length > 0 else { return "" }
            let raw = UnsafeRawBufferPointer(start: bytes, count: length)
            return String(decoding: raw, as: UTF8.self)
        }
    }

    /// Decodes the NUL-terminated UTF-8 message from a fixed-size C header error buffer.
    static func headerErrorMessage(from error: songyan_script_header_error) -> String {
        withUnsafeBytes(of: error.message) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
