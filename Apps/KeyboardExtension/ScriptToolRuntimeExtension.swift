#if canImport(UIKit)
    import Foundation
    import ScriptAddonKit
    import ToolKit

    /// The extension's ToolToolProviding implementation: the script runtime is one provider, so the
    /// panel and the write path keep seeing ToolKit's TextTool and never branch on what a tool is.
    struct ScriptToolProvider: ToolToolProviding {
        var tools: [any TextTool]
    }

    extension ScriptToolRuntime {
        /// Builds a ToolKit configuration from the HostApp's shared script store. Returns nil when no
        /// enabled, confirmed script exists: the toolbar/panel entry then stays hidden.
        static func storeConfiguration(
            configuration: ScriptToolConfiguration = .shipped, isFullAccess: Bool,
            root: URL? = ScriptAddonDirectory.sharedRoot(),
            secrets: (any ScriptSecretStore)? = nil
        ) -> ToolConfiguration? {
            guard let root else { return nil }
            let catalog = ScriptAddonCatalog(
                root: root, runtimeLimits: configuration.runtimeLimits,
                sessionLimits: configuration.toolLimits, isFullAccess: isFullAccess,
                secrets: secrets ?? ScriptAddonDirectory.secretStore())
            let tools = catalog.load().tools
            guard !tools.isEmpty else { return nil }
            return ToolConfiguration(
                provider: ScriptToolProvider(tools: tools), limits: configuration.toolLimits)
        }
    }

    extension KeyboardViewController {
        /// Installs the panel host once from viewDidLoad without blocking the main thread on
        /// App Group directory enumeration or TCC `hasFullAccess` IPC. Script tools are loaded
        /// off-main on `viewWillAppear` via `refreshScriptToolRuntimeIfNeeded(isFullAccess:)`.
        func installToolRuntime() {
            installPanelHost()
        }

        /// Re-reads the shared store off the main thread on appearance so adding, deleting,
        /// enabling or re-confirming a script in the Host app is picked up without stalling
        /// keyboard popup. Rebuilds the panel only when the effective tool list actually changed.
        func refreshScriptToolRuntimeIfNeeded(isFullAccess: Bool) {
            Task { @MainActor [weak self] in
                let desired = try? await KeyboardResourceReadQueue.async {
                    ScriptToolRuntime.storeConfiguration(isFullAccess: isFullAccess)
                }
                guard let self, self.isOnScreen else { return }
                let desiredFingerprint = ScriptAddonCatalog.fingerprint(of: desired?.provider.tools ?? [])
                let currentFingerprint = ScriptAddonCatalog.fingerprint(
                    of: self.toolConfiguration?.provider.tools ?? [])
                if desiredFingerprint == currentFingerprint { return }
                self.applyToolConfiguration(desired)
            }
        }

    }
#endif
