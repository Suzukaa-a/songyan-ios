"""Compile production HostUserError to verify cancellation suppression, allowlist passthrough,
path redaction, and HostLog recording."""
import sys
import unittest

from swift_probe import ROOT, compile_swift, run, scratch_directory, section

HARNESS = r'''
import Foundation
import KeyboardCore
import LayoutKit

enum HostLog {
    nonisolated(unsafe) static var entries: [String] = []

    nonisolated static func append(_ line: String) {
        entries.append(line)
    }
}

enum ConfigurationBackupError: LocalizedError {
    case invalidArchive

    var errorDescription: String? { "备份文件格式无效。" }
}

enum RecipeInstallError: Error, LocalizedError {
    case invalidResource(String)

    var errorDescription: String? { "文件检查未通过" }
    var userFacingDescription: String { "文件不完整或格式不正确。" }
}

// MARK: - Production error types under test

// BACKUP_FAILURE

// APPEARANCE_APPLY_FAILURE

// LEARNING_BACKUP_USER_ERROR

// HOST_USER_ERROR

@main struct HostUserErrorProbe {
    static func main() {
        // 1. Cancellation suppression: CancellationError and NSUserCancelledError return nil and do not log.
        HostLog.entries.removeAll()
        precondition(HostUserError.isCancellation(CancellationError()))
        precondition(HostUserError.message(for: CancellationError(), context: .backupCreate) == nil)
        let cocoaCancel = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        precondition(HostUserError.isCancellation(cocoaCancel))
        precondition(HostUserError.message(for: cocoaCancel, context: .appearanceImport) == nil)
        precondition(HostLog.entries.isEmpty, "cancellations must not write to HostLog")

        // 2. Vetted domain error allowlist passes localized Chinese copy through unchanged.
        let backupFailure = BackupFailure.message("还没下载完，请检查网络后重试。")
        precondition(
            HostUserError.message(for: backupFailure, context: .backupRestorePrepare)
                == "还没下载完，请检查网络后重试。")

        let configArchiveError = ConfigurationBackupError.invalidArchive
        precondition(
            HostUserError.message(for: configArchiveError, context: .backupRestorePrepare)
                == "备份文件格式无效。")

        let layoutError = LayoutError.invalid("正在导入键盘布局，请稍候。")
        precondition(
            HostUserError.message(for: layoutError, context: .layoutImport)
                == layoutError.errorDescription)

        let applyFailure = AppearanceApplyFailure(text: "键盘暂时无法读取外观，请稍后重试。")
        precondition(
            HostUserError.message(for: applyFailure, context: .appearanceApply)
                == "键盘暂时无法读取外观，请稍后重试。")

        let learningUserError = LearningBackupUserError.unreadableFile
        precondition(
            HostUserError.message(for: learningUserError, context: .backupImportPicker)
                == learningUserError.message)

        let archiveError = LearningBackupArchiveError.malformedArchive
        precondition(
            HostUserError.message(for: archiveError, context: .backupRestorePrepare)
                == archiveError.errorDescription)

        let recipeError = RecipeInstallError.invalidResource("请先安装输入方案")
        precondition(
            HostUserError.message(for: recipeError, context: .hotwordsToggle)
                == recipeError.userFacingDescription)

        let publicationError = UserKeyboardPublicationError.unavailable("键盘暂时不可用。")
        precondition(
            HostUserError.message(for: publicationError, context: .hotwordsSync)
                == "键盘暂时不可用。")

        precondition(HostLog.entries.isEmpty, "allowlisted domain errors should pass through without fallback logging")

        // 3. Raw Foundation NSError with sandbox file path is redacted and recorded in HostLog.
        let sandboxPath = "/var/mobile/Containers/Data/Application/1234-ABCD/Documents/secret.json"
        let cocoaError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoPermissionError,
            userInfo: [
                NSLocalizedDescriptionKey: "The file couldn’t be opened because you don’t have permission: \(sandboxPath)"
            ]
        )
        let redactedCocoa = HostUserError.message(for: cocoaError, context: .appearanceImport)
        precondition(redactedCocoa == HostUserError.Context.appearanceImport.fallbackMessage)
        precondition(!(redactedCocoa ?? "").contains(sandboxPath))
        precondition(!(redactedCocoa ?? "").contains("permission"))
        precondition(HostLog.entries.count == 1)
        precondition(HostLog.entries[0].contains("appearance import failed:"))
        precondition(HostLog.entries[0].contains(sandboxPath))

        // 4. Raw POSIX NSError with file path is redacted and recorded in HostLog.
        let posixPath = "/private/var/mobile/Library/Songyan/slot-01/backup.songyanbackup"
        let posixError = NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOENT),
            userInfo: [NSLocalizedDescriptionKey: "No such file or directory: \(posixPath)"]
        )
        let redactedPosix = HostUserError.message(for: posixError, context: .backupRestore)
        precondition(redactedPosix == HostUserError.Context.backupRestore.fallbackMessage)
        precondition(!(redactedPosix ?? "").contains(posixPath))
        precondition(!(redactedPosix ?? "").contains("No such file"))
        precondition(HostLog.entries.count == 2)
        precondition(HostLog.entries[1].contains("backup restore failed:"))
        precondition(HostLog.entries[1].contains(posixPath))

        print("PASS HostUserError suppresses cancellations, passes allowlisted domain errors, redacts paths, and logs to HostLog")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS Swift toolchain")
class HostUserErrorTests(unittest.TestCase):
    def test_cancellation_allowlist_redaction_and_host_log(self):
        backup_storage = (ROOT / "Apps/HostApp/ConfigurationBackupStorage.swift").read_text(encoding="utf-8")
        backup_failure = section(backup_storage, "enum BackupFailure:", "\nenum ConfigurationBackupIO")

        appearance_manager = (ROOT / "Apps/HostApp/AppearanceManager.swift").read_text(encoding="utf-8")
        apply_failure = section(appearance_manager, "struct AppearanceApplyFailure:", "\n/// Full result")

        learning_model = (ROOT / "Apps/HostApp/LearningBackupModel.swift").read_text(encoding="utf-8")
        learning_user_error = section(learning_model, "enum LearningBackupUserError:", "\n// MARK: - Background I/O facade")

        presenter = (ROOT / "Apps/HostApp/HostUserError.swift").read_text(encoding="utf-8")
        presenter = (
            presenter.replace("import Foundation\n", "")
            .replace("import KeyboardCore\n", "")
            .replace("import LayoutKit\n", "")
            .replace("import PackageManager\n", "")
        )

        source = (
            HARNESS.replace("// BACKUP_FAILURE", backup_failure)
            .replace("// APPEARANCE_APPLY_FAILURE", apply_failure)
            .replace("// LEARNING_BACKUP_USER_ERROR", learning_user_error)
            .replace("// HOST_USER_ERROR", presenter)
        )

        with scratch_directory("host-user-error") as directory:
            generated = directory / "HostUserErrorProbe.swift"
            generated.write_text(source, encoding="utf-8")
            binary = compile_swift(
                directory,
                [generated],
                library=True,
                dependencies=("KeyboardCore", "LayoutKit"),
            )
            print(run([str(binary)]), end="")


if __name__ == "__main__":
    unittest.main()
