import Foundation
import KeyboardCore
import LayoutKit
import PackageManager

/// Central user-facing error presenter for HostApp settings flows.
///
/// - Suppresses benign user cancellations (`CancellationError`, `NSUserCancelledError`), returning `nil`.
/// - Passes through vetted domain errors whose messages are already written in localized Chinese.
/// - Logs all other errors (operation label + raw `error.localizedDescription`) to `HostLog` and returns
///   a plain localized Chinese fallback without leaking sandbox paths, slot names, or English system codes.
enum HostUserError {
    enum Context: Sendable {
        case backupStartup
        case backupICloudStatus
        case backupICloudItem
        case backupRefresh
        case backupCreate
        case backupRestorePrepare
        case backupRestore
        case backupDependenciesRefresh
        case backupDependenciesDownload
        case backupDelete
        case backupImportPicker
        case hotwordsSettingSave
        case hotwordsToggle
        case hotwordsSync
        case symbolCatalogRead
        case symbolCatalogImport
        case symbolCatalogExport
        case symbolCatalogRestore
        case fontImport
        case layoutImport
        case layoutExport
        case layoutGeneric
        case rimeScriptCreate
        case appearanceImport
        case appearancePasteJSON
        case appearanceSave
        case appearanceExport
        case appearanceCopyJSON
        case appearanceApply

        nonisolated var logLabel: String {
            switch self {
            case .backupStartup: "backup startup"
            case .backupICloudStatus: "backup iCloud status"
            case .backupICloudItem: "backup iCloud item"
            case .backupRefresh: "backup local refresh"
            case .backupCreate: "backup create"
            case .backupRestorePrepare: "backup restore prepare"
            case .backupRestore: "backup restore"
            case .backupDependenciesRefresh: "backup dependencies refresh"
            case .backupDependenciesDownload: "backup dependencies download"
            case .backupDelete: "backup delete"
            case .backupImportPicker: "backup import picker"
            case .hotwordsSettingSave: "hotwords setting save"
            case .hotwordsToggle: "hotwords toggle"
            case .hotwordsSync: "hotwords sync"
            case .symbolCatalogRead: "symbol catalog read"
            case .symbolCatalogImport: "symbol catalog import"
            case .symbolCatalogExport: "symbol catalog export"
            case .symbolCatalogRestore: "symbol catalog restore"
            case .fontImport: "font import"
            case .layoutImport: "layout import"
            case .layoutExport: "layout export"
            case .layoutGeneric: "layout operation"
            case .rimeScriptCreate: "rime script create"
            case .appearanceImport: "appearance import"
            case .appearancePasteJSON: "appearance paste json"
            case .appearanceSave: "appearance save"
            case .appearanceExport: "appearance export"
            case .appearanceCopyJSON: "appearance copy json"
            case .appearanceApply: "appearance apply"
            }
        }

        nonisolated var fallbackMessage: String {
            switch self {
            case .backupStartup:
                String(localized: "上次恢复没有完成，松烟暂时无法打开，请重试。")
            case .backupICloudStatus:
                String(localized: "iCloud 暂时不可用，请检查网络和系统设置后重试。")
            case .backupICloudItem:
                String(localized: "iCloud 同步暂时出错，请稍后重试。")
            case .backupRefresh:
                String(localized: "读取本机备份列表失败，请重试。")
            case .backupCreate:
                String(localized: "备份未完成，请稍后重试。")
            case .backupRestorePrepare:
                String(localized: "无法读取这份备份，请检查文件或网络后重试。")
            case .backupRestore:
                String(localized: "恢复未完成，请重试。")
            case .backupDependenciesRefresh:
                String(localized: "读取待下载内容失败，请重试。")
            case .backupDependenciesDownload:
                String(localized: "下载未完成，请检查网络后重试。")
            case .backupDelete:
                String(localized: "删除未完成，请重试。")
            case .backupImportPicker:
                String(localized: "无法打开所选的备份文件，请重新选择。")
            case .hotwordsSettingSave:
                String(localized: "热词库设置未保存，请重试。")
            case .hotwordsToggle:
                String(localized: "热词库切换未完成，请重试。")
            case .hotwordsSync:
                String(localized: "热词库更新未完成，请重试。")
            case .symbolCatalogRead:
                String(localized: "读取失败，请重试。")
            case .symbolCatalogImport:
                String(localized: "无法导入符号库，请检查文件后重试。")
            case .symbolCatalogExport:
                String(localized: "无法导出符号库，请重试。")
            case .symbolCatalogRestore:
                String(localized: "恢复失败，请重试。")
            case .fontImport:
                String(localized: "无法导入字体文件，请重新选择后重试。")
            case .layoutImport:
                String(localized: "无法导入键盘布局文件，请重新选择后重试。")
            case .layoutExport:
                String(localized: "键盘布局没有导出，请重试。")
            case .layoutGeneric:
                String(localized: "键盘布局操作未完成，请重试。")
            case .rimeScriptCreate:
                String(localized: "未能创建脚本文件，请重试。")
            case .appearanceImport:
                String(localized: "无法导入外观文件，请检查文件格式后重试。")
            case .appearancePasteJSON:
                String(localized: "无法识别粘贴的外观 JSON，请检查格式后重试。")
            case .appearanceSave:
                String(localized: "外观没有保存，请重试。")
            case .appearanceExport:
                String(localized: "外观没有导出，请重试。")
            case .appearanceCopyJSON:
                String(localized: "外观 JSON 复制失败，请重试。")
            case .appearanceApply:
                String(localized: "外观没有应用，请重试。")
            }
        }
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }

    nonisolated static func message(for error: Error, context: Context) -> String? {
        if isCancellation(error) { return nil }
        if let vetted = allowlistedMessage(for: error), !vetted.isEmpty {
            return vetted
        }
        HostLog.append("\(context.logLabel) failed: \(error.localizedDescription)")
        return context.fallbackMessage
    }

    nonisolated private static func allowlistedMessage(for error: Error) -> String? {
        if let failure = error as? BackupFailure {
            return failure.errorDescription
        }
        if let backupError = error as? ConfigurationBackupError {
            return backupError.errorDescription
        }
        if let layoutError = error as? LayoutError {
            return layoutError.errorDescription
        }
        if let applyFailure = error as? AppearanceApplyFailure {
            return applyFailure.text
        }
        if let userError = error as? LearningBackupUserError {
            return userError.message
        }
        if let archiveError = error as? LearningBackupArchiveError {
            return archiveError.errorDescription
        }
        if let recipeError = error as? RecipeInstallError {
            return recipeError.userFacingDescription
        }
        if let publicationError = error as? UserKeyboardPublicationError {
            return publicationError.errorDescription
        }
        return nil
    }
}
