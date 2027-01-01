import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import OSLog
import SwiftUI
import UIKit

final class ExtensionPresentationStatus: ObservableObject {
    @Published var budget: KeyboardPanelPresentationBudget
    @Published var presentedHeight: CGFloat?

    init(budget: KeyboardPanelPresentationBudget) {
        self.budget = budget
    }
}

final class ExtensionRouteStatus: ObservableObject {
    enum Recovery: Equatable, Sendable {
        case reloadConfiguration, saveBuiltin, applyRecipe, openHostApp

        var title: String {
            switch self {
            case .reloadConfiguration: return String(localized: "重新载入设置")
            case .saveBuiltin: return String(localized: "重新保存选择")
            case .applyRecipe: return String(localized: "重新使用输入方案")
            case .openHostApp: return UserTerminology.openHostApp
            }
        }
    }
    @Published var message = String(localized: "正在读取键盘配置")
    @Published var schemeName = ProductionInputAvailability.runtimeUnconfiguredSchemeName
    @Published var notice: String?
    @Published var recovery: Recovery?
    @Published var needsInputModeSwitchKey = false
    @Published var layoutRegistry: LayoutRegistry?
    @Published var selectedLayoutID: String?
    @Published var layoutNotice: String?
    @Published var layoutMessage = ""
    /// Whether the layout registry read has settled (success, unavailable, failure, or no Full Access). The
    /// pinyin-row grant trusts only the eligibility report from a settled read.
    @Published var layoutReadSettled = false
    /// Host-binding counter: incremented once per `viewWillAppear` by the extension controller, an explicit trigger
    /// for the panel to re-read appearance/layout (replaces the app-active notification that never fires in an extension).
    @Published var hostBindingTick = 0
    /// Explicit UIKit trait bridge: changes even while this keyboard stays open.
    @Published var systemColorScheme: ColorScheme = .light
    @Published var hasResolvedSystemColorScheme = false
    var explainRecipeAvailability = false
    var selectionError: String?

    /// Every `@Published` assignment sends `objectWillChange` even for an equal value, recomputing the whole panel;
    /// lifecycle refreshes write only when the value actually changes.
    func assignIfChanged<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<ExtensionRouteStatus, Value>,
        _ value: Value
    ) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

// MARK: - Route switch failure classification

enum ExtensionRouteSwitchOperation: Equatable, Sendable {
    case selectBuiltin
    case selectRecipe
    case selectOtherPackage

    var fallbackMessage: String {
        switch self {
        case .selectBuiltin, .selectRecipe:
            return String(localized: "无法确认方案保存结果，请重新读取后重试。")
        case .selectOtherPackage:
            return String(localized: "无法切换输入方案，请稍后重试。")
        }
    }

    var transientRecovery: ExtensionRouteStatus.Recovery {
        switch self {
        case .selectBuiltin: return .saveBuiltin
        case .selectRecipe: return .applyRecipe
        case .selectOtherPackage: return .reloadConfiguration
        }
    }
}

struct ExtensionRouteSwitchFailure: Equatable, Sendable {
    enum Category: Equatable, Sendable {
        case fullAccessRequired
        case hostAppReactivationRequired
        case staleConfiguration
        case transientSaveFailure
    }

    let category: Category
    let message: String
    let recovery: ExtensionRouteStatus.Recovery

    static func classify(
        _ error: Error, for operation: ExtensionRouteSwitchOperation
    ) -> ExtensionRouteSwitchFailure {
        if let storeError = error as? KeyboardRecipeStore.StoreError {
            let trimmed = storeError.message.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeMessage =
                !trimmed.isEmpty && UserTerminology.leaksInternalTerminology(trimmed) == nil
                ? trimmed : operation.fallbackMessage
            switch storeError.kind {
            case .fullAccessRequired:
                return ExtensionRouteSwitchFailure(
                    category: .fullAccessRequired,
                    message: safeMessage,
                    recovery: .openHostApp)
            case .hostAppReactivationRequired:
                return ExtensionRouteSwitchFailure(
                    category: .hostAppReactivationRequired,
                    message: safeMessage,
                    recovery: .openHostApp)
            case .staleConfiguration:
                return ExtensionRouteSwitchFailure(
                    category: .staleConfiguration,
                    message: safeMessage,
                    recovery: .reloadConfiguration)
            case .general:
                return ExtensionRouteSwitchFailure(
                    category: .transientSaveFailure,
                    message: safeMessage,
                    recovery: operation.transientRecovery)
            }
        }
        return ExtensionRouteSwitchFailure(
            category: .transientSaveFailure,
            message: operation.fallbackMessage,
            recovery: operation.transientRecovery)
    }
}

// MARK: - Extension panel

struct ExtensionKeyboardPanel: View {
    @ObservedObject var session: KeyboardPadSession
    @ObservedObject var route: ExtensionRouteStatus
    let panelHostLifetime: KeyboardPanelHostLifetime
    let selectBuiltin: (Bool) -> Void
    let systemKeyboardSwitch: (UIView, UIEvent) -> Void
    let retryRoute: (ExtensionRouteStatus.Recovery) -> Void
    let restoreBuiltin: () -> Void
    let reloadLayouts: () -> Void
    let selectDefinition: (LayoutDefinition) -> Void
    let initialPresentation: KeyboardInitialPresentation
    @ObservedObject var presentation: ExtensionPresentationStatus
    let onAppearanceChange: (KeyboardAppearance) -> Void
    let onPresentationBudgetChange: (KeyboardPanelPresentationBudget) -> Void
    /// Opens the host app; the extension itself has no application object to send a URL to.
    let openHostApp: (URL, @escaping @MainActor (Bool) -> Void) -> Void
    let dismissKeyboard: () -> Void
    /// Host-built tool panel content and toolbar entry; nil when the extension has
    /// no injected tool runtime, no tools, no editable field or a password field.
    let toolPanel: ((@escaping () -> Void) -> AnyView)?
    let toolPanelEntry: ((@escaping () -> Void) -> AnyView)?
    let voiceDocument: VoiceDocument
    @State private var showsRouteDetails = false
    @State private var activeAppearance = KeyboardAppearance()

    var body: some View {
        KeyboardPanelHost(
            session: session, onRestoreBuiltin: restoreBuiltin,
            systemKeyboardSwitch: route.needsInputModeSwitchKey ? systemKeyboardSwitch : nil,
            layoutRegistry: route.layoutRegistry, selectedLayoutID: route.selectedLayoutID,
            loadsStoredLayouts: false,
            additionalTools: AnyView(routeTools), statusMessage: noticeSummary,
            onStatusDetails: { showsRouteDetails = true },
            onPresentationBudgetChange: onPresentationBudgetChange,
            initialPresentation: initialPresentation,
            onAppearanceChange: { appearance in
                if activeAppearance != appearance { activeAppearance = appearance }
                onAppearanceChange(appearance)
            },
            systemTraitKnown: route.hasResolvedSystemColorScheme,
            hostBindingTick: route.hostBindingTick,
            layoutSourceSettled: route.layoutReadSettled,
            presentedHeight: presentation.presentedHeight,
            presentationBudget: presentation.budget,
            openHostApp: openHostApp,
            dismissKeyboard: dismissKeyboard,
            toolPanel: toolPanel,
            toolPanelEntry: toolPanelEntry
        )
        .environment(\.colorScheme, route.systemColorScheme)
        .environment(\.keyboardPanelHostLifetime, panelHostLifetime)
        .environment(\.voiceDocument, voiceDocument)
        .disabled(showsRouteDetails)
        .accessibilityHidden(showsRouteDetails)
        .overlay {
            if showsRouteDetails {
                routeDetails
                    .environment(\.keyboardAppearance, activeAppearance)
                    .environment(\.colorScheme, route.systemColorScheme)
            }
        }
        // Covers the route-details scroller too; the panel host covers its own.
        .sharpCandidateScrollEdges()
        // Neutral transition: when the pinyin-row grant changes, the host height and the UIKit shell height are not
        // in the same commit. Bottom anchoring makes the transient difference only crop/reveal an empty top band,
        // so the key area and candidate row do not move on screen (the hosting view is bottom-anchored and clipsToBounds).
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    /// Recovery actions appear only when something is actually wrong (`noticeSummary`); when all is well, keyboard
    /// settings do not show a set of incomprehensible, useless reload/rollback buttons.
    @ViewBuilder
    private var routeTools: some View {
        KeyboardToolsSection(title: String(localized: "键盘")) {
            KeyboardToolsRow(
                icon: "keyboard.chevron.compact.down",
                title: String(localized: "收起键盘"),
                action: dismissKeyboard)
        }
        if noticeSummary != nil {
            KeyboardToolsSection(title: String(localized: "遇到问题")) {
                KeyboardToolsRow(icon: "arrow.uturn.backward", title: String(localized: "使用已选的输入方案")) {
                    selectBuiltin(false)
                }
                KeyboardToolsSeparator()
                KeyboardToolsRow(title: String(localized: "改用\(ProductionInputAvailability.fallbackInputMethodName)")) {
                    selectBuiltin(true)
                }
                KeyboardToolsSeparator()
                KeyboardToolsRow(
                    title: String(localized: "暂时改用\(ProductionInputAvailability.fallbackInputMethodName)"),
                    action: restoreBuiltin)
                KeyboardToolsSeparator()
                KeyboardToolsRow(icon: "arrow.clockwise", title: String(localized: "重新载入设置")) {
                    retryRoute(.reloadConfiguration)
                }
                KeyboardToolsSeparator()
                KeyboardToolsRow(title: String(localized: "重新载入布局"), action: reloadLayouts)
                KeyboardToolsSeparator()
                KeyboardToolsRow(icon: "info.circle", title: String(localized: "查看详情")) {
                    showsRouteDetails = true
                }
            }
        }
    }

    private var routeDetails: some View {
        ExtensionRouteDetailsView(
            session: session,
            route: route,
            noticeSummary: noticeSummary,
            systemKeyboardSwitch: systemKeyboardSwitch,
            retryRoute: retryRoute,
            restoreBuiltin: restoreBuiltin,
            reloadLayouts: reloadLayouts,
            openHostApp: openHostApp,
            dismiss: { showsRouteDetails = false }
        )
    }

    private var noticeSummary: String? {
        switch (route.notice != nil, route.layoutNotice != nil) {
        case (true, true): return String(localized: "方案未能生效 · 布局暂用内置")
        case (true, false): return route.selectionError == nil ? route.notice : String(localized: "方案保存失败 · 已保留原选择")
        case (false, true): return String(localized: "自定义布局不可用 · 暂用内置")
        case (false, false): return nil
        }
    }
}

private struct ExtensionRouteDetailsView: View {
    @ObservedObject var session: KeyboardPadSession
    @ObservedObject var route: ExtensionRouteStatus
    @Environment(\.keyboardAppearance) private var appearance
    let noticeSummary: String?
    let systemKeyboardSwitch: (UIView, UIEvent) -> Void
    let retryRoute: (ExtensionRouteStatus.Recovery) -> Void
    let restoreBuiltin: () -> Void
    let reloadLayouts: () -> Void
    let openHostApp: (URL, @escaping @MainActor (Bool) -> Void) -> Void
    let dismiss: () -> Void
    @State private var hostAppUnavailable = false

    var body: some View {
        VStack(spacing: 0) {
            KeyboardToolsTitleBar {
                HStack(spacing: 6) {
                    if route.needsInputModeSwitchKey {
                        NativeInputModeKey(
                            handleEvent: systemKeyboardSwitch,
                            accessibilitySwitch: { session.host?.switchKeyboard() }
                        )
                        .frame(width: 44, height: 44)
                    }
                    KeyboardToolsTitle(text: String(localized: "状态详情"))
                }
            } trailing: {
                KeyboardToolsDismissButton(
                    title: String(localized: "完成"),
                    accessibilityHint: String(localized: "返回键盘"),
                    minHeight: 44
                ) { dismiss() }
            }
            .frame(minHeight: 44)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    KeyboardToolsCard {
                        Text(detailsText)
                            .font(.callout)
                            .foregroundStyle(Color(uiColor: appearance.text(on: "key")))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, KeyboardToolsStyle.contentHorizontalInset)
                            .padding(.vertical, 12)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 4)

                    KeyboardToolsSection(title: String(localized: "操作")) {
                        primaryRecoveryRow
                        KeyboardToolsSeparator()
                        KeyboardToolsRow(
                            icon: "keyboard",
                            title: String(localized: "暂时改用\(ProductionInputAvailability.fallbackInputMethodName)")
                        ) {
                            restoreBuiltin()
                            dismiss()
                        }
                    }
                }
                .padding(.bottom, 12)
            }
            .sharpCandidateScrollEdges()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appearance.color("panel"))
        .dynamicTypeSize(.small ... .accessibility3)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { dismiss() }
    }

    @ViewBuilder
    private var primaryRecoveryRow: some View {
        if let recovery = route.recovery {
            switch recovery {
            case .openHostApp:
                KeyboardToolsRow(
                    icon: hostAppUnavailable ? "exclamationmark.circle" : "arrow.up.forward.app",
                    iconTint: hostAppUnavailable ? appearance.accentForeground : nil,
                    title: recovery.title,
                    detail: hostAppUnavailable ? String(localized: "没能打开，请回到主屏幕，轻点「松烟」。") : nil,
                    detailLineLimit: 2,
                    action: openHostAppForRecovery
                )
            case .reloadConfiguration:
                KeyboardToolsRow(icon: "arrow.clockwise", title: recovery.title) {
                    hostAppUnavailable = false
                    retryRoute(recovery)
                }
            case .saveBuiltin:
                KeyboardToolsRow(icon: "arrow.clockwise", title: recovery.title) {
                    hostAppUnavailable = false
                    retryRoute(recovery)
                }
            case .applyRecipe:
                KeyboardToolsRow(icon: "arrow.uturn.backward", title: recovery.title) {
                    hostAppUnavailable = false
                    retryRoute(recovery)
                }
            }
        } else {
            KeyboardToolsRow(
                icon: "arrow.clockwise",
                title: String(localized: "重新载入布局"),
                action: reloadLayouts)
        }
    }

    private func openHostAppForRecovery() {
        hostAppUnavailable = false
        guard let url = HostAppLink.settingsURL else {
            hostAppUnavailable = true
            route.notice = String(localized: "没能打开，请回到主屏幕，轻点「松烟」。")
            return
        }
        openHostApp(url) { accepted in
            hostAppUnavailable = !accepted
            if !accepted {
                route.notice = String(localized: "没能打开，请回到主屏幕，轻点「松烟」。")
            }
        }
    }

    private var detailsText: String {
        let candidates: [String?] = [
            route.notice,
            route.layoutNotice,
            route.notice == nil ? nil : route.message,
            route.layoutNotice == nil ? nil : route.layoutMessage,
            noticeSummary == nil ? String(localized: "一切正常，可以返回键盘继续输入。") : nil,
        ]
        var lines: [String] = []
        for entry in candidates {
            guard let text = entry?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                continue
            }
            if !lines.contains(text) { lines.append(text) }
        }
        return lines.joined(separator: "\n")
    }
}
