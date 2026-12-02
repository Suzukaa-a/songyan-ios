import Foundation
import KeyboardCore
import PackageManager
import RimeBridge
import SwiftUI

/// Manages app-owned settings for the dedicated `songyan-pinyin` scheme package.
///
/// Only activates when the target package includes `songyan_pinyin`; writes settings through
/// `SchemeImportCenter.applyManagedPatch` into `songyan_app_settings.yaml` and strictly delimited
/// `# Rx:` blocks without touching user-written rules in `<schema>.custom.yaml`.
@MainActor
final class SongyanPinyinSettingsCenter: ObservableObject {
    @Published private(set) var loading = true
    @Published private(set) var available = false
    @Published private(set) var saving = false
    @Published private(set) var saved: SongyanPinyinSettings = .default
    @Published var draft: SongyanPinyinSettings = .default
    @Published private(set) var userOwned: Set<SongyanPinyinSettings.FeatureGroup> = []
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?

    let packageID: String

    init(packageID: String) {
        self.packageID = packageID
    }

    var hasUnsavedChanges: Bool {
        draft.normalized() != saved.normalized()
    }

    var canReset: Bool {
        !draft.isDefault || !saved.isDefault
    }

    func load() async {
        guard !saving else { return }
        loading = true
        failure = nil
        let center = SchemeImportCenter.shared
        await center.refresh()
        guard let item = center.installedPackages.first(where: { $0.id == packageID }),
            SongyanPinyinScheme.isSongyanPinyin(schemaIDs: item.schemas.map(\.id))
        else {
            loading = false
            available = false
            return
        }
        let schemaIDs = item.schemas.map(\.id)
        let snapshot = await Self.readSnapshot(packageID: packageID, schemaIDs: schemaIDs)
        loading = false
        available = true
        saved = snapshot.settings.normalized()
        draft = saved
        userOwned = snapshot.userOwned
    }

    func toggleFuzzyPair(_ pairID: String) {
        guard !saving, available, SongyanPinyinSettings.FuzzyPair.byID(pairID) != nil else { return }
        var set = draft.normalizedFuzzyPairs
        if set.contains(pairID) {
            set.remove(pairID)
        } else {
            set.insert(pairID)
        }
        draft.fuzzyPairs = Array(set)
        draft = draft.normalized()
        notice = nil
    }

    func applyCommonFuzzyPreset() {
        guard !saving, available else { return }
        draft.fuzzyPairs = Array(SongyanPinyinSettings.FuzzyPair.commonIDs)
        draft = draft.normalized()
        notice = nil
    }

    func clearFuzzyPairs() {
        guard !saving, available else { return }
        draft.fuzzyPairs = []
        notice = nil
    }

    func resetDraftToDefaults() {
        guard !saving, available else { return }
        draft = .default
        notice = nil
    }

    func save() async {
        guard !saving, available, hasUnsavedChanges else { return }
        saving = true
        failure = nil
        notice = nil
        defer { saving = false }
        let targetSettings = draft.normalized()
        let imports = SchemeImportCenter.shared
        do {
            let outcome = try await imports.applySongyanPinyinSettings(
                packageID: packageID,
                settings: targetSettings)
            if outcome.installed != nil {
                await imports.refresh()
                // Republish active keyboards if this package is currently in use.
                if let viewed = try? await SourcePublishedKeyboardProvider(source: .package(packageID)).snapshot(),
                    viewed.activation?.packageID == packageID,
                    !viewed.roster.isEmpty
                {
                    _ = try await imports.performReplaceKeyboards(
                        packageID: packageID,
                        requested: viewed.roster,
                        viewedActivation: viewed.activation,
                        viewedRoster: viewed.roster,
                        viewedSourceKey: viewed.sourceKey)
                    notice = String(localized: "设置已保存并生效。")
                } else {
                    notice = String(localized: "设置已保存，切换到松烟拼音后生效。")
                }
            }
            saved = targetSettings
            draft = targetSettings
            if let item = imports.installedPackages.first(where: { $0.id == packageID }) {
                let refreshed = await Self.readSnapshot(
                    packageID: packageID, schemaIDs: item.schemas.map(\.id))
                userOwned = refreshed.userOwned
            }
        } catch {
            HostLog.append("songyan pinyin settings save failed: \(error.localizedDescription)")
            failure =
                (error as? UserKeyboardPublicationError)?.localizedDescription
                ?? String(localized: "未能保存，请重试。")
        }
    }

    private struct LoadedSnapshot: Sendable {
        let settings: SongyanPinyinSettings
        let userOwned: Set<SongyanPinyinSettings.FeatureGroup>
    }

    private static func readSnapshot(packageID: String, schemaIDs: [String]) async -> LoadedSnapshot {
        let store = SchemeImportCenter.shared.manager(packageID)
        let active = try? await store.activeInstallation()
        return await Task.detached(priority: .userInitiated) {
            guard let active else { return LoadedSnapshot(settings: .default, userOwned: []) }
            let settingsURL = active.resourceURL.appendingPathComponent(SongyanPinyinScheme.settingsFileName)
            let userSettingsURL = active.userDataURL.appendingPathComponent(SongyanPinyinScheme.settingsFileName)
            let parsed =
                [userSettingsURL, settingsURL]
                .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
                .compactMap(SongyanPinyinPatch.parseSettingsYAML)
                .first ?? .default
            var owned = Set<SongyanPinyinSettings.FeatureGroup>()
            for schemaID in SongyanPinyinScheme.targetSchemaIDs(in: schemaIDs) {
                let userCustom = active.userDataURL.appendingPathComponent("\(schemaID).custom.yaml")
                let sharedCustom = active.resourceURL.appendingPathComponent("\(schemaID).custom.yaml")
                let data = (try? Data(contentsOf: userCustom)) ?? (try? Data(contentsOf: sharedCustom))
                owned.formUnion(SongyanPinyinPatch.userOwnedFeatures(customYAML: data, packageReference: packageID))
            }
            return LoadedSnapshot(settings: parsed, userOwned: owned)
        }.value
    }
}

extension SchemeImportCenter {
    /// Applies dedicated `songyan-pinyin` settings transactionally via `applyManagedPatch`.
    func applySongyanPinyinSettings(
        packageID: String,
        settings: SongyanPinyinSettings
    ) async throws -> ManagedPatchResult {
        try await applyManagedPatch(
            packageID: packageID,
            message: String(localized: "正在保存…"),
            plan: { context in
                let defaultsURL = context.build.appendingPathComponent("default.yaml")
                let enabledIDs: [String]
                if let defaultsData = try? Data(contentsOf: defaultsURL) {
                    enabledIDs = TypoCorrection.enabledSchemaIDs(compiledDefault: defaultsData)
                } else {
                    enabledIDs = context.snapshot.files.keys
                        .filter { $0.hasSuffix(".schema.yaml") }
                        .map { String($0.dropLast(".schema.yaml".count)) }
                }
                guard
                    let recipe = try SongyanPinyinPatch.makeRecipe(
                        settings: settings,
                        schemaIDs: enabledIDs,
                        customFiles: context.snapshot.files,
                        packageReference: packageID,
                        includeSettingsFile: true)
                else {
                    throw UserKeyboardPublicationError.unavailable(
                        String(localized: "只有松烟拼音支持这里的设置。"))
                }
                let settingsData = Data(SongyanPinyinPatch.renderSettingsYAML(settings).utf8)
                return ManagedPatchPlan(
                    recipe: recipe,
                    extraFiles: [SongyanPinyinScheme.settingsFileName: settingsData],
                    change: settings)
            },
            verify: { _, enabledIDs, _, _ in
                guard SongyanPinyinScheme.isSongyanPinyin(schemaIDs: enabledIDs) else {
                    throw RecipeInstallError.deployment(String(localized: "只有松烟拼音支持这里的设置。"))
                }
            })
    }
}
