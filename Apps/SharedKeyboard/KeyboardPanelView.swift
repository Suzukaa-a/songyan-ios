import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import SwiftUI
import UIKit
import VoiceKit

private struct KeyboardPanelHostLifetimeKey: EnvironmentKey {
    static var defaultValue: KeyboardPanelHostLifetime? { nil }
}

extension EnvironmentValues {
    var keyboardPanelHostLifetime: KeyboardPanelHostLifetime? {
        get { self[KeyboardPanelHostLifetimeKey.self] }
        set { self[KeyboardPanelHostLifetimeKey.self] = newValue }
    }
}

private struct KeyboardInputLanguageKey: EnvironmentKey {
    static var defaultValue: InputLanguage { .simplifiedChinese }
}

extension EnvironmentValues {
    /// Input language of the scheme being typed, for labels the keyboard draws itself (keycap faces,
    /// composition badge): those need the glyph forms of Japanese / Traditional / Simplified Chinese.
    /// The scheme decides it, not the system or app language.
    var keyboardInputLanguage: InputLanguage {
        get { self[KeyboardInputLanguageKey.self] }
        set { self[KeyboardInputLanguageKey.self] = newValue }
    }
}

func rebindPanelHostObserver(
    _ observer: Any, selector: Selector,
    from old: KeyboardPanelHostLifetime?,
    to new: KeyboardPanelHostLifetime?
) {
    NotificationCenter.default.removeObserver(observer, name: .keyboardPanelHostWillDisappear, object: old)
    guard let new else { return }
    NotificationCenter.default.addObserver(
        observer, selector: selector,
        name: .keyboardPanelHostWillDisappear, object: new)
}

/// Shared by the host app and the extension; fixed 54pt key rows, the composition area grows upward, and the background extends into the safe area.
///
/// Keyboard pages (pure UI state; no engine state or user Chinese-layout choice changes):
///  - Letters: composition input for the current Chinese layout; in English mode letters commit directly (session semantics).
///  - 123: digits and punctuation confirm the composition first, except when entering an amount.
///  - #+=: more symbols, also direct literal input.
public struct KeyboardPanelView: View {
    @ObservedObject var controller: KeyboardController
    @Environment(\.keyboardPanelHostLifetime) private var panelHostLifetime
    @Environment(\.verticalSizeClass) var verticalSizeClass
    @Environment(\.keyboardAppearance) var appearance
    /// Shared key feedback (same service and switch as the host app; trigger points: handleKey/emitSelectionFeedback).
    var feedback: KeyboardFeedbackService { .shared }
    let onSelectLayout: ((KeyboardLayoutKind) -> Void)?
    /// Joint switch callback for an explicitly associated definition (input.schemaID): layout and bound schema are handed to the session together.
    let onSelectLayoutBound: ((KeyboardLayoutKind, String) -> Void)?
    let systemKeyboardSwitch: ((UIView, UIEvent) -> Void)?
    let keyAlternates: ((KeyCap) -> [KeyCap])?
    let layoutRegistry: LayoutRegistry?
    let selectedLayoutID: String?
    let allowsCursorMovement: Bool
    /// Host binding generation: incremented each time the extension gets a new host (`viewWillAppear`); stays 0 in the host app.
    /// Used to re-read host-dependent external state (quick symbols live in the App Group and may be rewritten by another process).
    let hostBindingTick: Int
    let shuangpinHints: ShuangpinHintSnapshot?
    let shuangpinHintRevision: UInt64
    let statusMessage: String?
    let onStatusDetails: (() -> Void)?
    let additionalTools: AnyView?
    /// Rows injected by the host into the "Insert" card (repeat last input, date/time).
    let insertTools: AnyView?
    /// Host-built tool panel content; the closure receives the panel's own dismiss action, so this
    /// shared view keeps no tool or engine dependency. Nil in builds without tools.
    let toolPanel: ((@escaping () -> Void) -> AnyView)?
    /// Host-supplied idle-toolbar slot descriptor that opens `toolPanel`. Rendered through
    /// `idleTool` so it shares skin contrast, sizing, press physics, and haptics with sibling slots.
    let toolPanelEntry: IdleToolbarSlotEntry?
    /// Injected by the extension; nil in the app's own trial area (there the app is already open).
    let openHostApp: ((URL, @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Extension-only real dismissal for the wide-screen header button. Nil in the app trial.
    let dismissKeyboard: (() -> Void)?
    /// Opens live drag-to-resize height adjustment directly on the keyboard surface.
    let onStartHeightResize: (() -> Void)?
    /// Candidate-area presentation config (the third user-customizable layer: the candidate area beyond key layout and skin).
    /// The stored property is named apart from the same-named candidate bar view.
    private let candidateBarDefinition: CandidateBarDefinition
    @State private var popupSurface: UIView = KeyboardPopupHostView()
    @State var showsUtilitiesMenu = false
    @State var showsSymbolLibrary = false
    @State var showsToolPanel = false
    @State var quickContentSection = "symbols"
    @State var quickContentCategory: String?
    @State private var idleToolbarEnabled = KeyboardIdleToolbarPreferences.defaultEnabled
    @State private var idleToolbarLayout = IdleToolbarLayout.default
    @Environment(\.voiceDocument) private var voiceDocument
    @State private var voiceEnabled = false
    @State private var voiceExpanded = false
    @StateObject private var voiceRemote = VoiceKeyRemote()
    /// Off from the first key until input has rested, see `IdleToolbarInput.showsInput`.
    @State var toolbarRested = true
    @State private var voiceReview: PendingVoiceReview?
    /// Set only when the system refused the hop to the app; nothing is claimed on success.
    @State var hostAppUnavailable = false
    @AccessibilityFocusState var utilitiesTitleFocused: Bool
    /// Reading-row height granted by the host (the host is the sole height owner; the panel only lays out to the granted value).
    let readingRowReserved: Bool
    /// Where the readings show; `.candidateBar` reserves no row (see `inlineReadingsActive`).
    let readingPlacement: ReadingPlacement
    private let candidateAreaReserved: Bool
    /// Key-row height chosen by the Host (standard size-class height, or the
    /// height that fills a viewport UIKit kept at an earlier budget). nil = size class.
    private let keyHeightOverride: CGFloat?
    /// Candidate-area height and blank top the Host fitted into the shared shell
    /// (`KeyboardPanelGeometry.fit`); nil/0 = the configured candidate budget.
    private let candidateBandHeight: CGFloat?
    private let topSlack: CGFloat
    private let readingRowBandHeight: CGFloat?
    /// Height cut off the top of the topmost band (`KeyboardPanelFit.topTrim`): that band
    /// draws its content this much taller, bottom-aligned, so only blank space goes.
    private let topTrim: CGFloat
    /// Reports eligibility facts (physical definition content) to the host, not heights.
    let onReadingRowReport: ((CandidateReadingRowReport) -> Void)?
    /// The toolbar's one-handed button; nil where this surface offers no one-handed mode.
    let oneHand: OneHandToolbarControl?
    /// Ratio of narrowed one-handed width to full panel width (`1.0` when full-width).
    let oneHandWidthRatio: Double
    @State var page: KeyboardPage = .letters
    /// Panel-local symbol language chosen by a language/symbol key. It overrides the selected
    /// page's default and the controller punctuation state for this keyboard session only; the
    /// engine input mode and the current composition are never touched.
    @State var symbolMarksOverride: KeyboardNumericMarks?
    /// The symbol page's open category; every visit starts on 常用.
    @State var phoneSymbolCategoryID = SymbolPageTable.commonCategoryID
    /// The row symbol page opens on its extra page of everyday marks when the pairing reaches them
    /// nowhere else; its page switch turns to the usual rows. Every visit starts on the extra page.
    @State var showsEverydayMarksPage = true
    /// 锁定 on the symbol page: stay there after a symbol. Session-only, never stored.
    @State var symbolPageLocked = false
    /// Whether a symbol has been entered on the current number/symbol page (used to return to letters after space); reset on every page change.
    @State private var typedOnSymbolPage = false
    @StateObject var quickSymbols = T9QuickSymbolModel()
    /// The symbol library behind the 9-key symbol page's themed tabs and recents.
    /// Read only when that page opens; the page inserts through `handleKey` and
    /// only reports uses, so the model's own insert exit is never called.
    @StateObject var symbolLibrary = SymbolLibraryModel(onInsert: { _ in false }, loadsImmediately: false)
    /// Symbols typed on the open 9-key symbol page, recorded as recents when it closes.
    @State var pendingSymbolUses: [String] = []
    @State var showsAllCandidates = false
    @State var localLayoutID: String?
    /// Layout/scheme switch hint: consumes only the real-switch event token from controller.successfulChange,
    /// shows a brief sublabel that fades out; number/symbol page switches and view rebuilds do not trigger it.
    @State var layoutHintToken: UUID?
    @State var layoutHintName: String?
    /// The input method the last switch landed on: only a switch away from it names the new one.
    @State var announcedSchemaID: String?
    /// Feedback lifecycle session token (returned by prepare; handed back to end(token:) on disappear).
    @State private var feedbackLifecycleToken = 0
    /// Last settled rail/reading-row choices, shown inert while the next key's
    /// engine queries are outstanding (see `displayedT9RailChoices`). Rail taps
    /// are validated after settlement; the separate reading row remains inert. A reference
    /// box on purpose: remembering them must not invalidate the panel (a `@State`
    /// write from `onChange` cost one extra full render per key); they are only
    /// read on the render the next key's controller update already causes.
    @State private var choiceHold = HeldReadingChoices()
    @State var keyAreaGeneration = 0
    /// The key area's opacity: the keys fade in after a switch of input method or layout.
    @State var switchFade = 1.0
    /// A symbol page entered with a live composition keeps its candidate row for
    /// the whole visit (see `readingRowReport`).
    @State private var symbolPageKeepsCandidates = false
    var heldT9RailChoices: T9RailChoices? { choiceHold.rail }
    var heldReadingRowContent: CandidateReadingRowContent? { choiceHold.row }

    @State var definitionMemo = DefinitionResolutionMemo()
    @State var pageMemo = PageResolutionMemo()
    @State var jumpMemo = JumpTargetsMemo()
    /// The real key-area width, recorded by the root GeometryReader before the panel body builds.
    @State var widthBox = KeyboardPanelWidthBox()
    /// Per-physical wide-screen dock, read at presentation/layout changes (never per key).
    @State private var contentDock: KeyboardContentDock
    /// The user's split width and side margin, re-read at presentation like the dock (never per key).
    @State var widthSettings = KeyboardWidthPreferences.current
    /// Where the 9-key keyboard shows its candidates on a wide screen; re-read like the dock.
    @State var nineKeyCandidateSide = NineKeyCandidateSidePreferences.current
    /// The side column's last real candidates, shown while the next key is still being decoded.
    @State var sideCandidateHold = SideCandidateHold()
    /// The side column's cross-fade when its candidates change (opacity only).
    @State var sideCandidateFade = 1.0
    @State var sideCandidateOutgoing = 0.0
    /// Candidates the strip shows whole: expanded, it stays as the first row and the list below
    /// starts after them.
    @State var stripFirstRowCount = 0
    /// The starting keys have no toolbar: when the ready panel takes over, its tools fade in
    /// instead of popping up over keys that stay where they were.
    @State var headerRevealed = false

    /// Observation coordinator for definition changes (pure value): distinguishes "the panel's own explicit selection/reconciliation" from
    /// "external registry content replacement". The explicit path registers the expected (from, to) before acting; the observation callback
    /// consumes only that exact match and treats everything else as a real change.
    @State var definitionObservation = DefinitionObservationGate()

    public init(
        controller: KeyboardController, onSelectLayout: ((KeyboardLayoutKind) -> Void)? = nil,
        onSelectLayoutBound: ((KeyboardLayoutKind, String) -> Void)? = nil,
        systemKeyboardSwitch: ((UIView, UIEvent) -> Void)? = nil,
        keyAlternates: ((KeyCap) -> [KeyCap])? = nil,
        layoutRegistry: LayoutRegistry? = nil, selectedLayoutID: String? = nil,
        allowsCursorMovement: Bool = false, statusMessage: String? = nil,
        onStatusDetails: (() -> Void)? = nil, additionalTools: AnyView? = nil,
        insertTools: AnyView? = nil,
        toolPanel: ((@escaping () -> Void) -> AnyView)? = nil,
        toolPanelEntry: IdleToolbarSlotEntry? = nil,
        openHostApp: ((URL, @escaping @MainActor (Bool) -> Void) -> Void)? = nil,
        dismissKeyboard: (() -> Void)? = nil,
        onStartHeightResize: (() -> Void)? = nil,
        candidateBar candidateBarDefinition: CandidateBarDefinition = .systemDefault,
        hostBindingTick: Int = 0,
        shuangpinHints: ShuangpinHintSnapshot? = nil, shuangpinHintRevision: UInt64 = 0,
        readingRowReserved: Bool = false,
        readingPlacement: ReadingPlacement = .row,
        candidateAreaReserved: Bool = true,
        keyHeight keyHeightOverride: CGFloat? = nil,
        candidateBandHeight: CGFloat? = nil,
        topSlack: CGFloat = 0,
        readingRowBandHeight: CGFloat? = nil,
        topTrim: CGFloat = 0,
        onReadingRowReport: ((CandidateReadingRowReport) -> Void)? = nil,
        oneHand: OneHandToolbarControl? = nil,
        oneHandWidthRatio: Double = 1.0
    ) {
        self.controller = controller
        self.keyHeightOverride = keyHeightOverride
        self.candidateBandHeight = candidateBandHeight
        self.topSlack = topSlack
        self.readingRowBandHeight = readingRowBandHeight
        self.topTrim = topTrim
        self.readingRowReserved = readingRowReserved
        self.readingPlacement = readingPlacement
        self.candidateAreaReserved = candidateAreaReserved
        self.onReadingRowReport = onReadingRowReport
        self.oneHand = oneHand
        self.oneHandWidthRatio = oneHandWidthRatio
        self.onSelectLayout = onSelectLayout
        self.onSelectLayoutBound = onSelectLayoutBound
        self.systemKeyboardSwitch = systemKeyboardSwitch
        self.keyAlternates = keyAlternates
        self.layoutRegistry = layoutRegistry
        self.selectedLayoutID = selectedLayoutID
        self.allowsCursorMovement = allowsCursorMovement
        self.hostBindingTick = hostBindingTick
        self.shuangpinHints = shuangpinHints
        self.shuangpinHintRevision = shuangpinHintRevision
        self.statusMessage = statusMessage
        self.onStatusDetails = onStatusDetails
        self.additionalTools = additionalTools
        self.insertTools = insertTools
        self.toolPanel = toolPanel
        self.toolPanelEntry = toolPanelEntry
        self.openHostApp = openHostApp
        self.dismissKeyboard = dismissKeyboard
        self.onStartHeightResize = onStartHeightResize
        self.candidateBarDefinition = candidateBarDefinition
        // The host rebuilds this value on every pass; only the first one seeds the state. The
        // cache reads the shared defaults once per layout and process, so the first frame is
        // already docked without a read per host pass.
        _contentDock = State(initialValue: ContentDockCache.dock(for: controller.layout))
    }

    public var body: some View {
        GeometryReader { geometry in
            let rawWidth = geometry.size.width
            let isWideSurface = rawWidth > KeyboardSurfaceWidth.phoneMaximum
            // The split is decided on the full width, so a margin never undoes it. The margin comes
            // off the surface before the cap and dock, which see the width the keys really get.
            // The panel itself (candidate bar included) keeps the margins' width.
            let sideMargin = KeyboardPanelRules.sideMargin(
                panelWidth: Double(rawWidth), settings: widthSettings,
                systemInsetsSides: controller.systemInsetsSides)
            let keyAreaSurface = Double(rawWidth) - 2 * sideMargin
            let maximumContentWidth = wideMaximumContentWidth(rawWidth: keyAreaSurface, fullWidth: Double(rawWidth))
            // The capped 9-key keyboard leaves room beside it: the candidates take it and the keys
            // move to the other side.
            let sideCandidates =
                controller.layout == .phone9 && maximumContentWidth != nil
                ? NineKeySideCandidatePolicy.plan(
                    keyAreaWidth: keyAreaSurface, maximumKeypadWidth: maximumContentWidth ?? 0,
                    side: nineKeyCandidateSide, gapPercent: widthSettings.middleGapPercent)
                : nil
            let dock = sideCandidates?.keypadDock ?? contentDock
            let widePlan = KeyboardWideContentPolicy.plan(
                panelWidth: Double(rawWidth),
                maximumContentWidth: sideCandidates?.keypadWidth ?? maximumContentWidth,
                dock: dock, sideMargin: sideMargin)
            // A definition without a candidate area has no header to host the dismiss entry.
            // Wide-only fallback: reserve a real 44pt right rail outside the keys. Standard
            // pages with a header keep their full content width and use the header entry.
            let needsHeaderlessToolRail =
                isWideSurface && layoutPlan.headerHeight == 0 && dismissKeyboard != nil
            let availableWidth =
                needsHeaderlessToolRail ? max(0, rawWidth - 44) : rawWidth
            let baseContentWidth =
                widePlan.active ? CGFloat(widePlan.contentWidth + 2 * sideMargin) : availableWidth
            let contentWidth =
                needsHeaderlessToolRail ? min(baseContentWidth, availableWidth) : baseContentWidth
            let contentIsDocked = widePlan.active || needsHeaderlessToolRail
            let wideSignature = WideContentSignature(
                isWideSurface: isWideSurface, active: contentIsDocked,
                headerlessToolRail: needsHeaderlessToolRail, dock: dock)
            // The header leaves the candidates to the side column instead of showing them twice.
            let _ = widthBox.recordSideCandidates(sideCandidates != nil)
            let _ = widthBox.record(
                contentWidth: contentWidth - 8 - CGFloat(2 * sideMargin),
                mainSplitWidth: rawWidth, pageSplitWidth: contentWidth - 8, sideMargin: CGFloat(sideMargin))
            let keyAppearance = self.keyAppearance
            panelBody(isWide: isWideSurface)
                .onPreferenceChange(CandidateStripFirstRowKey.self) { stripFirstRowCount = $0 }
                .environment(\.keyboardAppearance, keyAppearance)
                .frame(width: contentWidth, alignment: .topLeading)
                .disabled(showsCoveringPanel)
                .accessibilityHidden(showsCoveringPanel)
                // Hidden rather than painted over, so the covering panels can sit on the
                // keyboard's own surface instead of a second opaque sheet.
                .opacity(showsCoveringPanel ? 0 : 1)
                .overlay {
                    // Overlays are pinned to the panel's own height. Without this the overlay
                    // grows to its intrinsic content height, so its inner ScrollView believes
                    // it already fits and never scrolls — the list is then merely clipped by
                    // the keyboard host and the last entries (e.g. the 9-key layout) become unreachable.
                    // Pinning keeps the menu a real scrollable surface inside the real panel,
                    // and deliberately adds no extra fixed bottom bar.
                    // Each carries the key area's invisible hit surface: iOS drops touches on
                    // fully transparent pixels of a keyboard extension, the panel beneath is at
                    // opacity 0, so on device a drag starting between cells never reached the scroll view.
                    if let voiceReview {
                        reviewPanel(voiceReview)
                            .environment(\.keyboardAppearance, keyAppearance)
                            .frame(width: contentWidth, height: geometry.size.height)
                            .background(Color.black.opacity(0.001))
                            .clipped()
                    } else if showsSymbolLibrary {
                        // A new controller identity (session reconnect) rebuilds the model wholesale, so no stale onInsert callback survives.
                        SymbolLibraryPanel(
                            controller: controller, initialSection: quickContentSection,
                            initialCategory: quickContentCategory
                        ) { showsSymbolLibrary = false }
                        .id(ObjectIdentifier(controller))
                        .environment(\.keyboardAppearance, keyAppearance)
                        .frame(width: contentWidth, height: geometry.size.height)
                        .background(Color.black.opacity(0.001))
                        .clipped()
                    } else if showsUtilitiesMenu {
                        utilitiesPanel
                            .frame(width: contentWidth, height: geometry.size.height)
                            .background(Color.black.opacity(0.001))
                            .clipped()
                    } else if showsToolPanel, let toolPanel {
                        toolPanel { showsToolPanel = false }
                            .frame(width: contentWidth, height: geometry.size.height)
                            .background(Color.black.opacity(0.001))
                            .clipped()
                            .accessibilityAction(.escape) { showsToolPanel = false }
                    }
                }
                // The covering overlay (utilities / symbol library) swaps in immediately: no
                // outgoing menu is retained over the next immediately usable key, and this
                // is not a transition owner (the key-area cue owns page/language).
                //
                // The product owns no keyboard surface: iOS supplies it, its rounded corners and
                // the bottom input-mode bar. Painting our own panel would be a second, disjoint
                // background, so no skin paints one.
                // The blank side margins of a docked keyboard are not part of the key
                // surface: touches there must not route to an edge key.
                .background {
                    WideContentFrameReporter(active: contentIsDocked).padding(.horizontal, CGFloat(sideMargin))
                }
                .onChange(of: wideSignature) { _, _ in
                    // Docking moves every key under any retained touch; a plain width change
                    // only needs the route cleared, which the host does on every resize.
                    keyAreaGeneration &+= 1
                    choiceHold.rail = nil
                    choiceHold.row = nil
                    KeyboardRoutedTouch.clear()
                }
                .frame(width: availableWidth, alignment: Self.alignment(of: dock))
                .overlayPreferenceValue(NineKeyAreaBoundsKey.self) { anchor in
                    // Placed from the key area's own frame, so the candidates share its top,
                    // bottom and rows whatever the header above it holds.
                    if let sideCandidates, let anchor, !showsCoveringPanel {
                        GeometryReader { proxy in
                            sideCandidateArea(sideCandidates, keyArea: proxy[anchor])
                        }
                    }
                }
                .frame(width: rawWidth, alignment: .topLeading)
                .overlay(alignment: .trailing) {
                    if needsHeaderlessToolRail { headerlessWideToolRail }
                }
                // Folding or rotating resizes the keyboard inside the system's animation, which
                // SwiftUI would play over the switch to or from the 9-key side candidates: the
                // side list fading out, the strip fading in and the keys sliding across flashed
                // whenever there were candidates. The switch is one step instead.
                .transaction(value: sideCandidates != nil) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
        }
    }

    /// The main split comes from the same active definition the panel draws; page splits never
    /// change this host-level width.
    /// The appearance every key on this board draws with: columns wider than a phone's grow the
    /// skin's key gaps in proportion. One value for all pages, so flipping a page never changes them.
    var keyAppearance: KeyboardAppearance {
        appearance.scalingKeyGaps(
            width: widthBox.contentWidth, split: activeSplit, narrowRatio: oneHandWidthRatio)
    }

    private func wideMaximumContentWidth(rawWidth: Double, fullWidth: Double) -> Double? {
        KeyboardPanelRules.wideMaximumContentWidth(
            rawWidth: rawWidth, fullWidth: fullWidth,
            mainSplit: widthSettings.splitMode.applied(to: definitionFacts.handSplit ?? activeDefinition?.split),
            layout: controller.layout,
            splitAbove: Double(widthSettings.splitWidth))
    }

    /// What lies behind the bare glyphs of the key area: the skin's band when it is drawn.
    var keyAreaAppearance: KeyboardAppearance {
        appearance.drawsSkinBackground ? appearance.onPanel : appearance
    }

    var candidateSkinToken: CandidateSkinToken { candidateSkinToken(appearance) }

    func candidateSkinToken(_ appearance: KeyboardAppearance) -> CandidateSkinToken {
        CandidateSkinToken(
            candidateColor: Color(uiColor: appearance.text(on: "surface")),
            secondaryColor: Color(uiColor: appearance.text(on: "surface", secondary: true)),
            accentColor: appearance.accentOnSurface,
            panelColor: appearance.color("panel"),
            fontFamily: appearance.candidateFontFamily,
            fontWeight: appearance.skin.typography.weight)
    }

    private static func alignment(of dock: KeyboardContentDock) -> Alignment {
        switch dock {
        case .left: return .topLeading
        case .center: return .top
        case .right: return .topTrailing
        }
    }

    private func finishPanelLifecycle() {
        if let panelHostLifetime {
            panelHostLifetime.cancelSharedSelection { controller.cancelRailSelection() }
        } else {
            // App-owned panels do not share an extension process session.
            controller.cancelRailSelection()
        }
        clearKana12PanelBinding()
        feedback.end(token: feedbackLifecycleToken)
    }

    /// Headerless pages have no band to host the dismiss entry. The fallback is a real
    /// 44pt strip outside the key content, so it never covers the first key row or changes
    /// the footer; those rare pages lose the same width from their usable key area.
    private var headerlessWideToolRail: some View {
        VStack(spacing: 0) {
            if let dismissKeyboard {
                Button(action: dismissKeyboard) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(appearance.font(appearance.controlIconSize))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(KeyboardPressStyle())
                .contentShape(Rectangle())
                .accessibilityLabel(String(localized: "收起键盘"))
                .accessibilityIdentifier("keyboard.wideDismiss")
            }
            Spacer(minLength: 0)
        }
        .frame(width: 44)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// With a separate reading row above, the word row's content sits a little
    /// above center so the two text lines read as one group instead of being split
    /// by both rows' centering margins (hit areas stay full height).
    var candidateContentLift: Double {
        layoutPlan.readingRowHeight > 0 ? CandidateReadingRowPolicy.candidateLift : 0
    }

    /// Chinese mode: a single fixed candidate budget (set by configured height and skin font size; system default 40pt).
    /// Composition feedback is driven by `controller.keyboardCompositionFallback`:
    ///  - non-nil (inline off / not accepted by the host): a compact whole-composition text sits in the reserved right edge within the budget,
    ///    sharing it with the candidate row (explicit width cap; never covers candidate text, adds no row or height);
    ///  - nil (inline accepted): the host's marked text carries it; the keyboard does not repeat it.
    /// Idle / composing / after selection / error hints all share one total height, so geometry is stable.
    var headerHeight: CGFloat {
        panelGeometry.headerHeight
    }
    /// The candidate row fills the whole band: the spare height the shell gives it
    /// (`KeyboardPanelGeometry.fit`) is touch budget, and the centered text sits a
    /// little above the keys instead of on their edge.
    var candidateRowHeight: CGFloat { headerHeight + headerTopTrim }
    /// The ABC suggestion row, seated at the bottom of the candidate band so its words sit where
    /// the Chinese candidates do.
    var englishSuggestionRowHeight: CGFloat {
        min(
            candidateRowHeight,
            CGFloat(
                2
                    * KeyboardPanelGeometry.candidateTextCentreAboveKeys(
                        candidateHeight: candidateBarDefinition.collapsed.height,
                        candidateSize: appearance.candidateFontSize)))
    }
    /// `topTrim` lands on the reading row when there is one, else on the candidate row.
    var headerTopTrim: CGFloat { layoutPlan.readingRowHeight > 0 ? 0 : topTrim }

    // MARK: Candidate area presentation (CandidateKit default renderer; skin injected via environment, no separate palette)

    /// Renderer-agnostic state derived from the real snapshot; select always carries the real candidate.index.
    var candidateState: CandidatePresentationState {
        CandidatePresentationState(snapshot: controller.snapshot, isEnglishMode: controller.isEnglishMode)
    }

    var candidateTypography: CandidateTypography {
        CandidateTypography(
            // Candidates on a wide board grow with the key labels.
            candidateSize: appearance.candidateFontSize * keyAppearance.labelScale,
            secondarySize: appearance.candidateSecondaryFontSize * keyAppearance.labelScale)
    }

    /// What the candidate renderers draw. `heldEntries` replaces the live list with one already
    /// shown (the 9-key side column keeps it while the next key decodes, and fades it out).
    /// `sideColumn` draws the 9-key side area: always the expanded look, with no expand control.
    func candidateAreaContext(
        heldEntries: [BrowserCandidate]? = nil, sideColumn: Bool = false
    ) -> CandidateAreaContext {
        // Renderer actions go through this sink: select/paging are real input-session actions and emit
        // one selection feedback only once the action took effect (no-ops give none); expand/collapse are pure UI state
        // and give none (highlight is managed inside the renderer, also without feedback).
        let live = CandidateAreaActionSink.live(
            controller: controller,
            onExpand: {
                // Release before the larger candidate grid starts measuring its cells.
                (controller.session.engine as? RimeBackend)?.setBrowsing(true)
                showsAllCandidates = true
            },
            onCollapse: { showsAllCandidates = false },
            onPrepareSelection: { KeyRollover.commitPendingPress() })
        // Both compact reading surfaces (the phone rail and the separate 14-key
        // reading row) filter the same real candidates; the filter only exists
        // on a verified compact structure.
        let filteringReadings =
            controller.usesAmbiguityPickerUI
            && controller.readingFilter.isFiltering && controller.snapshot.pageSize > 0
        let handleAction: CandidateAreaActionSink.Handler = { action in
            switch action {
            case .loadMore where filteringReadings:
                controller.loadMoreReadings()
            case .select, .selectOnPage, .pageForward, .pageBackward, .loadMore:
                selectionFeedbackAfterEffect { live.perform(action) }
            case .backspace:
                keyFeedbackAfterEffect { live.perform(action) }
            case .expand, .collapse, .highlightNext, .highlightPrevious:
                live.perform(action)
            }
        }
        let sink = CandidateAreaActionSink(
            prepare: { action in
                switch action {
                case .select, .selectOnPage:
                    guard let prepared = live.prepare(action) else { return nil }
                    return {
                        let selected = prepared()
                        if selected { emitSelectionFeedback() }
                        return selected
                    }
                default:
                    return {
                        handleAction(action)
                        return true
                    }
                }
            }, handler: handleAction)
        let readingEntries: [BrowserCandidate]? =
            filteringReadings
            ? controller.readingFilter.matches.map { entry in
                let pageSize = controller.snapshot.pageSize
                let slot = entry.index % pageSize
                let readings = entry.readingPaths?.map { $0.joined(separator: " ") }.joined(separator: " / ") ?? ""
                let annotation = [entry.comment, readings].filter { !$0.isEmpty }.joined(separator: " · ")
                return BrowserCandidate(
                    pageIndex: entry.index / pageSize, pageLocalIndex: slot,
                    candidate: Candidate(
                        index: slot, text: entry.text,
                        comment: annotation, selectKey: entry.selectKey,
                        selectLabel: entry.selectLabel))
            } : nil
        var context = CandidateAreaContext(
            state: candidateState,
            bar: sideColumn ? sideColumnBar : stripBar,
            actions: sink,
            typography: candidateTypography,
            browser: controller.candidateBrowser,
            isExpanded: sideColumn || showsAllCandidates,
            visibleEntries: heldEntries ?? readingEntries,
            visibleHasMore: heldEntries != nil ? false : filteringReadings ? controller.readingFilter.hasMore : nil,
            visibleFrontier: heldEntries != nil ? nil : filteringReadings ? controller.readingFilter.nextIndex : nil,
            contentLift: candidateContentLift,
            inputLanguage: controller.inputLanguage.language,
            showsCollapsedComments: appearance.showsCollapsedCandidateComments,
            showsComments: appearance.showsCandidateComments,
            rowHeight: Double(candidateRowHeight))
        if showsAllCandidates && !sideColumn && heldEntries == nil { context.expandedSkips = stripFirstRowCount }
        return context
    }

    private var sideColumnBar: CandidateBarDefinition {
        var bar = keyAppearance.scalingCandidateBar(candidateBarDefinition)
        bar.controls.showsExpand = false
        return bar
    }

    /// Beside the microphone the toolbar draws the expand control, so that it keeps the band's end.
    private var stripBar: CandidateBarDefinition {
        var bar = keyAppearance.scalingCandidateBar(candidateBarDefinition)
        if showsMicrophone { bar.controls.showsExpand = false }
        return bar
    }

    @ViewBuilder
    func candidateRendererView(
        expanded: Bool, heldEntries: [BrowserCandidate]? = nil, sideColumn: Bool = false
    ) -> some View {
        let context = candidateAreaContext(heldEntries: heldEntries, sideColumn: sideColumn)
        if expanded {
            CandidateRendererRegistry.renderer(id: DefaultCandidateAreaRenderer.rendererID)
                .makeExpanded(context)
        } else {
            CandidateRendererRegistry.renderer(id: DefaultCandidateAreaRenderer.rendererID)
                .makeCollapsed(context)
        }
    }
    var mainRowCount: Int {
        if let pageDefinition { return max(1, pageDefinition.rows.count) }
        return usesConfiguredLayout && !usesStandardQwerty ? max(1, definitionMainRows.count) : 3
    }
    /// Letter rows the selected physical definition draws above its control row; the bundled
    /// registration answers it (four for the 注音 board), any other layout keeps three.
    var physicalMainRowBudget: Int {
        KeyboardPanelGeometry.physicalMainRowBudget(for: activeDefinition)
    }
    /// Rows this page draws inside the shell: the definition's budget on its letters page, three
    /// on the shared ABC/123 pages, and the physical budget caps a longer DIY layout.
    var drawnMainRowCount: Int {
        min(mainRowCount, physicalMainRowBudget)
    }
    var keyHeight: CGFloat {
        keyHeightOverride ?? CGFloat(KeyboardHeightPreset.standard.keyHeight(compact: verticalSizeClass == .compact))
    }
    var mainAreaHeight: CGFloat {
        panelGeometry.mainAreaHeight
    }
    /// Panel geometry: `headerHeight` is the configured fixed candidate budget (system default 40pt, grows with font size as content needs).
    private var panelGeometry: KeyboardPanelGeometry {
        KeyboardPanelGeometry(
            candidateHeight: candidateBarDefinition.collapsed.height,
            keyHeight: keyHeight, selectedMainRows: max(1, drawnMainRowCount),
            maximumVisibleRows: physicalMainRowBudget,
            readingRowReserved: readingRowReserved,
            candidateSize: appearance.candidateFontSize,
            compactReadingRow: verticalSizeClass == .compact,
            fittedHeaderHeight: candidateBandHeight.map(Double.init),
            topSlack: Double(topSlack),
            fittedReadingRowHeight: readingRowBandHeight.map(Double.init))
    }

    /// Physical eligibility of the reading row depends only on definition content; height is granted separately by the host from the report.
    var readingRowEligibleNow: Bool { definitionFacts.readingRowEligible }

    /// The readings sit at the start of the candidate bar instead of a row of their own: the same
    /// pages and layouts that would get the row, with no height reserved for it.
    var inlineReadingsActive: Bool {
        readingPlacement == .candidateBar && page == .letters && !controller.isEnglishMode
            && readingRowEligibleNow
    }

    /// ABC and 123/#+= are shared pages, not part of the Chinese definition: ABC always
    /// keeps one word-suggestion row (engine completions, or built-in next-word
    /// guesses), symbol pages keep candidates only for a live composition.
    /// Neither inherits a compact layout's reading row.
    var readingRowReport: CandidateReadingRowReport {
        let definitionPage = page == .letters && !controller.isEnglishMode
        return CandidateReadingRowReport(
            eligible: definitionPage && readingRowEligibleNow,
            definitionID: activeDefinition?.id,
            resolvedFromRegistry: layoutRegistry != nil,
            candidateAreaRequired: KeyboardCandidateBand.required(
                definitionPage: definitionPage, definitionRequires: definitionFacts.candidateAreaRequired,
                lettersPage: page == .letters, keepsForComposition: symbolPageKeepsCandidates,
                wideDismiss: dismissKeyboard != nil && widthBox.mainSplitWidth > KeyboardSurfaceWidth.phoneMaximum),
            pageOverride: !definitionPage,
            physicalMainRowCount: physicalMainRowBudget,
            drawnMainRowCount: drawnMainRowCount)
    }

    /// The Host grants this fixed capability after the layout source resolves.
    /// Composition/candidate changes only replace content inside the reserved surface.
    var layoutPlan: KeyboardPanelLayoutPlan {
        panelGeometry.layoutPlan(showsHeader: candidateAreaReserved)
    }

    /// The single pure policy for the header's **content kind** (shared by production and tests).
    /// Input assembly comes solely from `KeyboardController.headerVisibilityInput`; non-phone compact
    /// disambiguation shows only in the standalone reading row, and 9-key readings only in the left rail. The candidate row takes no reading width.
    /// Only real content (candidates, status, disambiguation, whole-composition fallback when the host's marked text is unavailable, 9-key candidate
    /// reading filter) occupies the candidate/status band; pure idle draws nothing (no fake caption bar).
    /// It never hides any real state.
    var headerShowsRealContent: Bool {
        CandidateHeaderVisibility.showsHeader(
            controller.headerVisibilityInput(
                statusMessage: statusMessage,
                hasAmbiguitySlot: false))
            || (!controller.isEnglishMode && controller.snapshot.isComposing
                && controller.snapshot.candidates.isEmpty)
            || t9QuickSymbolsError != nil
    }

    /// A real persistence error uses the already-reserved header, not a new
    /// row in the 9-key punctuation/reading rail or a taller keyboard shell.
    var t9QuickSymbolsError: String? {
        guard usesStandardT9, isBuiltinPhonePad, activeDefinition?.t9QuickSymbols == nil,
            !controller.snapshot.isComposing
        else { return nil }
        return quickSymbols.error
    }

    // MARK: Key feedback (real trigger path: one feedback per action that actually took effect)

    /// Single exit for key actions: runs `controller.handle`, then emits one key feedback only if the action
    /// took effect (the input-effect token changed); no-ops and failures
    /// (engine error, unconfirmed composition, stale candidate index, ...) give none.
    /// The globe (.switchKeyboard) is the exception: the system owns sound/haptics for input-method switching,
    /// and a second one would double up, so it is forwarded silently.
    /// Literal keys skip the token comparison: confirming a composition may commit partially and still keep it,
    /// so the key itself must reach the host or extend a composing amount.
    /// Returns whether a literal key took effect; other actions return false.
    @discardableResult
    func handleKey(_ action: KeyAction, emitFeedback: Bool = true) -> Bool {
        guard action != .switchKeyboard else {
            controller.handle(action)
            return false
        }
        if case .literal(let text) = action {
            if controller.glideFinishInFlightCount > 0 {
                controller.handle(action)
                if emitFeedback { feedback.keyPressed() }
                if page != .letters { typedOnSymbolPage = true }
                return true
            }
            guard controller.insertLiteralKey(text) else { return false }
            if emitFeedback { feedback.keyPressed() }
            if page != .letters { typedOnSymbolPage = true }
            return true
        }
        // As on the system keyboard: pressing space after entering a symbol on the number/symbol page returns to the letters page.
        if action == .space, page != .letters, typedOnSymbolPage, controller.hostPreferredInput != .numeric {
            page = .letters
            typedOnSymbolPage = false
        }
        if !emitFeedback {
            controller.handle(action)
            return false
        }
        if controller.glideFinishInFlightCount > 0, action != .cycleLayout {
            controller.handle(action)
            feedback.keyPressed()
            return false
        }
        let before = controller.inputEffectToken()
        controller.handle(action)
        if KeyboardController.InputEffectToken.isEffect(before: before, after: controller.inputEffectToken()) {
            feedback.keyPressed()
        }
        return false
    }

    /// List/candidate selections (commit candidate, paging, layout list, tools menu item): selection haptic.
    func emitSelectionFeedback() { feedback.selectionChanged() }

    /// Panel-local supplement to the effect check: switching to a different DIY definition of the same builtin kind changes
    /// key positions but not the engine layout; fold it into the effect comparison.
    private var localEffectIdentity: String? { activeDefinition?.id }

    /// Runs a real session action that may fail (candidate select/paging/layout select) and emits one
    /// selection feedback only after it took effect; no-ops (stale candidate index, paging past the edge, reselecting the same item) give none.
    func selectionFeedbackAfterEffect(_ perform: () -> Void) {
        let before = controller.inputEffectToken()
        let definitionBefore = localEffectIdentity
        let readingBefore = controller.readingFilter.prefix
        perform()
        let changed =
            KeyboardController.InputEffectToken.isEffect(before: before, after: controller.inputEffectToken())
            || localEffectIdentity != definitionBefore
            || controller.readingFilter.prefix != readingBefore
        if changed { emitSelectionFeedback() }
    }

    /// Runs a key-type control action that may fail (CN/EN toggle, Shift, composition confirm) and emits one
    /// key feedback only after it took effect; none when a failed confirm leaves state unchanged.
    func keyFeedbackAfterEffect(_ perform: () -> Void) {
        let before = controller.inputEffectToken()
        let definitionBefore = localEffectIdentity
        perform()
        let changed =
            KeyboardController.InputEffectToken.isEffect(before: before, after: controller.inputEffectToken())
            || localEffectIdentity != definitionBefore
        if changed { feedback.keyPressed() }
    }

    /// Key-type pure UI actions (page switch and other control keys that cannot fail): key haptic (feedback on touch).
    func emitKeyFeedback() { feedback.keyPressed() }

    func openQuickContent(section: String, category: String? = nil) {
        (controller.session.engine as? RimeBackend)?.setBrowsing(true)
        quickContentSection = section
        quickContentCategory = category
        showsSymbolLibrary = true
    }

    /// Any panel that covers the keys; while one is open the key area takes no touches and is
    /// hidden from VoiceOver, and the idle toolbar treats the panel as covered.
    private var showsCoveringPanel: Bool {
        showsUtilitiesMenu || showsSymbolLibrary || showsToolPanel || voiceReview != nil
    }

    private func idleTool(
        _ title: String, icon: String, value: String? = nil, highlighted: Bool = false,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            emitSelectionFeedback()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .frame(maxWidth: .infinity, minHeight: min(44, CGFloat(layoutPlan.headerHeight)))
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyboardPressStyle())
        .foregroundStyle(
            highlighted
                ? appearance.accentOnSurface
                : Color(uiColor: appearance.text(on: "surface", secondary: true)).opacity(0.85)
        )
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "")
        .accessibilityIdentifier(accessibilityIdentifier ?? "keyboard.toolbar." + title)
    }

    /// The one-handed button shows the side it hugs, in the accent while on, and says it.
    @ViewBuilder
    private func oneHandTool(_ control: OneHandToolbarControl) -> some View {
        let (icon, value): (String, String) =
            switch control.mode {
            case .off: ("hand.raised", String(localized: "关闭"))
            case .left: ("keyboard.onehanded.left", String(localized: "左手"))
            case .right: ("keyboard.onehanded.right", String(localized: "右手"))
            }
        idleTool(
            String(localized: "单手模式"), icon: icon, value: value, highlighted: control.mode != .off,
            action: control.toggle)
    }

    /// The toolbar in the user's order, cut to what its real width holds. Beside predictions it
    /// keeps only the microphone, and a recording takes the whole row.
    private func idleToolbar(width: CGFloat, idle: Bool) -> some View {
        let chosen = IdleToolbarAssembly.slots(
            layout: idleToolbarLayout, hidden: false, oneHandAvailable: oneHand != nil,
            voiceAvailable: showsMicrophone)
        let showsToolPanelEntry = toolPanelEntry?.isAvailable() ?? false
        let slots =
            voiceRemote.isActive
            ? [.voice]
            : !idle || voiceExpanded
                ? chosen.filter { $0 == .voice }
                : IdleToolbarAssembly.fitting(chosen, width: Double(width), fixedSlots: showsToolPanelEntry ? 1 : 0)
        return HStack(spacing: idle ? 4 : 0) {
            if idle, !voiceExpanded, !voiceRemote.isActive, let toolPanelEntry, showsToolPanelEntry {
                idleTool(
                    toolPanelEntry.title,
                    icon: toolPanelEntry.icon,
                    accessibilityIdentifier: toolPanelEntry.accessibilityIdentifier
                ) {
                    showsToolPanel = true
                }
            }
            // Keep the same control under the finger as its neighbours disappear.
            ForEach(slots, id: \.self) { slot in
                switch slot {
                case .voice:
                    if let voiceDocument {
                        VoiceToolbarButton(
                            target: .keyboard(controller, voiceDocument),
                            tint: appearance.text(on: "surface", secondary: true).withAlphaComponent(0.85),
                            surface: appearance.uiColor("key").withAlphaComponent(0.83),
                            ink: appearance.text(on: "key"),
                            accent: appearance.uiAccentOnKey,
                            remote: voiceRemote,
                            onReview: { voiceReview = $0 },
                            onExpanded: { expanded in
                                voiceExpanded = expanded
                                if !expanded { voiceRemote.settle() }
                                // Dictated text ends the predictions, not the toolbar it came from.
                                if expanded { toolbarRested = true }
                            }
                        )
                        .id(hostBindingTick)
                        .frame(maxWidth: .infinity, minHeight: min(44, CGFloat(layoutPlan.headerHeight)))
                    }
                case .emoji:
                    idleTool(String(localized: "颜文字"), icon: "face.smiling") {
                        openQuickContent(section: "symbols", category: "kaomoji")
                    }
                case .oneHand:
                    if let oneHand { oneHandTool(oneHand) }
                case .settings:
                    idleTool(String(localized: "键盘设置"), icon: "gearshape") { showsUtilitiesMenu = true }
                }
            }
        }
    }

    private var toolbarAvailable: Bool {
        idleToolbarEnabled && layoutPlan.headerHeight >= 32 && controller.deleteSwipeText == nil
    }

    /// The whole toolbar, as opposed to the microphone alone beside predictions.
    private var showsIdleToolbar: Bool {
        toolbarAvailable && toolbarRested && idleToolbarInput.allowsToolbar
            && controller.activeCommitUndoOffer == nil
    }

    /// A key still decoding does not hide it: the row changes once, with the key's own candidates.
    private var showsMicrophone: Bool {
        let input = idleToolbarInput
        guard voiceDocument != nil, input.allowsDictation, !controller.hostIsSecureTextEntry else { return false }
        if voiceRemote.isActive { return layoutPlan.headerHeight >= 32 }
        return toolbarAvailable && voiceEnabled && idleToolbarLayout.shown.contains(.voice)
            && (toolbarRested || input.hasPrediction || input.hasEnglishSuggestions)
            && (!input.hasEnglishSuggestions || controller.englishSuggestionsArePredictions)
    }

    /// A dictation key works wherever the microphone could: with nothing being spelled, and with a
    /// row to show the recording in. The symbol pages have none, so they give way to the letters.
    var voiceKey: VoiceKey {
        VoiceKey(
            remote: voiceRemote,
            access: {
                guard voiceDocument != nil, idleToolbarInput.allowsDictation, !controller.hostIsSecureTextEntry,
                    controller.deleteSwipeText == nil
                else { return .refused }
                if layoutPlan.headerHeight >= 32 { return .held }
                return page == .letters ? .refused : .handsFree
            },
            showToolbar: { if layoutPlan.headerHeight < 32 { page = .letters } })
    }

    private var idleToolbarInput: IdleToolbarInput {
        IdleToolbarInput(
            isComposing: controller.snapshot.isComposing,
            hasPrediction: controller.snapshot.isPrediction,
            hasCandidates: !controller.snapshot.candidates.isEmpty
                || !controller.candidateBrowser.isEmpty || controller.candidateBrowser.hasIncompletePage
                || controller.candidateBrowser.needsEarlier,
            hasEnglishSuggestions: !controller.englishSuggestions.isEmpty,
            hasActiveEnglishInput: controller.hasActiveEnglishInput,
            hasStatus: statusMessage != nil || t9QuickSymbolsError != nil
                || controller.inputError != nil || controller.inputUnavailableReason != nil,
            hasCompositionFallback: controller.keyboardCompositionFallback != nil,
            hasReadingContent: controller.ambiguityPicker.showsPicker || controller.readingFilter.isFiltering,
            hasPendingQueries: controller.readingQueryPending || controller.ambiguityQueryPending,
            isExpanded: showsAllCandidates,
            isCovered: showsCoveringPanel)
    }

    private func panelSurface(isWide: Bool) -> some View {
        let plan = layoutPlan
        let showsWideDismiss = isWide && dismissKeyboard != nil
        let idle = showsIdleToolbar
        let microphone = showsMicrophone
        let recording = microphone && (voiceExpanded || voiceRemote.isActive)
        let wholeRow = idle || recording
        let expandControl =
            microphone && !wholeRow && !controller.isEnglishMode && !controller.snapshot.candidates.isEmpty
            && !widthBox.showsSideCandidates && candidateBarDefinition.controls.showsExpand
        return VStack(spacing: 0) {
            // Predictions share the row with the microphone. Active spelling uses the full row.
            // Height belongs solely to `CandidateHeaderSurface` (`surfaceHeight == effectiveHeight`).
            // The standalone reading row is granted only for the selected definition and sits above the candidate row; phone structures use the left rail instead.
            // The topmost band lays out `topTrim` taller and hangs off the top edge: the cut
            // only removes blank space above its text (`KeyboardPanelFit.topTrim`).
            if plan.readingRowHeight > 0 {
                readingRow(height: plan.readingRowHeight + Double(topTrim))
                    .frame(height: CGFloat(plan.readingRowHeight), alignment: .bottom)
            }
            if plan.headerHeight > 0 {
                HStack(spacing: 0) {
                    compositionArea(covered: recording)
                        .frame(width: wholeRow ? 0 : nil)
                        .allowsHitTesting(!recording)
                        .accessibilityHidden(recording)
                    if idle || microphone {
                        // After the candidates, so that they start in the same place with or without it.
                        GeometryReader { proxy in
                            idleToolbar(width: proxy.size.width, idle: idle)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                        .frame(width: wholeRow ? nil : 44, height: candidateRowHeight)
                        .padding(.horizontal, wholeRow ? 8 : 0)
                        .offset(y: wholeRow ? 0 : candidateDrop)
                        .opacity(headerRevealed ? 1 : 0)
                    }
                    if expandControl {
                        CandidateExpandControl(context: candidateAreaContext())
                            .offset(y: candidateDrop)
                    }
                    if showsWideDismiss, let dismissKeyboard {
                        Button(action: dismissKeyboard) {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(appearance.font(appearance.controlIconSize))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .buttonStyle(KeyboardPressStyle())
                        .frame(width: 44, height: min(44, CGFloat(plan.headerHeight)))
                        .contentShape(Rectangle())
                        .accessibilityLabel(String(localized: "收起键盘"))
                        .accessibilityIdentifier("keyboard.wideDismiss")
                        .opacity(headerRevealed ? 1 : 0)
                    }
                }
                // iOS drops touches on fully transparent pixels, so a tap beside a tool's glyph needs this.
                .background(Color.black.opacity(0.001))
                .frame(height: CGFloat(plan.headerHeight), alignment: .bottom)
            }
            VStack(spacing: 4) {
                switch keyAreaRenderer {
                case .authoredChromePage:
                    // Authored page: rows, rails and footer all come from data, drawn by the same
                    // shell the preview uses. The gate takes the live return/clear-input state.
                    if let pageDefinition {
                        KeyAreaRenderGate(
                            token: keyAreaRenderToken(phone: nil, readsComposition: pageDefinitionReadsComposition)
                        ) {
                            authoredChromePage(pageDefinition)
                        }
                        .equatable()
                        .frame(
                            height: mainAreaHeight + KeyboardPanelGeometry.controlSpacing + keyHeight,
                            alignment: .top)
                    }
                case .phoneDigitPad:
                    phoneSymbolKeypad
                case .categorySymbolPage:
                    phoneCategorySymbolKeypad
                case .phonePad:
                    standardT9Keypad
                case .authoredRows, .standardQwerty, .mergedPad, .configuredRows, .symbolRows, .splitHalves:
                    if showsKana12Surface {
                        // The Japanese twelve-key board draws its four rows as one surface, so the
                        // standard rows area and its footer are replaced by it in place.
                        kana12KeyArea
                    } else {
                        VStack(spacing: 4) {
                            if showsAllCandidates && !controller.snapshot.candidates.isEmpty {
                                expandedCandidatesWithEditing
                            } else if CGFloat(mainRowCount) * (keyHeight + 4) - 4 > mainAreaHeight + 1 {
                                ScrollView {
                                    gatedKeyRows
                                }
                                .sharpCandidateScrollEdges()
                                .frame(height: mainAreaHeight)
                            } else {
                                gatedKeyRows
                            }
                        }
                        .frame(height: mainAreaHeight, alignment: .top)
                        if usesConfiguredLayout && !definitionFacts.isBundledControlRowPolicy {
                            // Author layout bar: the declared control row is rendered with its actions,
                            // order, widths and long-press menus; shortcut injections are de-duplicated
                            // against entries the author already declared.
                            KeyAreaRenderGate(token: keyAreaRenderToken) { layoutUtilityBar }.equatable()
                        } else {
                            KeyAreaRenderGate(token: keyAreaRenderToken) { controlRow }.equatable()
                        }
                    }
                }
            }
            // Under the default skin the key area is transparent (system keyboard surface shows through); iOS does not deliver touches in fully transparent
            // areas to a keyboard extension, so taps in the gaps between keys would be lost entirely. Lay down an invisible hit surface, and the root input view
            // (FeedbackInputView.hitTest) hands gap touches to the adjacent key. It covers the key area only, not the root view.
            .anchorPreference(key: NineKeyAreaBoundsKey.self, value: .bounds) { $0 }
            .environment(\.candidateSkinToken, candidateSkinToken(keyAreaAppearance))
            // Edge to edge, a little past the top and bottom rows; the band fades out there.
            .background { KeyAreaBackground(appearance: appearance).padding(.vertical, -8).padding(.horizontal, -40) }
            .padding(.horizontal, widthBox.sideMargin)
            .id(keyAreaGeneration)
            .background(Color.black.opacity(0.001))
            .background { KeyboardCursorDragSurface() }
            .background { KeyboardGlideSurface() }
            .opacity(switchFade)
            // Switch pages in place; a switch of input method or layout only fades the keys in. A
            // keyframeAnimator/visualEffect around this
            // entire subtree also wrapped UIKit key views; even a 2pt settle
            // introduced a separate presentation surface and displaced the cap
            // while its touch owner stayed put. Only the individual key's release
            // animates; the key area and candidate header always rasterize at
            // their actual, untransformed positions.
        }
        .padding(.horizontal, 4)
        .padding(.top, CGFloat(plan.contentTop))
        .padding(.bottom, KeyboardPanelGeometry.verticalPadding)
        .environment(\.keyboardKeyHeight, keyHeight)
        .environment(\.keyboardPopupSurface, popupSurface)
        .environment(\.keyboardFlashSurface, popupSurface)
        .environment(
            \.keyboardCursorSwipe,
            cursorMovement.map { move in
                KeyboardCursorSwipe(
                    isActive: {
                        KeyboardCursorSwipePreferences.isEnabled && !KeyboardGlideTypingPreferences.isEnabled
                            && !controller.snapshot.isComposing
                            && controller.session.pendingCodes.isEmpty
                    },
                    isIdle: { !showsCoveringPanel },
                    move: move)
            }
        )
        .environment(
            \.keyboardGlideTyping,
            KeyboardGlideTyping(
                isActive: {
                    controller.canGlideType(
                        isLettersPage: page == .letters && !usesStandardT9,
                        enabled: KeyboardGlideTypingPreferences.isEnabled)
                },
                isIdle: { !showsCoveringPanel },
                onBegin: {
                    controller.handleGlideBegin()
                },
                onUpdate: { points, centers in
                    controller.handleGlideUpdate(
                        points: points, keyCenters: centers,
                        enabled: KeyboardGlideTypingPreferences.isEnabled)
                },
                onCancel: {
                    controller.handleGlideCancel()
                },
                onFinish: { points, centers in
                    controller.handleGlideFinish(
                        points: points, keyCenters: centers,
                        enabled: KeyboardGlideTypingPreferences.isEnabled)
                })
        )
        .environment(
            \.keyboardDeleteSwipe,
            KeyboardDeleteSwipe(
                begin: {
                    controller.beginDeleteSwipe(
                        settingOn: KeyboardDeleteSwipePreferences.isEnabled,
                        voiceOverRunning: UIAccessibility.isVoiceOverRunning)
                },
                reach: { controller.deleteSwipeReach },
                update: { controller.updateDeleteSwipe(count: $0) },
                end: { controller.endDeleteSwipe(commit: $0) },
                clearComposition: {
                    guard KeyboardSwipeUpDeleteClearPreferences.isEnabled else { return false }
                    return controller.discardComposition()
                })
        )
        .environment(\.voiceKey, voiceKey)
        .environment(
            \.keyboardCursorMovement,
            allowsCursorMovement ? KeyboardCursorMovement(move: { controller.moveCursor(by: $0) }) : nil
        )
        .environment(
            \.keyboardPressTyping,
            KeyboardPressTyping(
                isAllowed: { action in
                    // A press that may start a glide types nothing before the finger lifts.
                    page == .letters && controller.typesOnPress(action)
                        && !controller.canGlideType(
                            isLettersPage: !usesStandardT9, enabled: KeyboardGlideTypingPreferences.isEnabled)
                },
                onType: { type in controller.typeOnPress(type) },
                onTakeBack: { controller.takeBackPress() })
        )
        .environment(
            \.keyboardDeleteHasComposition,
            { controller.snapshot.isComposing || !controller.session.pendingCodes.isEmpty }
        )
        .environment(\.candidateSkinToken, candidateSkinToken)
        .environment(\.keyboardInputLanguage, controller.inputLanguage.language)
        .overlay { KeyboardPopupSurface(view: popupSurface) }
        .tint(appearance.accentOnSurface)
        // Text-bearing surfaces (status, candidate labels, tool rows) grow with the
        // user's text size. Key geometry stays fixed: keycaps use explicit metrics and
        // fixed fonts, and this surface is height-bounded by the panel budget, so an
        // accessibility size can never resize the key area.
        .dynamicTypeSize(.small ... .accessibility3)
    }

    private func dismissReview(_ pending: PendingVoiceReview) {
        if voiceReview?.id == pending.id { voiceReview = nil }
    }

    private func submitReview(_ pending: PendingVoiceReview, text: String) -> Bool {
        guard voiceReview?.id == pending.id else { return false }
        guard pending.destination.valid() else {
            dismissReview(pending)
            return false
        }
        // Dispatch is synchronous, but the host may echo the write later. Only
        // offer a retry if nothing was sent and the same field is still active.
        let sent = pending.destination.insert(text)
        if sent || !pending.destination.valid() { dismissReview(pending) }
        return sent
    }

    private func reviewHostLeft(_ notification: Notification) {
        guard let panelHostLifetime, notification.object as? KeyboardPanelHostLifetime === panelHostLifetime else {
            return
        }
        voiceReview = nil
    }

    private func reviewPanel(_ pending: PendingVoiceReview) -> some View {
        VoiceReviewView(
            review: pending.review, destination: pending.destination,
            onLookup: { window in
                guard voiceReview?.id == pending.id, pending.destination.valid(),
                    let backend = controller.session.engine as? RimeBackend,
                    let data = await backend.voiceChoicesJSON(window.text, start: window.start, end: window.end),
                    !Task.isCancelled, voiceReview?.id == pending.id, pending.destination.valid()
                else { return [] }
                return (try? JSONDecoder().decode([VoiceReview.Choice].self, from: data)) ?? []
            },
            onInsert: { submitReview(pending, text: $0) },
            onCancel: { dismissReview(pending) }
        )
        .id(pending.id)
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
            dismissReview(pending)
        }
        .task(id: pending.id) {
            while voiceReview?.id == pending.id {
                guard pending.destination.valid() else {
                    dismissReview(pending)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    /// The named modifier group keeps the SwiftUI type-checker from re-solving the
    /// whole panel surface and every lifecycle modifier as one expression.
    private func panelBody(isWide: Bool) -> some View {
        // Keep the observers alive while the symbol library owns the full panel.
        // Opacity alone retains every key, gesture target and backing layer.
        panelLifecycleModifiers(
            ZStack(alignment: .topLeading) {
                if showsSymbolLibrary {
                    Color.clear
                } else {
                    panelSurface(isWide: isWide)
                }
            }
        )
    }

    private func panelLifecycleModifiers<Content: View>(_ content: Content) -> some View {
        let controllerEvents = observeControllerChanges(content)
        let inputEvents = observeInputContext(controllerEvents)
        let pageEvents = observePageChanges(inputEvents)
        let definitionEvents = observeDefinitionChanges(pageEvents)
        return observeFeedbackLifecycle(definitionEvents)
    }

    private func observeControllerChanges<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: showsAllCandidates || showsSymbolLibrary) { _, browsing in
                if !browsing { (controller.session.engine as? RimeBackend)?.setBrowsing(false) }
            }
            .onChange(of: controller.snapshot.isComposing) {
                if !controller.snapshot.isComposing {
                    showsAllCandidates = false
                    choiceHold.rail = nil
                    choiceHold.row = nil
                }
            }
            .onChange(of: settledT9RailChoices) { _, settled in
                if let settled { choiceHold.rail = settled }
            }
            .onChange(of: settledReadingRowContent) { _, settled in
                if let settled { choiceHold.row = settled }
            }
            .onChange(of: controller.layout) {
                showsAllCandidates = false
                clearSymbolMarksOverride()
                refreshContentDock()
            }
            .onReceive(NotificationCenter.default.publisher(for: .keyboardContentDockChanged)) { _ in
                refreshContentDock()
            }
            .onReceive(NotificationCenter.default.publisher(for: .keyboardWidthChanged)) { _ in
                refreshContentDock()
            }
    }

    private func observeInputContext<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: controller.selectedSchemaID) { clearSymbolMarksOverride() }
            .onChange(of: controller.inputMode) { clearSymbolMarksOverride() }
            // Observe the raw engine flags, not only the OR-composed usesASCIIPunctuation: English/URL
            // hosts can change isAsciiPunct while the composed value is already true.
            .onChange(of: controller.snapshot.isAsciiPunct) { clearSymbolMarksOverride() }
            .onChange(of: controller.snapshot.isAsciiMode) { clearSymbolMarksOverride() }
            // A same-schema/same-kind switch to another custom physical definition may not report
            // successfulChange; the real definition content and pairing values are the source of truth.
            .onChange(of: selectedComposition) { clearSymbolMarksOverride() }
            .onChange(of: controller.successfulChange) {
                // A switch the jump did not make (the keyboard menu) ends the visit for good.
                if let visit = controller.layoutJumpVisit, let change = controller.successfulChange,
                    change.layout.rawValue != visit.visited.layout.rawValue
                        || change.schemaID != visit.visited.schemaID
                {
                    controller.layoutJumpVisit = nil
                }
                consumeLayoutChange()
                clearSymbolMarksOverride()
            }
            .onChange(of: controller.snapshot.candidates.isEmpty) {
                if controller.snapshot.candidates.isEmpty { showsAllCandidates = false }
            }
    }

    private func observePageChanges<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: page) {
                controller.resetPunctuationCycle()
                showsAllCandidates = false
                typedOnSymbolPage = false
                showsEverydayMarksPage = true
                if page == .letters {
                    clearSymbolMarksOverride()
                    // Every 返回 path lands here, including the 9 键 123 pad's own key.
                    endLayoutJumpVisit()
                } else {
                    leaveLayoutJumpVisit(for: page)
                }
                // Decided once per visit: committing the composition with the first symbol
                // must not resize every key row under the finger.
                symbolPageKeepsCandidates = page != .letters && controller.snapshot.isComposing
            }
            .onChange(of: controller.keyboardType) { syncHostPage() }
            .onAppear { syncHostPage() }
            .onAppear { announceSwitchFromOtherPackage() }
            .onChange(of: controller.awaitsOtherPackage) { restoreKeysAfterFailedSwitch() }
            // Another package's keyboard list loads after its keys: the notice catches up with it.
            .onChange(of: controller.userKeyboardChoices) {
                if layoutHintName != nil { layoutHintName = currentInputMethodName }
            }
            .onAppear { refreshContentDock() }
            .onChange(of: idleToolbarInput.showsInput) { _, shows in
                if shows { toolbarRested = false }
            }
            .task(id: idleToolbarInput.showsInput) {
                guard !idleToolbarInput.showsInput, !toolbarRested else { return }
                try? await Task.sleep(for: IdleToolbarInput.restDelay)
                if !Task.isCancelled { toolbarRested = true }
            }
            .onAppear { withAnimation(.easeOut(duration: 0.2)) { headerRevealed = true } }
            .onChange(of: hostBindingTick) {
                voiceReview = nil
                voiceExpanded = false
                voiceRemote.settle()
                refreshContentDock()
                clearSymbolMarksOverride()
                refreshKana12Preferences()
            }
    }

    private func observeDefinitionChanges<Content: View>(_ content: Content) -> some View {
        content
            .onAppear { reconcileDefinition() }
            .onAppear { injectCompactSpellingCapability() }
            // Reading-row eligibility report (fact): the host grants/revokes height from it and records it as a cold-start hint.
            .onAppear { onReadingRowReport?(readingRowReport) }
            .onChange(of: readingRowReport) { onReadingRowReport?(readingRowReport) }
            // The next cold start draws these keys while the engine starts (`KeyboardStartingKeys`).
            .onChange(of: activeDefinition?.id, initial: true) { _, id in
                if let id { UserDefaults.standard.set(id, forKey: KeyboardStartingKeys.lastLayoutKey) }
            }
            // Definition/physical-structure change: observe **content** (LayoutDefinition is Equatable). An in-place
            // registry update under the same id must also go through the transaction, rather than flipping a Bool and leaving a stale lock usable across definitions.
            .onChange(of: activeDefinition) { old, new in
                keyAreaGeneration &+= 1
                choiceHold.rail = nil
                choiceHold.row = nil
                clearSymbolMarksOverride()
                handleActiveDefinitionObservation(from: old, to: new)
            }
            .onChange(of: layoutRegistry) { reconcileDefinition() }
            .onChange(of: selectedLayoutID) {
                reconcileDefinition()
            }
    }

    /// Presentation, layout and dock-change hooks only; never per key.
    private func refreshContentDock() {
        voiceEnabled = KeyboardRecipeStore.canWriteSharedContainer && VoicePreferences.isEnabled
        idleToolbarEnabled = KeyboardIdleToolbarPreferences.read(from: KeyboardIdleToolbarPreferences.defaults)
        idleToolbarLayout = KeyboardIdleToolbarLayoutPreferences.read(
            from: KeyboardIdleToolbarLayoutPreferences.defaults)
        let dock = KeyboardContentDockPreferences.dock(for: controller.layout)
        ContentDockCache.docks[controller.layout] = dock
        if contentDock != dock { contentDock = dock }
        let side = NineKeyCandidateSidePreferences.current
        if nineKeyCandidateSide != side { nineKeyCandidateSide = side }
        let widths = KeyboardWidthPreferences.refresh()
        if widthSettings != widths {
            widthSettings = widths
            // Every key moves under any retained touch.
            keyAreaGeneration &+= 1
            KeyboardRoutedTouch.clear()
        }
    }

    private func observeFeedbackLifecycle<Content: View>(_ content: Content) -> some View {
        content
            // The extension can be suspended before the next field check,
            // including between recognition and presentation of the review.
            .onReceive(NotificationCenter.default.publisher(for: .keyboardPanelHostWillDisappear)) { notification in
                reviewHostLeft(notification)
            }
            .onAppear {
                // Feedback lifecycle (token-paired): on appear, refresh shared preferences and warm up lightly
                // (process capabilities are already declared by the host); disappear ends with this session's token;
                // when the controller/view is replaced, a late disappear from the old view does not release the new view's warm-up.
                // The key path does no UserDefaults/lock I/O; composing the effect-token comparison and calling feedback
                // still have a cost, so zero overhead is not claimed.
                feedback.refreshPreferences()
                feedbackLifecycleToken = feedback.prepare()
                installKana12PanelBinding()
            }
            .onDisappear {
                voiceReview = nil
                voiceExpanded = false
                voiceRemote.settle()
                finishPanelLifecycle()
            }
    }

}

/// Docking or undocking moves every key, so it cancels keys and recorded routes even before
/// the next touch. Width is deliberately absent: a live resize (Stage Manager) must not
/// recreate every key view per frame.
private struct WideContentSignature: Equatable {
    let isWideSurface: Bool
    let active: Bool
    let headerlessToolRail: Bool
    let dock: KeyboardContentDock
}

/// The dock each layout last resolved to in this process. A new panel value seeds its state
/// from here; `refreshContentDock` keeps it current.
@MainActor
private enum ContentDockCache {
    static var docks: [KeyboardLayoutKind: KeyboardContentDock] = [:]

    static func dock(for layout: KeyboardLayoutKind) -> KeyboardContentDock {
        if let dock = docks[layout] { return dock }
        let dock = KeyboardContentDockPreferences.dock(for: layout)
        docks[layout] = dock
        return dock
    }
}

/// Registers the docked content's live frame with `KeyboardRoutedTouch`, so a touch in the
/// blank margins is not routed to the nearest key. The frame is read at hit-test time, in
/// window coordinates, from this view; a removed or replaced reporter takes its region with it.
private struct WideContentFrameReporter: UIViewRepresentable {
    let active: Bool

    func makeUIView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.active = active
        return view
    }

    func updateUIView(_ view: ReporterView, context: Context) { view.active = active }

    static func dismantleUIView(_ view: ReporterView, coordinator: ()) { view.active = false }

    final class ReporterView: UIView {
        var active = false { didSet { if active != oldValue { register() } } }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            register()
        }

        private func register() {
            KeyboardRoutedTouch.registerWideContent(self, active: active && window != nil)
        }
    }
}

/// Non-observed width snapshot for split activation. The whole keyboard width decides a split
/// once; reading it through a reference keeps that value out of SwiftUI's invalidation set, while
/// every key-area geometry still sees the already-settled split.
final class KeyboardPanelWidthBox {
    private(set) var contentWidth: Double = 0
    private(set) var mainSplitWidth: Double = 0
    /// The width a page's own automatic split is decided on: the content width with the margins
    /// still counted, so a margin never undoes a split.
    private(set) var pageSplitWidth: Double = 0
    /// The blank margin on each side of the key area, already part of neither width above.
    private(set) var sideMargin: CGFloat = 0
    /// The 9-key candidates sit in their own column beside the keys.
    private(set) var showsSideCandidates = false

    func recordSideCandidates(_ shows: Bool) { showsSideCandidates = shows }

    @discardableResult
    func record(
        contentWidth: CGFloat, mainSplitWidth: CGFloat, pageSplitWidth: CGFloat, sideMargin: CGFloat = 0
    ) -> Bool {
        let next = Double(contentWidth)
        let nextMainSplit = Double(mainSplitWidth)
        let nextPageSplit = Double(pageSplitWidth)
        guard
            next != self.contentWidth || nextMainSplit != self.mainSplitWidth
                || nextPageSplit != self.pageSplitWidth || sideMargin != self.sideMargin
        else { return false }
        self.contentWidth = next
        self.mainSplitWidth = nextMainSplit
        self.pageSplitWidth = nextPageSplit
        self.sideMargin = sideMargin
        return true
    }
}

/// The key area's frame, for the 9-key side candidates to line up with.
struct NineKeyAreaBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Non-observed storage for the 9-key side column: the list on screen and the one fading out.
final class SideCandidateHold {
    var shown: [BrowserCandidate] = []
    var outgoing: [BrowserCandidate] = []
}

/// Non-observed storage for `KeyboardPanelView.choiceHold`.
final class HeldReadingChoices {
    var rail: KeyboardPanelView.T9RailChoices?
    var row: CandidateReadingRowContent?
}

/// What the toolbar's one-handed button shows and does.
public struct OneHandToolbarControl {
    let mode: KeyboardOneHandMode
    /// Off turns on the last side used; on turns off.
    let toggle: () -> Void

    public init(mode: KeyboardOneHandMode, toggle: @escaping () -> Void) {
        self.mode = mode
        self.toggle = toggle
    }
}

/// Host-supplied idle-toolbar slot descriptor (such as the extension's scripts button).
/// Keeps host-specific availability and metadata decoupled from `KeyboardPanelView`'s styling.
public struct IdleToolbarSlotEntry {
    let title: String
    let icon: String
    let accessibilityIdentifier: String
    let isAvailable: @MainActor () -> Bool

    public init(
        title: String,
        icon: String,
        accessibilityIdentifier: String,
        isAvailable: @escaping @MainActor () -> Bool
    ) {
        self.title = title
        self.icon = icon
        self.accessibilityIdentifier = accessibilityIdentifier
        self.isAvailable = isAvailable
    }
}
