import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import OSLog
import SwiftUI
import UIKit

/// UIKit keyboard extension root controller. The panel and the host app's try-input area share
/// KeyboardPadSession + KeyboardController (the real Rime engine); commits go through UITextDocumentProxy.
///
/// Input behavior:
///   - Backspace: deletes a code inside a composition; calls deleteBackward() when it is empty.
///   - Space/Return: with candidates, confirms the highlighted one (librime may commit at once, as a
///     single commit); with an empty composition, inserts a space/newline through the proxy.
///   - Layout menu: picks among the internal layouts the current scheme supports.
///   - Globe key: all touch events go to handleInputModeList, keeping the system tap/long-press/swipe-up behavior.
///
/// Key feedback (KeyboardFeedbackService, shared with the host app):
///   - Clicks play through AVAudioPlayer, haptics through the shared generator.
///   - Without Full Access neither is called (public reports say they block the main thread for a long
///     time or fail silently in that state); typing is unaffected.
///
/// Typing works without Full Access: the engine writes to its own container (RimePaths.interactiveUserDirectory).
/// The system can terminate the extension at any time; engine startup (including first deployment) runs in the
/// background while the UI shows loading/error.
class KeyboardViewController: UIInputViewController {
    #if SONGYAN_PERF
        private var endPerformanceAppearance: (@Sendable () -> Void)?
    #endif
    nonisolated static let diagnosticLogger = Logger.keyboardExtension

    // UIKit may retain a dismissed input controller while creating its successor
    // in the same extension process. The process, not a controller's view, owns
    // the single librime engine. Reuse its session even if boot is still pending.
    private static let processSession: KeyboardPadSession = {
        // Register the candidate-area renderer (same default renderer as the host app).
        CandidateRenders.installDefault()
        var saved = UserDefaults.standard.string(forKey: AppSettings.selectedLayoutKey)
        #if DEBUG
            // Automation: `make sim-layout` overrides the layout through the App Group, avoiding the extension's private container.
            if let forced = KeyboardRecipeStore.sharedDefaults()?
                .string(forKey: DebugProbe.layoutOverrideKey)
            {
                saved = forced
            }
        #endif
        let layout = KeyboardLayoutKind(rawValue: saved ?? "") ?? .qwerty26
        let session = KeyboardPadSession(layout: layout)
        session.setHostVisibility(false)
        session.enablesOfflineBundledInput = true
        session.recordsRuntimeGrammarReceipts = true
        session.optionPreferencesDirectory = RimePaths.optionPreferencesDirectory()
        // Without Full Access the App Group is readable but not writable: persist a switch choice in
        // this container instead, so the engine restore reads the same choice back.
        session.optionFallbackDirectory = RimePaths.privateOptionPreferencesDirectory()
        return session
    }()
    /// The controller presenting the keyboard: the one the process session is bound to.
    /// Ownership of the session, the proxy and the shared route state moves only through
    /// `session.bind` in `viewWillAppear` and `session.unbind` in `unbindSharedProxy`.
    static var boundHost: KeyboardViewController? { processSession.host as? KeyboardViewController }
    var isBoundHost: Bool { Self.processSession.host === self }
    /// Every controller that loaded its view, weakly: a replaced one may never be
    /// `boundHost`'s previous value (it already unbound on disappear).
    private static let liveControllers = NSHashTable<KeyboardViewController>.weakObjects()
    /// Set when a newer controller appears while this one is still on screen.
    private var retiresPanelWhenHidden = false
    /// From `viewWillAppear` to `viewDidDisappear`. A window alone is not proof: a host
    /// can keep a dismissed controller's view attached.
    private(set) var isOnScreen = false
    /// From `viewDidAppear` to `viewWillDisappear`: the panel is fully shown, so a light/dark
    /// change is a live system toggle and may fade. Before that, the shared route may still
    /// hold the previous host app's scheme and must be corrected without animation.
    private(set) var isPresentationSettled = false
    /// This controller was the active one when its keyboard started to hide; only it may
    /// budget the next presentation, once off screen.
    private var preparesNextPresentation = false
    private let voiceStandby = VoiceCapture.Standby()
    private lazy var panelHostLifetime = KeyboardPanelHostLifetime { [weak self] in
        self?.isBoundHost ?? false
    }
    /// Process-wide: whether this process has ever reached ready. Separates a true cold start (first engine in
    /// the process) from an in-process re-boot; neither is a warm resume, and diagnostics must not call them
    /// "resume". It resets only in a new process, so it changes no engine behavior.
    static var processHasEverBeenReady = false

    var session: KeyboardPadSession!
    private var hostAppearanceToken: UUID?
    private var hostResumeTask: Task<Void, Never>?
    /// Full Access as read in `viewWillAppear`; `viewDidAppear` re-routes immediately if it changed.
    private var fullAccessAtWillAppear: Bool?
    private var controllerObservation: AnyCancellable?
    private var phaseObservation: AnyCancellable?
    /// The last frame of the keys, shown while the engine restarts (see `coverRestart`).
    var restartCover: UIView?
    /// Classification and entry time of this appearance, used to log warm/cold start duration at `.ready`.
    var appearanceBootClassification: KeyboardBootClassification?
    var appearanceEntryMonotonic: CFTimeInterval?
    var lastObservedPhaseLabel: String?
    var restartedDuringAppearance = false
    var hostingController: UIHostingController<ExtensionKeyboardPanel>?
    var panelHeightConstraint: NSLayoutConstraint?
    var panelInputView: FeedbackInputView?
    var lastLandscapeHeightLimit: (compact: Bool, limit: CGFloat?)?
    var hostingHeightConstraint: NSLayoutConstraint?
    var lastLayoutGeometry = ""
    var lifecycleGeometryEnabled = KeyboardLifecycleDiagnostics.isEnabled
    private lazy var initialPresentation = KeyboardInitialPresentation.load()
    lazy var presentation = ExtensionPresentationStatus(
        budget: initialPresentation.presentationBudget(compact: traitCollection.verticalSizeClass == .compact))
    private static let processRoute = ExtensionRouteStatus()
    var route: ExtensionRouteStatus { Self.processRoute }
    /// What the last applied route resolution showed, restored as-is when nothing changed.
    struct AppliedRoute {
        var key: String
        var reason: String
        var notice: String?
        var schemeName: String
    }
    static var applied: AppliedRoute?
    /// This controller's in-flight route refresh; each new refresh cancels the previous one.
    var routeTask: Task<Void, Never>?
    var selectionSaveTask: Task<Void, Never>?
    var selectionSaveInFlight = false
    /// Latest-wins gate for layout registry reads (per instance): only drops this instance's stale results.
    var layoutReadGate = LatestWinsReadGate()
    /// Polling task for learning-data transfer, alive only while visible (every 1-2 s).
    ///
    /// Started in `viewDidAppear`, cancelled in `viewWillDisappear` / `deinit`. Cancelling it does not cancel
    /// a backup/merge already running; that is owned by `KeyboardLearningTransfer`'s process-wide worker.
    var learningTransferPollTask: Task<Void, Never>?
    /// This appearance's Full Access, read once in `viewDidAppear`. `hasFullAccess`
    /// is a TCC IPC on the main thread; the poll read it twice every two seconds.
    /// Changing Full Access in Settings terminates the extension, so it holds.
    var pollFullAccess = false
    /// The host is in the background: the extension may be suspended at any
    /// moment, and a shared-container flock held then is a 0xdead10cc kill.
    var hostInBackground = false
    private var hostLifecycleObservers: [NSObjectProtocol] = []
    /// Set once this appearance has started its route refresh; `viewDidAppear` then skips a second read.
    var routeRefreshedThisAppearance = false
    // Runtime rescue only. A newly published shared generation supersedes it.
    static var rescuedRoute: String?
    static let selectedDefinitionKey = "keyboard.selectedLayoutDefinitionID"
    var markedDocument: UUID?
    var pendingMarked: MarkedComposition?
    var lastEchoedMarked: MarkedComposition?
    var markedBaselineContext: ProxyDocumentContext?
    var markedInsertionContext: ProxyDocumentContext?
    var keyboardOnlyComposition = false
    /// Marked text the host showed when the keyboard hid. Teardown cannot touch the
    /// proxy and the suspended engine drops the composition, so the host would keep an
    /// underlined composition the keyboard no longer has (the next key silently
    /// replaced it). Cancelled on the next appearance once the document is writable.
    /// Process-wide: iOS often returns with a new controller on the same session.
    static var orphanedMarked = false
    struct CancelledMarkedEcho {
        let document: UUID
        let context: ProxyDocumentContext
    }
    var cancelledMarkedEcho: CancelledMarkedEcho?
    /// The host applies one main-queue turn of proxy writes as a single batch with
    /// its unmark last, so a mark written after a commit in the same turn ends up
    /// as typed text. Such a mark waits in `deferredMarked` for the next turn.
    var hostTextFinalizedThisTurn = false
    var deferredMarked: MarkedComposition?
    /// Commits held by `joinCommits`, and the composition that belongs after them.
    var joinedCommit: String?
    var joinedMarked: MarkedComposition?
    var proxyContext: ProxyDocumentContext {
        ProxyDocumentContext(
            before: textDocumentProxy.documentContextBeforeInput,
            after: textDocumentProxy.documentContextAfterInput,
            selected: textDocumentProxy.selectedText)
    }
    /// The document this controller currently serves; nil until the first proxy contact.
    var activeDocumentID: UUID?
    /// Last text synced into the on-device language model and the document it belonged to,
    /// used to suppress duplicate UIKit callbacks and preserve internally tracked context
    /// when a host app hides `documentContextBeforeInput`.
    var lastSyncedNeuralContext: String?
    private var lastSyncedNeuralDocID: UUID?
    /// Orders asynchronous shared-selection saves. Only the newest request from
    /// the still-bound controller may publish a completion notice.
    var selectionSaveGeneration: UInt64 = 0
    var proxyWriteInProgress = false
    #if canImport(UIKit)
        /// Single tool document gateway for this keyboard session; created by the
        /// tool controller extension once, and dropped with the owned document.
        var toolDocumentGateway: ToolDocumentGateway?
        var toolDocumentGatewayDocument: UUID?
        /// Injected tool runtime (tool list + limits). nil until a script runtime or
        /// a test supplies it; then the panel and its toolbar entry stay absent.
        var toolConfiguration: ToolConfiguration?
        /// Whether the current panel build actually got a tool driver. Used to retry
        /// the build once the host document is attached, and to stop reinstalling.
        var toolPanelInstalledAvailable = false
    #endif
    var expectedContext: ProxyDocumentContext?
    /// Set in `viewWillAppear`; the proxy is first read once the host handoff settles.
    var hostDocumentAttachPending = false
    /// Pairs the live-controller count from `viewDidLoad` with `deinit`.
    private var loadedViewCounted = false
    /// One deferred trait re-read per main-queue turn. Every proxy write and every
    /// textDidChange asked for its own; during fast typing that was several proxy
    /// round trips per key for the same answer.
    var hostTraitsRefreshScheduled = false

    /// The single identity read. UIKit declares the identifier nonnull but an
    /// inactive proxy returns nil, so it is read through the Objective-C shim.
    /// Nil fails closed: local state is dropped (the host is never written), so a
    /// later read of the same UUID cannot revive an interrupted operation.

    #if DEBUG
        var timingProbeLink: CADisplayLink?
        var timingProbeStartedAt: CFTimeInterval = 0
        var timingProbeLastEmitAt: CFTimeInterval = 0
        var timingProbeLines = 0
        var timingProbeLastSignature = ""
        var timingProbeActive = false
    #endif

    // MARK: Lifecycle

    /// Release contract: a destroyed controller must leave no observer or in-flight route task behind.
    /// The session holds its host weakly, so process-wide shared state is not altered by this instance going away.
    deinit {
        if loadedViewCounted { KeyboardLiveObjects.controllers.decrement() }
        // viewWillDisappear is not guaranteed to pair, so retire the route task here too.
        routeTask?.cancel()
        routeTask = nil
        hostResumeTask?.cancel()
        // UIKit releases view controllers on the main thread.
        MainActor.assumeIsolated {
            // The poll can no longer become visible: stop starting new checks (a running transfer is owned by the service).
            stopLearningTransferPolling()
            hostLifecycleObservers.forEach(NotificationCenter.default.removeObserver)
            // UIKit keeps a replaced controller's input view alive (heap after four host
            // relaunches: one controller, but four FeedbackInputViews each still holding
            // its _UIHostingView). Those SwiftUI panels kept observing the process session
            // and re-rendered on every key, so typing got slower with every presentation.
            // Detached, the hosting view and its graph go with this controller.
            if hostingController != nil { KeyboardLiveObjects.panels.decrement() }
            hostingController?.view.removeFromSuperview()
        }
    }

    /// Keeps UIKit's own root input view and puts a FeedbackInputView inside it:
    ///   - the root's height constraint is how the system measures the keyboard;
    ///   - the child carries the current content budget and hosts the SwiftUI panel;
    ///   - the child's `.default` style keeps the existing look (the panel paints its own background).
    override func loadView() {
        super.loadView()
        let height = initialPresentation.shellHeight(compact: traitCollection.verticalSizeClass == .compact)
        let content = FeedbackInputView(
            frame: CGRect(x: 0, y: 0, width: 320, height: height), inputViewStyle: .default)
        content.backgroundColor = .clear
        content.clipsToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        panelInputView = content
        view.backgroundColor = .clear
        view.clipsToBounds = true
        #if DEBUG
            if UserDefaults.standard.bool(forKey: "keyboard.transientAttributionProbe") {
                view.backgroundColor = .magenta
            }
        #endif
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // Keep UIKit's registered root and size it through the standard height constraint. Below
        // required: during presentation and rotation UIKit holds its own required encapsulated height
        // on the root, and a required budget would break an arbitrary constraint to resolve the clash.
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: height)
        heightConstraint.identifier = "KeyboardPanel.primaryBudget"
        heightConstraint.priority = UILayoutPriority(999)
        panelHeightConstraint = heightConstraint
        heightConstraint.isActive = true
        logPanelGeometry("loadView")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        KeyboardStallReport.installMemoryWarningObserver()
        KeyboardLiveObjects.controllers.increment()
        loadedViewCounted = true

        // The host can go to the background without a disappearance (device log:
        // 30 s of polling while BackgroundRunning, then a 0xdead10cc kill on suspend).
        hostLifecycleObservers = [
            NotificationCenter.default.addObserver(
                forName: .NSExtensionHostDidEnterBackground,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hostMovedToBackground(true)
                    self?.stopPanelInteractions()
                }
            },
            NotificationCenter.default.addObserver(
                forName: .NSExtensionHostWillEnterForeground,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.hostMovedToBackground(false) }
            },
        ]

        // UIKit can change the keyboard window's light/dark trait while the
        // extension remains visible. Do not wait for a new host appearance cycle
        // to repaint the SwiftUI panel; the observed route drives its environment.
        syncSystemColorScheme(animated: false)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: KeyboardViewController, _) in
            controller.syncSystemColorScheme(animated: true)
        }
        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (controller: KeyboardViewController, _) in
            controller.syncPresentationSizeClass()
        }
        // The keyboard host may update its input view's environment without
        // changing the extension controller's own trait collection. Observe the
        // actual UIInputView too: it owns the system-backed keyboard surface.
        inputView?.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIInputView, _) in
            self?.syncSystemColorScheme(animated: true)
        }

        session = Self.processSession
        // Presentation geometry belongs to this controller, not processRoute.
        // Engine-ready observation: records how this appearance became ready (warm resume / in-process re-boot /
        // true cold start) with duration and memory, only on a real transition to `.ready`. Read-only diagnostics;
        // never triggers a boot or teardown on phase changes.
        phaseObservation = session.$phase
            .removeDuplicates()
            .sink { [weak self] phase in self?.noteEnginePhase(phase) }
        // The typed input view installed its budget constraint and self-sizing
        // contract in loadView, before any SwiftUI measurement or engine startup.
        controllerObservation = session.$controller.sink { [weak self] controller in
            guard let controller else { return }
            // @Published emits before assignment: use the new controller directly.
            // Session publishes on MainActor, including after retry/resource recovery.
            self?.updateHostTraits(on: controller)
            self?.syncSystemSideInsets(on: controller)
        }
        Self.liveControllers.add(self)
        // applyToolConfiguration owns installPanelHost; with no configuration (production default)
        // the tool list stays empty and no toolbar entry appears.
        installToolRuntime()
    }

    /// Builds the SwiftUI panel. Also called by `viewWillAppear` when UIKit shows a
    /// controller again after `retirePanelHost()`, and by the tool-runtime host when it
    /// injects a tool configuration after startup.
    func installPanelHost() {
        // Reinstalling must never leave an orphan hosting or duplicate observations.
        retirePanelHost()
        toolPanelInstalledAvailable = false
        session.otherPackageSwitch = { [weak self] entry in self?.selectOtherPackage(entry) }
        let toolPanelModel = toolPanelDriver().map { driver -> ToolPanelModel in
            let model = ToolPanelModel(driver: driver)
            driver.onChange = { [weak model] in model?.refresh() }
            return model
        }
        toolPanelInstalledAvailable = toolPanelModel != nil
        let toolPanel: ((@escaping () -> Void) -> AnyView)? = toolPanelModel.map { model in
            // The panel's own dismiss button/escape must end the run, not only hide
            // the overlay: model.dismiss() cancels the task and clears the session.
            { dismiss in
                AnyView(
                    ToolPanelView(
                        model: model,
                        dismiss: {
                            model.dismiss()
                            dismiss()
                        }))
            }
        }
        let toolPanelEntry: ((@escaping () -> Void) -> AnyView)? = toolPanelModel.map { _ in
            { [weak self] open in
                AnyView(
                    toolPanelToolbarEntry(
                        open: open,
                        isAvailable: { [weak self] in self?.toolPanelIsAvailable() ?? false }))
            }
        }
        let host = ExtensionKeyboardPanel(
            session: session, route: route, panelHostLifetime: panelHostLifetime,
            selectBuiltin: { [weak self] builtin in
                self?.selectBuiltin(builtin)
            },
            systemKeyboardSwitch: { [weak self] sender, event in
                guard let self, self.isBoundHost else { return }
                self.handleInputModeList(from: sender, with: event)
            }, retryRoute: { [weak self] operation in self?.retryRoute(operation) },
            restoreBuiltin: { [weak self] in
                self?.restoreBuiltinTemporarily()
            }, reloadLayouts: { [weak self] in self?.refreshLayoutRegistry() },
            selectDefinition: { [weak self] definition in
                guard let self, self.isBoundHost else { return }
                self.route.selectedLayoutID = definition.id
                UserDefaults.standard.set(definition.id, forKey: Self.selectedDefinitionKey)
            }, initialPresentation: initialPresentation, presentation: presentation,
            onAppearanceChange: { _ in
                // The root input view is transparent; the bottom-anchored content
                // paints the opaque skin surface itself, so an appearance change
                // needs no root-side repaint.
            },
            onPresentationBudgetChange: { [weak self] budget in
                self?.updatePresentationBudget(budget)
            },
            openHostApp: { [weak self] url, completion in
                HostAppLink.open(url, from: self, completion: completion)
            },
            dismissKeyboard: { [weak self] in
                guard let self, self.isBoundHost else { return }
                self.dismissKeyboard()
            }, toolPanel: toolPanel, toolPanelEntry: toolPanelEntry,
            voiceDocument: VoiceDocument(
                standby: voiceStandby,
                read: { [weak self] in
                    guard let self, isBoundHost, isOnScreen, !hostInBackground, !hostDocumentAttachPending,
                        hasFullAccess, !proxyWriteInProgress, let document = activeDocumentID,
                        stillOwns(document), textDocumentProxy.isSecureTextEntry != true
                    else { return nil }
                    return VoiceDocument.Field(id: document, context: proxyContext)
                },
                resume: { [weak self] in
                    guard let self else { return }
                    if textDocumentProxy.documentContextBeforeInput == nil, textDocumentProxy.hasText {
                        (session?.backend as? RimeBackend)?.resumeAfterDictation()
                    }
                    syncNeuralContext(force: true)
                }
            ))
        let hosting = UIHostingController(rootView: host)
        hosting.sizingOptions = []  // the input view owns external height, not phase content
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        // The bottom-anchored content paints the opaque skin surface itself
        // (loading/error/ready alike); the root and hosting layers stay clear
        // so the system's transient oversized frame is never filled.
        hosting.view.backgroundColor = .clear
        addChild(hosting)
        panelInputView!.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        hostingController = hosting
        KeyboardLiveObjects.panels.increment()
        // Bottom-anchored fixed-height hosting instead of four-edge pinning.
        // The bottom edge is stable; content keeps its exact height and vertical
        // position when the view service applies a transient oversized frame
        // during keyboard launch.
        // Same source as loadView: the initial hosting height is the fixed shell height.
        // The native root owns external height; the feedback child carries the current content budget.
        // Keep the hosting subtree in Auto Layout while the native root handles external sizing.
        let hostingHeight = hosting.view.heightAnchor.constraint(
            equalToConstant: panelInputView?.panelHeight
                ?? initialPresentation.shellHeight(compact: traitCollection.verticalSizeClass == .compact))
        hostingHeight.priority = .required
        hostingHeightConstraint = hostingHeight
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: panelInputView!.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: panelInputView!.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: panelInputView!.bottomAnchor),
            hostingHeight,
        ])
        logPanelGeometry("hostAttached")
    }

    /// Releases the SwiftUI panel of a controller another one has replaced. Hosts can
    /// keep replaced controllers alive (device: 26 live after 117 appearances in one
    /// process); each kept panel observed the session and re-rendered on every key,
    /// so typing took seconds and memory hit the extension limit.
    private func retirePanelHost() {
        guard let hosting = hostingController else { return }
        hosting.willMove(toParent: nil)
        hosting.view.removeFromSuperview()
        hosting.removeFromParent()
        hostingController = nil
        hostingHeightConstraint = nil
        retiresPanelWhenHidden = false
        KeyboardLiveObjects.panels.decrement()
    }

    /// Called on the controller that is appearing: every other live controller gives
    /// up its panel now, or once it is off screen if it is still animating out.
    private func retireReplacedPanels() {
        for other in Self.liveControllers.allObjects where other !== self {
            if !other.isOnScreen {
                other.retirePanelHost()
            } else {
                other.retiresPanelWhenHidden = true
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        #if SONGYAN_PERF
            endPerformanceAppearance = KeyboardPerformanceTrace.interval("appearance")
        #endif
        super.viewWillAppear(animated)
        // No proxy read is safe until the host state arrives (viewDidAppear or the first
        // text/selection callback); reading earlier crashes in documentIdentifier.
        hostDocumentAttachPending = true
        isOnScreen = true
        preparesNextPresentation = false
        retiresPanelWhenHidden = false
        if hostingController == nil { installPanelHost() }
        // Each `hasFullAccess` read is a TCC IPC on the main thread; read once per appearance.
        let fullAccess = hasFullAccess
        pollFullAccess = fullAccess
        // Re-read the Host app's script store off-main; only rebuilds on a real change.
        refreshScriptToolRuntimeIfNeeded(isFullAccess: fullAccess)
        adoptPresentationShell()
        #if DEBUG
            DebugProbe.reportEnvironment(role: "keyboardExtension")
        #endif
        lifecycleGeometryEnabled = KeyboardLifecycleDiagnostics.isEnabled
        logPanelGeometry("willAppear")
        KeyboardLifecycleDiagnostics.emit(
            "viewWillAppear",
            [
                "controller": KeyboardLifecycleDiagnostics.identity(self),
                "session": KeyboardLifecycleDiagnostics.identity(session),
                "ready": session?.controller != nil ? "1" : "0",
                "route": session?.runningRouteKey?.diagnosticDescription ?? "-",
            ])
        // Record warm resume and cold start separately: whether a ready engine existed on entry, and whether this
        // process has ever been ready. Diagnostics must not call either "resume".
        let hadReadyEngineAtEntry: Bool = {
            guard let session else { return false }
            if case .ready = session.phase { return session.controller != nil }
            return false
        }()
        let bootKind = KeyboardBootClassification(
            hadReadyEngineAtEntry: hadReadyEngineAtEntry,
            processHasEverBeenReady: Self.processHasEverBeenReady)
        appearanceBootClassification = bootKind
        appearanceEntryMonotonic = KeyboardLifecycleDiagnostics.monotonic
        restartedDuringAppearance = false
        // A fresh view controller subscribes to the process-owned session in
        // viewDidLoad. Combine immediately replays `.ready` before this appearance
        // is classified; record it as an already-ready engine, not a new cold boot.
        if hadReadyEngineAtEntry { Self.processHasEverBeenReady = true }
        KeyboardLifecycleDiagnostics.emit(
            "appearanceBootKind",
            [
                "controller": KeyboardLifecycleDiagnostics.identity(self),
                "boot": bootKind.rawValue,
                "cold": bootKind.isCold ? "1" : "0",
                "hadReadyEngine": hadReadyEngineAtEntry ? "1" : "0",
                "processHasEverBeenReady": Self.processHasEverBeenReady ? "1" : "0",
                "route": session?.runningRouteKey?.diagnosticDescription ?? "-",
            ])
        // Key feedback: declare this process's capabilities (system click and haptics both need Full Access in a
        // keyboard extension; playInputClick without it has public reports of blocking the main thread) and refresh
        // the shared preferences so host-app changes apply. Warm-up happens in the panel's onAppear.
        KeyboardFeedbackService.shared.setProcessCapabilities(
            keyClicksAllowed: fullAccess,
            hapticsAllowed: fullAccess)
        // Without Full Access the App Group is read-only: choices stay in memory for the session.
        KeyboardRecipeStore.canWriteSharedContainer = fullAccess
        KeyboardFeedbackService.shared.refreshPreferences()
        // Appearance (skin + candidate-area layout) is re-read via the `hostBindingTick` increment below
        // (the panel's `onChange(of: hostBindingTick)`); no separate notification, or each appearance would read twice.
        // A previous controller still bound must lose the session before any shared-composition
        // clear: the clear re-enters the host's writers, and that controller's `textDocumentProxy`
        // may already be invalid (lock screen, host suspension). Until `bind(self)` below the
        // session has no host, exactly as when the previous controller unbound on disappear.
        let previousController = Self.boundHost
        let isSameLiveHost = previousController === self
        if let previousController, !isSameLiveHost { session.unbind(previousController) }
        retireReplacedPanels()
        session.setHostVisibility(true)
        if let previousController, !isSameLiveHost {
            previousController.endPresentationGeometry()
            previousController.detachFromHostWithoutUsingProxy()
        }
        hostResumeTask?.cancel()
        // Issue the token before any await. A former controller's queued resume
        // cannot publish over this appearance or reopen a session after host loss.
        let appearanceBackend = session.backend
        let appearanceToken = appearanceBackend?.beginHostAppearance()
        appearanceBackend?.reloadNeuralSettings()
        hostAppearanceToken = appearanceToken
        // Rebinding a **valid** host must never reuse the previous host's librime
        // composition — disappear→appear, cross-app return, and keyboard dismissed then
        // raised all leave the session unbound (the previous controller already unbound
        // during `viewWillDisappear`). The old implementation only cleared when a
        // *different* controller was still bound, so those regular paths kept stale
        // composition that then followed the new host. Clearing is correct only here,
        // on the appear path, while no host is bound; the teardown / host-loss paths
        // never clear composition and never touch an invalid proxy.
        let wasComposingOnRebind = session.controller?.snapshot.isComposing ?? false
        if wasComposingOnRebind && !isSameLiveHost {
            if session.backend?.hostInputIsReady != false {
                KeyboardLifecycleDiagnostics.emit(
                    "compositionClearedOnRebind",
                    [
                        "controller": KeyboardLifecycleDiagnostics.identity(self),
                        "wasComposing": "1",
                        "sameLiveHost": isSameLiveHost ? "1" : "0",
                    ])
                clearComposition()
            } else {
                KeyboardLifecycleDiagnostics.emit(
                    "compositionDiscardedWithSuspendedSession",
                    [
                        "controller": KeyboardLifecycleDiagnostics.identity(self)
                    ])
            }
        } else if wasComposingOnRebind {
            // Visible even when no clear is needed (same live host), so a real run can
            // tell "there was nothing to clear" apart from "the clear never ran".
            KeyboardLifecycleDiagnostics.emit(
                "compositionKeptOnRebind",
                [
                    "controller": KeyboardLifecycleDiagnostics.identity(self),
                    "sameLiveHost": isSameLiveHost ? "1" : "0",
                ])
        }
        // One ownership point: from here the session calls only this controller.
        session.bind(self)
        // The route is process-wide and still carries the last host app's scheme; correct it
        // before the first frame so a light app does not open on dark keys (or the reverse).
        // Only the bound controller may write it, so this follows `bind`.
        syncSystemColorScheme(animated: false)
        syncPresentationSizeClass()
        // A resumed session is refreshed only when the queued work has completed.
        // The old snapshot is not evidence that the suspended engine is usable.
        // Explicit host-binding event, replacing the app-active notification that never fires in an extension;
        // drives the panel to re-read appearance/layout (unlock, cross-app return, new controller takeover).
        route.hostBindingTick &+= 1
        session.resetHostContext()
        fullAccessAtWillAppear = fullAccess
        // Resolve the active route first so cold-start RimeEngine boot does not wait behind
        // layout registry or secondary published-keyboard reads on the serial resource queue.
        refreshRouteOncePerAppearance()
        refreshLayoutRegistry()
        refreshPublishedKeyboards()
        if let appearanceBackend, let appearanceToken,
            !appearanceBackend.hostInputIsReady
        {
            let resumeStarted = ProcessInfo.processInfo.systemUptime
            hostResumeTask = Task { @MainActor [weak self, weak appearanceBackend] in
                guard let self, let appearanceBackend,
                    self.isBoundHost,
                    self.hostAppearanceToken == appearanceToken,
                    self.session.backend === appearanceBackend
                else { return }
                let ready = await appearanceBackend.resumeSessionForHostAppearance(token: appearanceToken)
                guard self.isBoundHost,
                    self.hostAppearanceToken == appearanceToken,
                    self.session.backend === appearanceBackend
                else { return }
                self.hostResumeTask = nil
                let failed = appearanceBackend.inputUnavailableReason != nil
                if ready || failed {
                    KeyboardLifecycleDiagnostics.emit(
                        "engineSessionRestored",
                        [
                            "outcome": ready ? "ready" : "failed",
                            "ms": String(format: "%.1f", (ProcessInfo.processInfo.systemUptime - resumeStarted) * 1000),
                        ])
                    self.session.controller?.session.refresh()
                    self.cancelOrphanedMarked()
                    self.syncNeuralContext(force: true)
                }
            }
        }
        Self.diagnosticLogger.debug(
            """
            session activated pid=\(KeyboardLifecycleDiagnostics.processIdentifier, privacy: .public) \
            controller=\(KeyboardLifecycleDiagnostics.identity(self), privacy: .public) \
            session=\(KeyboardLifecycleDiagnostics.identity(self.session), privacy: .public)
            """)
    }

    /// `needsInputModeSwitchKey` is answered by the proxy's controller state, so it
    /// waits for the host document attach like every other proxy read (device crash
    /// in `-[_UITextDocumentInterface _controllerState]` from `viewWillAppear`).
    /// Read once per appearance: in an extension UIKit logs "called before a connection
    /// was established" on every read (its forwarding interface is never set), though
    /// the controller state it returns is already current here.
    func syncInputModeSwitchKey() {
        guard !hostDocumentAttachPending, isBoundHost else { return }
        let needed = needsInputModeSwitchKey
        // The app validates new/imported layouts against this real requirement. Read once per
        // appearance; only a changed value is written, on a background queue.
        KeyboardSystemRequirements.recordNeedsInputModeSwitchKey(needed)
        if route.needsInputModeSwitchKey != needed { route.needsInputModeSwitchKey = needed }
    }

    private func stopPanelInteractions() {
        voiceStandby.clear()
        panelHostLifetime.notifyDisappearance(name: .keyboardPanelHostWillDisappear)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        liftRestartCover(animated: false)
        isPresentationSettled = false
        hostDocumentAttachPending = false
        preparesNextPresentation = isBoundHost
        endPresentationGeometry()
        selectionSaveGeneration &+= 1
        hostAppearanceToken = nil
        hostResumeTask?.cancel()
        hostResumeTask = nil
        // The keyboard is about to hide: stop the learning-transfer poll (a transfer already running continues).
        stopLearningTransferPolling()
        routeRefreshedThisAppearance = false
        if isBoundHost { endPresentationNotices() }
        #if DEBUG
            stopTimingProbe()
        #endif
        // The panel loses its rendering host: in-process notification that cancels press/long-press gestures and ends
        // the Taptic session. Extension-safe replacement for `UIApplication.willResignActiveNotification`, which
        // never fires in a keyboard extension. Independent of the active guard: the own panel must stop gestures
        // even if this controller already yielded.
        stopPanelInteractions()
        // Retire this controller's own tasks whether or not it is still active; only unbinding the shared
        // proxy/session is guarded (a new controller may already own the process-wide state).
        let isActive = isBoundHost
        KeyboardLifecycleDiagnostics.emit(
            "viewWillDisappear",
            [
                "controller": KeyboardLifecycleDiagnostics.identity(self),
                "active": isActive ? "1" : "0",
                "phase": phaseLabel(session?.phase),
                "route": session?.runningRouteKey?.diagnosticDescription ?? "-",
            ])
        routeTask?.cancel()
        routeTask = nil
        layoutReadGate.invalidate()
        if isActive {
            session?.controller?.cancelTier3Trigger()
            (session?.backend as? RimeBackend)?.trimNeuralMemory()
            unbindSharedProxy()
        }
        Self.diagnosticLogger.debug(
            """
            session deactivated pid=\(KeyboardLifecycleDiagnostics.processIdentifier, privacy: .public) \
            active=\(self.isBoundHost, privacy: .public)
            """)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
        // A controller that claimed the keyboard in the meantime owns the next presentation.
        if preparesNextPresentation, Self.boundHost == nil { prepareNextPresentationGeometry() }
        preparesNextPresentation = false
        if retiresPanelWhenHidden, !isBoundHost { retirePanelHost() }
    }

    override func viewDidAppear(_ animated: Bool) {
        #if SONGYAN_PERF
            defer {
                endPerformanceAppearance?()
                endPerformanceAppearance = nil
            }
        #endif
        super.viewDidAppear(animated)
        // The keyboard window's system edge-gesture gate holds touch-down for keys in the
        // outer columns (the 9-key rails, Delete, Return) until it gives up on an edge
        // swipe, so those keys reacted late in fast typing. Keys must react at once.
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
        attachToHostDocument()
        checkDocumentOwnership()
        // A controller's initial trait can be unspecified until UIKit attaches
        // its input view to a host. Resolve once more while actually visible; the system
        // backdrop has already switched, so a fade here would show mismatched keys.
        syncSystemColorScheme(animated: false)
        isPresentationSettled = true
        syncPresentationSizeClass()
        // A height iOS kept from before this appearance is only trusted once on screen.
        syncPresentedHeight()
        // The live document/keyboard connection is now attached. Full Access
        // can resolve after willAppear; use its visible value for click feedback
        // rather than leaving this appearance pinned to an early false reading.
        let fullAccess = hasFullAccess
        KeyboardFeedbackService.shared.setProcessCapabilities(
            keyClicksAllowed: fullAccess,
            hapticsAllowed: fullAccess)
        KeyboardRecipeStore.canWriteSharedContainer = fullAccess
        // Lets the host app truthfully show "keyboard added with Full Access allowed".
        if fullAccess {
            KeyboardPresenceStamp.recordFullAccessSeen()
            // Switches kept while Full Access was off go into the shared record, in save order with
            // other selection writes, so the host app shows the same choice as the keyboard.
            Task.detached(priority: .utility) {
                try? await EngineOpQueue.async { KeyboardRecipeStore.promotePrivateChoices() }
            }
        }
        if let early = fullAccessAtWillAppear, early != fullAccess {
            KeyboardLifecycleDiagnostics.emit(
                "fullAccessResolvedAfterWillAppear",
                [
                    "early": early ? "1" : "0", "now": fullAccess ? "1" : "0",
                ])
            fullAccessAtWillAppear = fullAccess
        }
        refreshRouteOncePerAppearance()
        refreshHostTraits()
        syncNeuralContext(force: true)
        KeyboardLifecycleDiagnostics.emit(
            "viewDidAppear",
            [
                "controller": KeyboardLifecycleDiagnostics.identity(self),
                "phase": phaseLabel(session?.phase),
                "route": session?.runningRouteKey?.diagnosticDescription ?? "-",
            ])
        KeyboardStallReport.appeared()
        pollFullAccess = fullAccess
        #if DEBUG
            S0Probe.extensionDidAppear(textDocumentProxy, hasFullAccess: fullAccess)
        #endif
        Self.diagnosticLogger.debug(
            """
            keyboard appeared hasFullAccess=\(self.pollFullAccess, privacy: .public) \
            needsInputModeSwitchKey=\(self.route.needsInputModeSwitchKey, privacy: .public)
            """)
        // The keyboard is now truly visible: start the learning-transfer poll (every 2 s, only while visible).
        hostInBackground = false
        startLearningTransferPolling()
        #if DEBUG
            startTimingProbeIfEnabled()
        #endif
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        // UIKit delivers these only once the host state has arrived, so the first one
        // may attach before viewDidAppear.
        attachToHostDocument()
        // A focus/field change (including switching into or out of a forced
        // light/dark field) is announced here; refresh so the keyboard surface
        // follows the newly focused field before the next key.
        checkDocumentOwnership()
        refreshHostTraits()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        attachToHostDocument()
        checkDocumentOwnership()
        refreshHostTraits()
        syncNeuralContext()
        #if DEBUG && SONGYAN_S0_PROBE
            S0Probe.contextAfterChange(event: "text") { [weak self] in self?.s0ProbeProxy() }
        #endif
        // Hosts that clear the field on send may report the change before `hasText`
        // reflects it; read once more on the next turn.
        scheduleHostTraitsRefresh()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        // Distinct positions can have identical proxy windows. Invalidate a
        // pending dictation even then, except for our own write and its same-turn echo.
        if !proxyWriteInProgress, !hostTextFinalizedThisTurn, isBoundHost {
            session?.controller?.hostContextGeneration &+= 1
        }
        attachToHostDocument()
        checkDocumentOwnership()
        refreshHostTraits()
        syncNeuralContext()
        #if DEBUG && SONGYAN_S0_PROBE
            S0Probe.contextAfterChange(event: "selection") { [weak self] in self?.s0ProbeProxy() }
        #endif
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        voiceStandby.clear()
        session?.controller?.cancelTier3Trigger()
        session?.controller?.trimGlideMemory()
        (session?.backend as? RimeBackend)?.trimNeuralMemory()
    }

    func syncNeuralContext(force: Bool = false) {
        guard isOnScreen, !hostInBackground, !hostDocumentAttachPending, !proxyWriteInProgress, isBoundHost,
            let backend = session?.backend as? RimeBackend
        else { return }
        if textDocumentProxy.isSecureTextEntry == true {
            voiceStandby.clear()
            session?.controller?.cancelTier3Trigger()
            lastSyncedNeuralContext = nil
            backend.setNeuralEnabled(false)
            backend.trimNeuralMemory()
            return
        }
        backend.setNeuralEnabled(true)
        // Never overwrite LM context while composing, decoding, or holding inline marked text:
        // UIKit fires textDidChange/selectionDidChange on every marked-text update, and
        // documentContextBeforeInput includes the uncommitted preedit, which would both poison
        // context and wipe cand_pool.
        let isComposing =
            markedDocument != nil || pendingMarked != nil || deferredMarked != nil
            || session?.controller?.isComposingOrDecoding == true
        if isComposing { return }

        let docID = RimeDocumentIdentifier(textDocumentProxy) as UUID?
        let switchedDocument = (docID != lastSyncedNeuralDocID)
        if switchedDocument {
            if lastSyncedNeuralDocID != nil { backend.trimNeuralMemory() }
            lastSyncedNeuralDocID = docID
            lastSyncedNeuralContext = nil
        }

        let rawBefore = textDocumentProxy.documentContextBeforeInput
        if rawBefore == nil, !switchedDocument, textDocumentProxy.hasText {
            // A host may hide the left context. Discard the previous prefix
            // only when it has moved to the right of the caret.
            guard let previous = lastSyncedNeuralContext, !previous.isEmpty,
                textDocumentProxy.documentContextAfterInput?.hasPrefix(previous) == true
            else { return }
        }

        let before = rawBefore ?? ""
        if !force && !switchedDocument && before == lastSyncedNeuralContext { return }
        lastSyncedNeuralContext = before
        backend.setNeuralContext(before)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        logPanelGeometry("willLayout", deduplicate: true)
        // needsInputModeSwitchKey is synced at the host attach, not per layout:
        // every key re-lays out, and each read asked UIKit for the proxy state.
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncPresentedHeight()
        placeHostingView()
        syncSystemSideInsets()
        logPanelGeometry("didLayout", deduplicate: true)
    }
}

extension KeyboardViewController {
    /// A keyboard narrower than its scene sits between room the system keeps for itself (the
    /// globe and dictation of an iPhone in landscape).
    func syncSystemSideInsets(on given: KeyboardController? = nil) {
        guard let controller = given ?? session?.controller, isViewLoaded, let scene = view.window?.windowScene
        else { return }
        let sceneWidth = scene.coordinateSpace.bounds.width
        let width = view.bounds.width
        guard width > 0, sceneWidth > 0 else { return }
        controller.updateSystemInsetsSides(sceneWidth - width > 1)
    }
}
#if DEBUG && SONGYAN_S0_PROBE
    extension KeyboardViewController {
        /// The document proxy for a deferred S0 probe sample, or nil once this controller no longer
        /// owns the host or is off screen: a proxy must never be read after teardown.
        func s0ProbeProxy() -> UITextDocumentProxy? {
            guard isOnScreen, isBoundHost, !hostDocumentAttachPending else { return nil }
            return textDocumentProxy
        }
    }
#endif
