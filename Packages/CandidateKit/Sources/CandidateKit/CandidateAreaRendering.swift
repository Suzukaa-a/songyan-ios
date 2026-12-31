import Foundation
import KeyboardCore
import SwiftUI
import os

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

#if canImport(UIKit)
    private typealias CandidatePlatformColor = UIColor
#else
    private typealias CandidatePlatformColor = NSColor
#endif

extension CandidatePlatformColor {
    fileprivate static var controlAccent: CandidatePlatformColor {
        #if canImport(UIKit)
            return UIColor { $0.userInterfaceStyle == .dark ? UIColor.white : UIColor.darkGray }
        #else
            return NSColor.controlAccentColor
        #endif
    }
    fileprivate static var windowBackground: CandidatePlatformColor {
        #if canImport(UIKit)
            return UIColor.systemBackground
        #else
            return NSColor.windowBackgroundColor
        #endif
    }
}

// MARK: - Renderer extension point (source-level; user JSON can only choose parameters within the schema)

/// A candidate area renderer: provides the two views, the collapsed strip (including the composition row layout rules) and the expanded area.
/// The default implementation ships with the package (`DefaultCandidateAreaRenderer`); downstream developers register
/// their own at compile time, replacing rendering without touching EngineBackend/InputSession.
public protocol CandidateAreaRendering {
    /// Renderer ID (referenced by host code; v1 registers only "default" with the package).
    static var rendererID: String { get }
    /// Collapsed candidate strip (including the composition row and paging/expand controls).
    @MainActor func collapsedView(context: CandidateAreaContext) -> AnyView
    /// Expanded current page candidates (used when replacing the main key area).
    @MainActor func expandedView(context: CandidateAreaContext) -> AnyView
}

/// Renderer descriptor registered as a type-erased view (keeps protocol generics from spreading to the host).
public struct CandidateRendererDescriptor: Sendable {
    public let id: String
    public let makeCollapsed: @MainActor @Sendable (CandidateAreaContext) -> AnyView
    public let makeExpanded: @MainActor @Sendable (CandidateAreaContext) -> AnyView
    public init(
        id: String,
        makeCollapsed: @escaping @MainActor @Sendable (CandidateAreaContext) -> AnyView,
        makeExpanded: @escaping @MainActor @Sendable (CandidateAreaContext) -> AnyView
    ) {
        self.id = id
        self.makeCollapsed = makeCollapsed
        self.makeExpanded = makeExpanded
    }
}

/// Compile-time registry. App/extension main each register the renderers they need at startup; thread safety is
/// just a lightweight lock, and registration happens before rendering.
public enum CandidateRendererRegistry {
    private static let renderers = OSAllocatedUnfairLock(initialState: [String: CandidateRendererDescriptor]())

    public static func register(_ descriptor: CandidateRendererDescriptor) {
        renderers.withLock { $0[descriptor.id] = descriptor }
    }

    /// An unknown ID falls back to default (an unregistered renderer referenced by the host neither crashes nor renders nothing).
    @available(macOS 14.0, iOS 17.0, *)
    public static func renderer(id: String) -> CandidateRendererDescriptor {
        renderers.withLock { renderers in
            renderers[id] ?? renderers[DefaultCandidateAreaRenderer.rendererID] ?? .plainText
        }
    }

    public static var availableIDs: [String] {
        renderers.withLock { Array($0.keys).sorted() }
    }
}

// MARK: - Default renderer (the current UX as a parameterized implementation; the skin is injected via the environment)

/// Default renderer (macOS 14+ / iOS 17+):
///   - the composition row shows per `compositionRow.visible` (default: hidden without input);
///   - collapsed = a single horizontal row + paging/expand control placement per config;
///   - expanded current page = list/grid (columns/spacing/long-sentence rows configurable);
///   - colors/sizes come from the skin environment injected by the host (`CandidateSkinToken`);
///     this renderer carries no colors of its own, avoiding a third skin.
@available(macOS 14.0, iOS 17.0, *)
public struct DefaultCandidateAreaRenderer: CandidateAreaRendering {
    public static let rendererID = "default"
    public init() {}

    @MainActor public func collapsedView(context: CandidateAreaContext) -> AnyView {
        AnyView(DefaultCollapsedCandidateBar(context: context))
    }

    @MainActor public func expandedView(context: CandidateAreaContext) -> AnyView {
        AnyView(DefaultExpandedCandidates(context: context))
    }
}

// MARK: Skin bridge (the host brings in KeyboardAppearance values; values only, no types)

/// Color/font values the renderer needs. Resolved from SkinKit by the host and injected.
public struct CandidateSkinToken: Sendable {
    public var candidateColor: Color
    public var secondaryColor: Color
    public var accentColor: Color
    public var panelColor: Color
    public var fontFamily: String  // system/rounded/serif/monospaced
    public var fontWeight: String  // regular/medium/semibold
    public init(
        candidateColor: Color, secondaryColor: Color, accentColor: Color,
        panelColor: Color, fontFamily: String = "system", fontWeight: String = "medium"
    ) {
        self.candidateColor = candidateColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.panelColor = panelColor
        self.fontFamily = fontFamily
        self.fontWeight = fontWeight
    }
}

private struct CandidateSkinTokenKey: EnvironmentKey {
    static let defaultValue = CandidateSkinToken(
        candidateColor: .primary, secondaryColor: .secondary,
        accentColor: Color(CandidatePlatformColor.controlAccent),
        panelColor: Color(CandidatePlatformColor.windowBackground))
}

extension EnvironmentValues {
    /// Skin values consumed by the default renderer; the host injects them in the keyboard environment (same source, SkinKit).
    public var candidateSkinToken: CandidateSkinToken {
        get { self[CandidateSkinTokenKey.self] }
        set { self[CandidateSkinTokenKey.self] = newValue }
    }
}

extension CandidateSkinToken {
    func font(_ size: Double) -> Font {
        CandidateTextFont.swiftUI(size: size, family: fontFamily, weight: fontWeight)
    }
}

// MARK: Collapsed strip

@available(macOS 14.0, iOS 17.0, *)
private struct CandidateLoadingActions: ViewModifier {
    let context: CandidateAreaContext

    func body(content: Content) -> some View {
        // The condition lives inside the actions, not around `content`: a branch
        // there swaps the wrapped ScrollView for a new one when the last page
        // arrives, dropping its momentum and scroll position.
        content.accessibilityActions {
            if context.hasMoreEntries {
                Button {
                    context.actions.perform(.loadMore)
                } label: {
                    if context.visibleEntries == nil && context.browser.needsEarlier {
                        Text("candidate.control.loadEarlier", bundle: .module)
                    } else {
                        Text("candidate.control.loadMore", bundle: .module)
                    }
                }
            }
        }
    }
}

/// Reads the next pages while the user is still `prefetchDistance` entries away
/// from the loaded end, so a fling finds them in place instead of stopping at the
/// end and watching them arrive. The tail sentinel stays for short lists.
@available(macOS 14.0, iOS 17.0, *)
private struct CandidatePrefetch: ViewModifier {
    private let identity: CandidateSentinelIdentity?
    private let actions: CandidateAreaActionSink?

    init(context: CandidateAreaContext, isTrigger: Bool, kind: CandidateSentinelIdentity.Kind) {
        // Each row outlives its first appearance. Retain only the page trigger,
        // not the entire browser snapshot as it grows.
        identity =
            isTrigger
            ? CandidateSentinelIdentity(
                generation: context.browser.generation, frontier: context.entryFrontier, kind: kind)
            : nil
        // A failed page waits for an explicit retry, as at the tail.
        let canLoad = context.visibleEntries != nil || !context.browser.hasIncompletePage
        actions = isTrigger && canLoad ? context.actions : nil
    }

    func body(content: Content) -> some View {
        content.task(id: identity) {
            guard !Task.isCancelled else { return }
            actions?.perform(.loadMore)
        }
    }
}

@available(macOS 14.0, iOS 17.0, *)
extension CandidateAreaContext {
    /// About two expanded screens or four collapsed ones of most schemes.
    static let prefetchDistance = 30

    /// Position in `displayEntries` whose cell or row starts the next read; nil when nothing is left.
    func prefetchIndex(entryCount: Int) -> Int? {
        guard hasMoreEntries, entryCount > 0 else { return nil }
        return max(0, entryCount - Self.prefetchDistance)
    }

    public var hasMoreEntries: Bool { visibleHasMore ?? browser.hasMore }
    var entryFrontier: Int? { visibleFrontier ?? browser.nextPageToLoad }
    /// The expanded list slice: what is not already on the strip above it.
    var expandedEntrySlice: ArraySlice<BrowserCandidate> {
        expandedSkips > 0 ? displayEntries.dropFirst(expandedSkips) : displayEntries[...]
    }

    /// The expanded list: what is not already on the strip above it.
    var expandedEntries: [BrowserCandidate] {
        expandedSkips > 0 ? Array(expandedEntrySlice) : displayEntries
    }

    /// The select action carries real page ownership; the host commits by absolute index from it and never uses a concatenated position as an index.
    public func selectAction(_ entry: BrowserCandidate) -> CandidateAreaAction {
        .selectOnPage(page: entry.pageIndex, index: entry.pageLocalIndex)
    }

    /// Predictions are tap-only and never Space-confirmed, so no primary-candidate highlight is drawn for them.
    func isHighlighted(_ entry: BrowserCandidate) -> Bool {
        !state.isPrediction
            && entry.pageIndex == state.pageIndex
            && entry.pageLocalIndex == state.highlightedIndex
    }

    var collapsedHeight: CGFloat {
        CGFloat(
            CandidateBarDefinition.Collapsed.effectiveHeight(
                bar.collapsed.height, candidateSize: typography.candidateSize))
    }
    /// The band the host seats the strip in, never shorter than the strip's own budget: every cell
    /// and control answers to all of it, while the drawing keeps the budget's size in its middle.
    var collapsedHitHeight: CGFloat { max(collapsedHeight, CGFloat(rowHeight ?? 0)) }

    var scrollIdentity: CandidateScrollIdentity {
        CandidateScrollIdentity(
            generation: browser.generation, rawInput: state.rawInput,
            isFiltered: visibleEntries != nil,
            filteredLeadingEntryID: visibleEntries?.first?.id)
    }
}

/// When the candidate scroll position returns to the start (the strip to the far left, the expanded list to the top).
///
/// On a real composition change (`generation`: changes on every real state recomputation through the engine) or when the
/// front-end reading filter toggles, the old scroll offset is meaningless: keeping it would leave the new composition's
/// first candidate off screen. Read-only appends within one composition (loading forward, filling earlier pages) do **not**
/// reset, so the user is not pulled back to the start mid-scroll. Filter results only append, so the first item
/// distinguishes "switched to another reading" only while filtering.
struct CandidateScrollIdentity: Hashable {
    let generation: CandidateGeneration?
    let rawInput: String
    let isFiltered: Bool
    let filteredLeadingEntryID: String?
}

/// Fixed anchor of the scrolled content (the content view carries this id; resetting = scrolling to the content start).
private enum CandidateScrollAnchor: Hashable { case content, viewport }

@available(macOS 14.0, iOS 17.0, *)
private struct CandidateScrollReset: ViewModifier {
    let identity: CandidateScrollIdentity
    let proxy: ScrollViewProxy
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        // Keep the ScrollView's identity (no rebuild, no transition, the tail
        // sentinel is not re-fired) and jump without animation.
        content.onChange(of: identity) {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(CandidateScrollAnchor.content, anchor: anchor)
            }
        }
    }
}

/// Reference box keeping incremental layout cache state `@MainActor`-isolated inside SwiftUI `@State`
/// without triggering view invalidation when updated during `body` evaluation.
@MainActor
private final class CandidateLayoutCacheBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@available(macOS 14.0, iOS 17.0, *)
private struct DefaultCollapsedCandidateBar: View {
    let context: CandidateAreaContext
    @Environment(\.candidateSkinToken) private var skin
    @State private var layoutCache = CandidateLayoutCacheBox(CandidateCollapsedFlow.IncrementalCache())

    private var state: CandidatePresentationState { context.state }
    private var bar: CandidateBarDefinition { context.bar }

    private var stripDefinition: CandidateBarDefinition.Collapsed { bar.collapsed }
    private var hitHeight: CGFloat { context.collapsedHitHeight }

    var body: some View {
        let entries = context.displayEntries
        HStack(spacing: 0) {
            if context.visibleEntries == nil && context.browser.needsEarlier {
                let retrying = context.browser.hasIncompleteEarlierPage
                CandidatePageButton(
                    context: context, symbol: retrying ? "arrow.clockwise" : "chevron.left",
                    label: retrying
                        ? String(localized: "candidate.control.retryLoadEarlier", bundle: .module)
                        : String(localized: "candidate.control.loadEarlier", bundle: .module),
                    action: .loadMore)
            }
            // Expanded, the strip stays where it is: it is the first row of the list below it.
            if entries.isEmpty && context.visibleEntries == nil {
                Text("candidate.header.composingHint", bundle: .module)
                    .font(.caption)
                    .foregroundStyle(skin.secondaryColor)
                    .frame(maxWidth: .infinity, minHeight: hitHeight, alignment: .leading)
                    .padding(.horizontal, 8)
            } else if !entries.isEmpty {
                GeometryReader { geometry in
                    strip(entries: entries, width: geometry.size.width)
                }
            }
            // Scrolling loads naturally. A retry is shown only after an actual failed read.
            if context.visibleEntries == nil && context.browser.hasIncompletePage && !context.browser.needsEarlier {
                CandidatePageButton(
                    context: context, symbol: "arrow.clockwise",
                    label: String(localized: "candidate.control.retryLoad", bundle: .module),
                    action: .loadMore)
            }
            if bar.controls.showsExpand, !entries.isEmpty {
                CandidateExpandControl(context: context)
            }
        }
        .frame(height: hitHeight)
        // Same fixed header budget, immediate replacement: never retain the old
        // horizontal candidates alongside the expanded browser during a transition.
        // The candidate strip deliberately owns NO transition of its own: it stays
        // fully opaque; page changes do not animate either the candidate strip
        // or an ancestor key-area surface.
    }

    /// The collapsed strip of candidates. With few short candidates, cells are even-width and fill the row (no half-screen of
    /// blank space); otherwise they follow the **intrinsic text width**. A cell **may exceed the viewport**: a long candidate
    /// shows its full text in the same horizontal ScrollView, and **normal words are never shrunk/elided to fit a fixed screen width**.
    /// The paging/expand controls sit outside the scroll area, always visible and tappable; taps still resolve by the entry's page ownership (absolute).
    /// The tail sentinel triggers a **read-only** load of the next unloaded page by "composition identity + frontier": when
    /// content is shorter than one screen or scrolled to the loaded tail it keeps appending until earlier and last pages are covered.
    /// The sentinel id includes the composition identity, so a new composition with the same frontier retriggers too; the last page removes it to avoid an onAppear loop.
    @ViewBuilder
    private func strip(entries: [BrowserCandidate], width: CGFloat) -> some View {
        let spacing = max(0, stripDefinition.cellSpacing)
        // Content has 2pt padding on each side (see `.padding(.horizontal, 2)` below), deducted from the available width.
        let available = max(0, width - 4)
        let cacheKey = CandidateCollapsedFlow.IncrementalCache.Key(
            generation: context.browser.generation,
            availableWidth: available,
            typography: context.typography,
            collapsed: stripDefinition,
            fillsAvailableWidth: stripDefinition.fillsAvailableWidth ?? true,
            showsComments: context.showsComments && context.showsCollapsedComments,
            isFiltered: context.visibleEntries != nil,
            filteredLeadingEntryID: context.visibleEntries?.first?.id)
        let layout = layoutCache.value.layout(entries: entries, key: cacheKey)
        // Candidate widths change as pages arrive; switching container types at
        // the overflow threshold remounts every cell and the load sentinel.
        let wholeCells =
            layout.scrolls
            ? CandidateCollapsedFlow.wholeCellViewportWidth(
                cellWidths: layout.cellWidths,
                spacing: spacing, availableWidth: available) + 4
            : width
        // Collapsed, the row runs to the controls and the candidate that does not fit shows its
        // start fading out, so the row reads as going on and scrolls from any point of it.
        // Expanded, the row is the list's first row: it ends on a whole candidate, and the list
        // below starts with the next one.
        let fades = layout.scrolls && !context.isExpanded
        let viewport = context.isExpanded ? wholeCells : width
        let fade = CandidateCollapsedFlow.trailingFadeWidth
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                CollapsedCandidateRow(
                    context: context, entries: entries,
                    cellWidths: layout.cellWidths, spacing: spacing, viewportWidth: viewport
                )
                .padding(.leading, 2)
                // The end of the list scrolls clear of the fade.
                .padding(.trailing, fades ? fade : 2)
                .frame(minWidth: viewport, alignment: .leading)
                .id(CandidateScrollAnchor.content)
            }
            .modifier(CandidateTrailingFade(width: fades ? fade : 0))
            .scrollBounceBehavior(.basedOnSize)
            // A row that fits has nothing to scroll, so its pan must not take a tap that drifts
            // sideways: the candidate keeps it while the finger stays on it, as a plain button would.
            .scrollDisabled(!layout.scrolls || context.isExpanded)
            .coordinateSpace(name: CandidateScrollAnchor.viewport)
            .sharpCandidateScrollEdges()
            // Native horizontal scrolling is the browsing: no DragGesture triggers engine paging, so nothing is committed and
            // the engine highlight does not move; cross-page appending is done read-only by tailSentinel.
            // A new composition starts at its first candidate, not at the
            // previous composition's horizontal offset.
            .modifier(
                CandidateScrollReset(
                    identity: context.scrollIdentity,
                    proxy: proxy, anchor: .leading)
            )
            // Expanding lays the list out from the strip's first candidate.
            .onChange(of: context.isExpanded) { _, expanded in
                guard expanded else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo(CandidateScrollAnchor.content, anchor: .leading) }
            }
            .frame(width: viewport)
            .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("candidate.header.title", bundle: .module))
        .modifier(CandidateLoadingActions(context: context))
        .preference(
            key: CandidateStripFirstRowKey.self,
            value: CandidateCollapsedFlow.wholeCellCount(
                cellWidths: layout.cellWidths, spacing: spacing, viewportWidth: wholeCells - 4))
    }

}

/// Fades the strip's trailing edge to clear: the candidate cut by it reads as the row going on.
private struct CandidateTrailingFade: ViewModifier {
    let width: CGFloat

    func body(content: Content) -> some View {
        if width > 0 {
            content.mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: width)
                }
            }
        } else {
            content
        }
    }
}

/// Production cells and the load sentinel stay mounted across width changes.
@available(macOS 14.0, iOS 17.0, *)
struct CollapsedCandidateRow: View {
    let context: CandidateAreaContext
    let entries: [BrowserCandidate]
    let cellWidths: [CGFloat]
    let spacing: CGFloat
    let viewportWidth: CGFloat

    @Environment(\.candidateSkinToken) private var skin
    @Environment(\.colorSchemeContrast) private var contrast

    private var stripDefinition: CandidateBarDefinition.Collapsed { context.bar.collapsed }
    private var effectiveHeaderHeight: CGFloat { context.collapsedHeight }
    private var hitHeight: CGFloat { context.collapsedHitHeight }
    private var bandSlack: CGFloat { (hitHeight - effectiveHeaderHeight) / 2 }

    /// Cells per lazy child. One lazy child per cell makes every appended page re-place
    /// hundreds of children mid-fling; chunks keep that count small, as the expanded rows do.
    static let chunkSize = 8

    var body: some View {
        let count = entries.count
        let prefetch = context.prefetchIndex(entryCount: count)
        let prefetchX = prefetch.map { cellWidths.prefix($0).reduce(0, +) + CGFloat($0) * spacing }
        // The gap between candidates belongs to the cells on either side, half each, so a tap that
        // lands between two candidates still picks the nearer one. The row is pulled out by the
        // same half gap at both ends, so every candidate stays where the spacing puts it.
        LazyHStack(spacing: 0) {
            ForEach(Array(stride(from: 0, to: count, by: Self.chunkSize)), id: \.self) { start in
                let chunk = start..<min(start + Self.chunkSize, count)
                LazyScrollItem {
                    HStack(spacing: 0) {
                        ForEach(chunk, id: \.self) { index in
                            cell(entries[index], width: cellWidths.indices.contains(index) ? cellWidths[index] : 44)
                        }
                    }
                }
            }
            tailSentinel
        }
        .padding(.horizontal, -spacing / 2)
        .background {
            GeometryReader { geometry in
                let x = geometry.frame(in: .named(CandidateScrollAnchor.viewport)).minX
                // A fixed lead starts at the first chunk of a new short list. Use it only
                // after scrolling; the tail still fills wide viewports without a gesture.
                let browsingNearEnd = prefetchX.map { x < -0.5 && $0 + x <= viewportWidth } ?? false
                Color.clear.modifier(
                    CandidatePrefetch(
                        context: context,
                        isTrigger: prefetch != nil && (context.browser.needsEarlier || browsingNearEnd),
                        kind: .collapsedTail))
            }
        }
    }

    /// Tail read-only loading sentinel: identity = structured (composition identity + frontier + view kind), present only
    /// while unloaded pages exist. A structured Hashable removes string-concatenation ambiguity; on an incomplete read the
    /// frontier is unchanged and the sentinel identity stable, so `onAppear` does not retrigger without bound (the user can retry manually).
    @ViewBuilder
    private var tailSentinel: some View {
        if context.hasMoreEntries, entries.count > 0 {
            Color.clear
                .frame(width: 1, height: 1)
                .id(
                    CandidateSentinelIdentity(
                        generation: context.browser.generation,
                        frontier: context.entryFrontier,
                        kind: .collapsedTail)
                )
                .onAppear { context.actions.perform(.loadMore) }
        }
    }

    @ViewBuilder
    private func cell(_ entry: BrowserCandidate, width: CGFloat) -> some View {
        let highlighted = context.isHighlighted(entry)
        // Narrow cells (about 50pt when five items fill the row) shrink their padding automatically so text keeps fidelity and a
        // two-character candidate is not truncated to an ellipsis for padding; wide cells restore the configured cellPaddingX.
        let padX = min(stripDefinition.cellPaddingX, max(4, (width - 40) / 2))
        let maxText = max(20, width - padX * 2)
        // The engine comment is drawn on the candidate's own line, so it adds width but no height. Scaling the block
        // with `scaleEffect` to fit a limited header budget triggers offscreen resampling and turns the whole
        // row into a blurry smear; the primary candidate is always rasterized directly at its own size, and the layout box is clamped into the budget by the shared policy, never scaled as a whole.
        let budget = effectiveHeaderHeight
        let blockHeight = CandidateCollapsedFlow.fittedBlockHeight(
            blockHeight: CandidateCollapsedFlow.estimatedBlockHeight(
                typography: context.typography, hasComment: false),
            budget: budget)
        let lift = CandidateCollapsedFlow.clampedLift(context.contentLift, blockHeight: blockHeight, budget: budget)
        let actions = context.actions
        let selection = context.selectAction(entry)
        Button {
            actions.perform(selection)
        } label: {
            VStack(spacing: 1) {
                // Baseline alignment keeps the smaller comment on the candidate's writing line instead of floating at its centre.
                HStack(alignment: .lastTextBaseline, spacing: 4) {
                    if let badge = entry.selectionBadge {
                        Text(badge)
                            .font(skin.font(context.typography.secondarySize))
                            .foregroundStyle(skin.secondaryColor)
                            .lineLimit(1)
                    }
                    // Simplified Chinese is the system's default glyph form, so it keeps the plain
                    // SwiftUI text; only Traditional and Japanese need the language-tagged label.
                    if !context.inputLanguage.needsLanguageTag {
                        Text(entry.text)
                            .font(skin.font(context.typography.candidateSize))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        CandidateLanguageText(
                            text: entry.text, language: context.inputLanguage,
                            fontSize: context.typography.candidateSize,
                            fontFamily: skin.fontFamily, fontWeight: skin.fontWeight,
                            color: skin.candidateColor, lineLimit: 1, truncation: .tail)
                    }
                    if context.showsCollapsedComments, !entry.comment.isEmpty {
                        Text(entry.comment)
                            .font(skin.font(context.typography.secondarySize))
                            .foregroundStyle(highlighted ? skin.candidateColor : skin.secondaryColor)
                            .lineLimit(1)
                    }
                }
                // Reserve the same baseline for every candidate, including the underline.
                Group {
                    Capsule()
                        .fill(
                            highlighted
                                ? skin.candidateColor.opacity(
                                    CandidateTouchMetrics.indicatorOpacity(increasedContrast: contrast == .increased))
                                : .clear
                        )
                        .frame(width: underlineWidth(entry.text, maxWidth: maxText), height: 2)
                }
            }
            .foregroundStyle(skin.candidateColor)
            // Never scaleEffect the candidate content as a whole; keep the native font size and native glyph rasterization.
            .frame(height: blockHeight)
            // A layout offset (not a render transform): the block sits `lift`
            // above centre while the cell below keeps the full-height hit area.
            .padding(.bottom, lift * 2)
            .padding(.horizontal, padX)
            .frame(width: width)
            // The hit target keeps the 44pt horizontal minimum while matching the exact header height.
            .frame(minWidth: 44, minHeight: hitHeight)
            .padding(.horizontal, spacing / 2)
            .contentShape(Rectangle())
        }
        // Touch-down paints an inset backing *under* the glyphs; the glyphs never move or fade. The
        // backing stays inside the candidate's own width, not the half gaps it also answers to.
        .buttonStyle(
            CandidateTapStyle(
                tint: skin.candidateColor, horizontalInset: CandidateTouchMetrics.horizontalInset + spacing / 2,
                extraTopInset: bandSlack, extraBottomInset: lift * 2 + bandSlack,
                prepareAction: { actions.prepare(selection) })
        )
        .candidateAccessibility(entry, highlighted: highlighted)
    }

    /// The underline width fits the candidate text (CJK about 1em) and is capped inside the cell, never crossing it.
    private func underlineWidth(_ text: String, maxWidth: CGFloat) -> CGFloat {
        let unit = context.typography.candidateSize
        let cjk = text.filter { $0.unicodeScalars.first.map { $0.value > 0x2E80 } ?? false }.count
        let latin = max(0, text.count - cjk)
        let approx = CGFloat(cjk) * unit + CGFloat(latin) * unit * 0.62 + 8
        return min(max(14, approx), maxWidth)
    }

}

/// One control beside the strip: paging, retry or expand.
@available(macOS 14.0, iOS 17.0, *)
private struct CandidatePageButton: View {
    let context: CandidateAreaContext
    let symbol: String
    let label: String
    let action: CandidateAreaAction
    @Environment(\.candidateSkinToken) private var skin

    var body: some View {
        // Follows the candidates' lift: the chip keeps its top inset and gives up
        // the lifted amount at the bottom, so arrow and glyphs share one centre.
        let height = context.collapsedHeight
        let hitHeight = context.collapsedHitHeight
        let bandSlack = (hitHeight - height) / 2
        let pill = CandidateTouchMetrics.pillHeight(hitHeight: height)
        let block = CandidateCollapsedFlow.fittedBlockHeight(
            blockHeight: CandidateCollapsedFlow.estimatedBlockHeight(
                typography: context.typography,
                hasComment: false),
            budget: height)
        let lift = CandidateCollapsedFlow.clampedLift(
            context.contentLift, blockHeight: block,
            budget: height)
        Button {
            context.actions.perform(action)
        } label: {
            KeyboardControlSymbol(systemName: symbol)
                // A bare glyph like the delete key beside it in the expanded header: no plate of its
                // own, which read as a lone button in another style. The press pill still shows it.
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(skin.candidateColor)
                .frame(width: CandidateTouchMetrics.controlChipWidth, height: pill - lift * 2)
                .padding(.bottom, lift * 2)
                .frame(width: 44, height: hitHeight)
                .contentShape(Rectangle())
        }
        // The press backing coincides with the visible chip.
        .buttonStyle(
            CandidateTapStyle(
                tint: skin.candidateColor,
                horizontalInset: CandidateTouchMetrics.controlHorizontalInset,
                extraTopInset: bandSlack, extraBottomInset: lift * 2 + bandSlack)
        )
        .accessibilityLabel(label)
    }
}

/// The strip's expand and collapse control. A host that seats its own tools between the strip and
/// this control turns off `controls.showsExpand` and draws it here, in the same place and look.
@available(macOS 14.0, iOS 17.0, *)
public struct CandidateExpandControl: View {
    let context: CandidateAreaContext

    public init(context: CandidateAreaContext) { self.context = context }

    public var body: some View {
        CandidatePageButton(
            context: context,
            // Down opens the list below the strip; up folds it back.
            symbol: context.isExpanded ? "chevron.up" : "chevron.down",
            label: context.isExpanded
                ? String(localized: "candidate.control.collapse", bundle: .module)
                : String(localized: "candidate.control.expand", bundle: .module),
            action: context.isExpanded ? .collapse : .expand)
    }
}

@available(macOS 14.0, iOS 17.0, *)
extension View {
    /// Shared accessibility description of candidate cells: label = selection marker + candidate; value = selection key + real comment/reading;
    /// the hint describes the result, not the gesture (HIG); Voice Control can speak the candidate text directly.
    fileprivate func candidateAccessibility(_ entry: BrowserCandidate, highlighted: Bool) -> some View {
        let label = InterfacePunctuation.clauses([entry.selectionBadge, entry.text].compactMap { $0 })
        // The visible candidate text comes first: it is what Voice Control shows and matches.
        let inputLabels = label == entry.text ? [entry.text] : [entry.text, label]
        return accessibilityLabel(label)
            .accessibilityValue(candidateAccessibilityValue(entry))
            .accessibilityHint(Text("candidate.accessibility.commitHint", bundle: .module))
            .accessibilityInputLabels(inputLabels.map { Text(verbatim: $0) })
            .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}

// MARK: Expanded candidates (default adaptive text-width flow; user-configurable list / grid; cross-page scroll loading)

@available(macOS 14.0, iOS 17.0, *)
private struct DefaultExpandedCandidates: View {
    let context: CandidateAreaContext
    @Environment(\.candidateSkinToken) private var skin
    @Environment(\.displayScale) private var displayScale

    /// Whole touch rows filling the real scroll viewport: otherwise the fixed keyboard budget
    /// exposes only the glyph tops of the next row before the user scrolls.
    private func rowHeight(viewport: CGFloat) -> CGFloat {
        CandidateExpandedFlow.fittedRowHeight(
            rowAreaHeight: CandidateExpandedFlow.rowAreaHeight(totalHeight: viewport),
            spacing: CGFloat(context.bar.expandedRowSpacing),
            displayScale: displayScale)
    }

    private var state: CandidatePresentationState { context.state }
    private var bar: CandidateBarDefinition { context.bar }

    var body: some View {
        // The expanded area's width is decided by host geometry (the panel gives a fixed height); the outer GeometryReader
        // supplies the available width so `adaptive` can break rows by **actual text width**. ScrollView + LazyVStack
        // stays lazy: the sentinel's onAppear fires only when scrolled to the bottom, keeping the read-only loadMore contract.
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    ExpandedCandidateRows(
                        context: context,
                        // -4 = 2pt horizontal content padding on each side, so row width does not exceed the visible area.
                        availableWidth: max(0, geometry.size.width - 4),
                        rowHeight: rowHeight(viewport: geometry.size.height),
                        minimumRows: context.bar.expanded.isAdaptive
                            ? Int(
                                (CandidateExpandedFlow.rowAreaHeight(totalHeight: geometry.size.height)
                                    + CGFloat(context.bar.expandedRowSpacing))
                                    / (rowHeight(viewport: geometry.size.height)
                                        + CGFloat(context.bar.expandedRowSpacing)) + 0.01)
                            : 0
                    )
                    .padding(.horizontal, 2)
                    .padding(.top, CandidateExpandedFlow.topInset)
                    // No bottom padding inside the scroll content: the one bottom
                    // inset lives outside the viewport. Whole rows then fill the
                    // viewport exactly, so a list that fits does not scroll/bounce
                    // by a stray inset, and the last row still clears the bottom bar.
                    .id(CandidateScrollAnchor.content)
                }
                .sharpCandidateScrollEdges()
                .scrollBounceBehavior(.basedOnSize)
                // One system flash says "this list scrolls" without any decoration.
                .scrollIndicatorsFlash(onAppear: true)
                .modifier(
                    CandidateScrollReset(
                        identity: context.scrollIdentity,
                        proxy: proxy, anchor: .top))
            }
            .accessibilityLabel(
                context.hasMoreEntries
                    ? Text("candidate.accessibility.listMore", bundle: .module)
                    : Text("candidate.accessibility.list", bundle: .module)
            )
            .accessibilityElement(children: .contain)
            .modifier(CandidateLoadingActions(context: context))
            // Expanded candidates must not fade the bottom with a gradient `mask` or translucent overlay (that would
            // dim real candidate text and may trigger offscreen resampling). Scroll affordance comes from the content itself
            // and the tail sentinel; candidate text is always fully opaque and natively rasterized, identically for **all layouts** (26/14/9).
            // Bottom inset: breathing room between the last row and the real bottom bar so touch areas do not hug it.
            .padding(.bottom, CandidateExpandedFlow.bottomInset)
            // Opening the browser is an explicit opportunity to read one more page,
            // even when a short lazy stack never produces a useful scroll gesture.
            .task(id: context.browser.generation) {
                guard !Task.isCancelled, context.hasMoreEntries else { return }
                context.actions.perform(.loadMore)
            }
        }
        // The outer candidate surface owns the inherited scroll-edge policy;
        // a leaf-level modifier alone may be bypassed by nested GeometryReader.
        .sharpCandidateScrollEdges()
    }

}

/// Lazy stacks and grids can retain many screens of buttons. Keep their
/// measured space while offscreen so the scroll offset stays put, including
/// when a candidate wraps or a row uses variable-width cells.
@available(macOS 14.0, iOS 17.0, *)
public struct LazyScrollItem<Content: View>: View {
    private let content: () -> Content
    @State private var size = CGSize.zero
    @State private var visible = true

    public init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    public var body: some View {
        ZStack {
            if visible || size == .zero {
                content()
                    .onGeometryChange(for: CGSize.self) {
                        $0.size
                    } action: {
                        size = $0
                    }
            } else {
                Color.clear.frame(width: size.width, height: size.height)
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

/// The **real row content** of the expanded area (adaptive / list / grid + cells + tail sentinel). `ScrollView`
/// is only its scroll container; production and tests use this **same** view so tests do not copy a drifting layout
/// (and to work around `ImageRenderer` being unable to rasterize `ScrollView` content offscreen).
@available(macOS 14.0, iOS 17.0, *)
struct ExpandedCandidateRows: View {
    let context: CandidateAreaContext
    let availableWidth: CGFloat
    let rowHeight: CGFloat
    /// The adaptive list rules empty rows below its candidates up to this many.
    var minimumRows = 0
    @Environment(\.candidateSkinToken) private var skin
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @State private var tableCache = CandidateLayoutCacheBox(CandidateExpandedFlow.IncrementalCache())

    init(
        context: CandidateAreaContext,
        availableWidth: CGFloat,
        rowHeight: CGFloat,
        minimumRows: Int = 0
    ) {
        self.context = context
        self.availableWidth = availableWidth
        self.rowHeight = rowHeight
        self.minimumRows = minimumRows
    }

    private var bar: CandidateBarDefinition { context.bar }

    var body: some View {
        let entries = context.expandedEntrySlice
        Group {
            if bar.expanded.isAdaptive {
                adaptiveContent(entries: entries, availableWidth: availableWidth, rowHeight: rowHeight)
            } else {
                fixedContent(entries: entries, rowHeight: rowHeight)
            }
        }
    }

    /// Tail read-only loading sentinel: at the end of the content; LazyVStack ensures onAppear fires only when scrolled near it;
    /// identity = composition identity + frontier, so on failure the frontier is unchanged, the sentinel id is stable and it does not retrigger without bound.
    @ViewBuilder
    private func tailSentinel(hasEntries: Bool) -> some View {
        if context.hasMoreEntries, hasEntries {
            Color.clear.frame(height: 1)
                .task(
                    id: CandidateSentinelIdentity(
                        generation: context.browser.generation,
                        frontier: context.entryFrontier,
                        kind: .expandedTail)
                ) {
                    guard !Task.isCancelled,
                        (context.visibleEntries != nil || !context.browser.hasIncompletePage)
                    else { return }
                    context.actions.perform(.loadMore)
                }
        }
    }

    // MARK: Fixed columns (explicit user list / grid config; behavior unchanged)

    /// Grid mode uses a uniform column width (long words wrap instead of jumping to their own row); list mode has one per row and may wrap.
    private func fixedRows(for entries: ArraySlice<BrowserCandidate>) -> [[BrowserCandidate]] {
        let columns = bar.expandedEffectiveColumns
        if bar.expanded.mode == .list || columns <= 1 {
            return entries.map { [$0] }
        }
        var result: [[BrowserCandidate]] = []
        var current: [BrowserCandidate] = []
        for entry in entries {
            current.append(entry)
            if current.count == columns {
                result.append(current)
                current = []
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    @ViewBuilder
    private func fixedContent(entries: ArraySlice<BrowserCandidate>, rowHeight: CGFloat) -> some View {
        let rows = fixedRows(for: entries)
        let prefetch = prefetchRow(entryCount: entries.count, rowCounts: rows.map(\.count))
        LazyVStack(spacing: bar.expandedRowSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                LazyScrollItem {
                    fixedRow(row, rowHeight: rowHeight)
                }
                .modifier(CandidatePrefetch(context: context, isTrigger: index == prefetch, kind: .expandedTail))
            }
            tailSentinel(hasEntries: !entries.isEmpty)
        }
    }

    /// The row holding the entry that starts the next read.
    private func prefetchRow(entryCount: Int, rowCounts: [Int]) -> Int? {
        guard let target = context.prefetchIndex(entryCount: entryCount) else { return nil }
        var seen = 0
        for (index, count) in rowCounts.enumerated() {
            seen += count
            if target < seen { return index }
        }
        return nil
    }

    @ViewBuilder
    private func fixedRow(_ row: [BrowserCandidate], rowHeight: CGFloat) -> some View {
        let columns = bar.expanded.mode == .list ? 1 : bar.expandedEffectiveColumns
        let reservesComment = Self.reservesCommentLine(row)
        // Cells share one structure per row (see `reservesCommentLine`), so top
        // alignment keeps one text line without baseline offsets inflating the row.
        HStack(alignment: .top, spacing: bar.expandedColumnSpacing) {
            ForEach(row) { entry in
                cell(entry, minimumHeight: rowHeight, reservesCommentLine: reservesComment)
            }
            // Pad the last row with empty columns to keep two equal-width columns aligned (long words do not change the grid).
            if row.count < columns {
                ForEach(0..<(columns - row.count), id: \.self) { _ in
                    Color.clear.frame(maxWidth: .infinity)
                }
            }
        }
    }

    // MARK: Adaptive (default; flows by actual text width)

    @ViewBuilder
    private func adaptiveContent(
        entries: ArraySlice<BrowserCandidate>,
        availableWidth: CGFloat,
        rowHeight: CGFloat
    ) -> some View {
        let columnGap = CGFloat(bar.expandedColumnSpacing)
        let rowGap = CGFloat(bar.expandedRowSpacing)
        let cacheKey = CandidateExpandedFlow.IncrementalCache.Key(
            generation: context.browser.generation,
            expandedSkips: context.expandedSkips,
            availableWidth: availableWidth,
            typography: context.typography,
            cellPaddingX: bar.collapsed.cellPaddingX,
            gap: columnGap,
            showsComments: context.showsComments,
            isFiltered: context.visibleEntries != nil,
            filteredLeadingEntryID: context.visibleEntries?.first?.id)
        let rows = tableCache.value.rows(entries: entries, key: cacheKey)
        let prefetch = prefetchRow(entryCount: entries.count, rowCounts: rows.map(\.entries.count))
        // With nothing listed there is nothing to part: no empty ruled rows.
        let items = CandidateExpandedFlow.gridRows(rows, minimumRows: rows.isEmpty ? 0 : minimumRows)
        // Cells and rows keep the appearance's expanded spacing; hairlines run down the middle of it.
        LazyVStack(spacing: rowGap) {
            ForEach(items, id: \.id) { item in
                LazyScrollItem {
                    if let row = item.row {
                        adaptiveRow(row, rowHeight: rowHeight, gap: columnGap)
                    } else {
                        Color.clear.frame(height: rowHeight).accessibilityHidden(true)
                    }
                }
                // A rule above every row: the first parts the list from the strip above it, the
                // others sit in the middle of the row gap.
                .overlay(alignment: .top) {
                    divider(horizontal: true).offset(y: item.id == 0 ? 0 : -rowGap / 2)
                }
                .modifier(CandidatePrefetch(context: context, isTrigger: item.id == prefetch, kind: .expandedTail))
            }
            tailSentinel(hasEntries: !entries.isEmpty)
        }
    }

    /// One row of the list: every cell as wide as its columns in `CandidateExpandedFlow.table`, its
    /// word and comment centred, a hairline between neighbours.
    private func adaptiveRow(_ row: CandidateExpandedFlow.Row, rowHeight: CGFloat, gap: CGFloat) -> some View {
        let reservesComment = Self.reservesCommentLine(row.entries)
        return HStack(alignment: .top, spacing: gap) {
            ForEach(row.entries.indices, id: \.self) { index in
                cell(
                    row.entries[index], minimumHeight: rowHeight, reservesCommentLine: reservesComment,
                    alignment: .center
                )
                .frame(width: row.widths[index])
                .overlay(alignment: .trailing) {
                    if index < row.entries.count - 1 { divider(horizontal: false).offset(x: gap / 2) }
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// The faint rules of the list: between rows across the whole width, between candidates
    /// short of the row's top and bottom.
    private func divider(horizontal: Bool) -> some View {
        let color = skin.secondaryColor.opacity(0.2)
        let hairline = 1 / max(1, displayScale)
        return Group {
            if horizontal {
                color.frame(height: hairline)
            } else {
                color.frame(width: hairline).padding(.vertical, 12)
            }
        }
        .allowsHitTesting(false)
    }

    /// When any cell in a row carries a real comment/reading, the other cells keep a same-height **blank** comment slot:
    /// every cell's content block has the same height and is vertically centered, so candidate text sits on one line,
    /// press pills align top and bottom, and baseline misalignment does not inflate the row height. The blank slot holds no text and never invents a reading.
    static func reservesCommentLine(_ entries: [BrowserCandidate]) -> Bool {
        entries.contains { !$0.comment.isEmpty }
    }

    // MARK: Cells

    @ViewBuilder
    private func cell(
        _ entry: BrowserCandidate, minimumHeight: CGFloat = 44,
        reservesCommentLine: Bool = false, alignment: Alignment = .leading
    ) -> some View {
        let highlighted = context.isHighlighted(entry)
        let actions = context.actions
        let selection = context.selectAction(entry)
        Button {
            actions.perform(selection)
        } label: {
            VStack(alignment: alignment == .center ? .center : .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let badge = entry.selectionBadge {
                        Text(badge)
                            .font(skin.font(context.typography.secondarySize))
                            .foregroundStyle(skin.secondaryColor)
                            .lineLimit(1)
                    }
                    if !context.inputLanguage.needsLanguageTag {
                        Text(entry.text)
                            .font(skin.font(context.typography.candidateSize))
                            .lineLimit(nil)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        CandidateLanguageText(
                            text: entry.text, language: context.inputLanguage,
                            fontSize: context.typography.candidateSize,
                            fontFamily: skin.fontFamily, fontWeight: skin.fontWeight,
                            color: skin.candidateColor, lineLimit: nil, truncation: .tail
                        )
                        .modifier(
                            CandidateLanguageTextBaseline(
                                fontSize: context.typography.candidateSize,
                                fontFamily: skin.fontFamily, fontWeight: skin.fontWeight))
                    }
                }
                if !entry.comment.isEmpty {
                    Text(entry.comment)
                        .font(skin.font(context.typography.secondarySize))
                        .foregroundStyle(skin.secondaryColor)
                        .fixedSize(horizontal: false, vertical: true)
                } else if reservesCommentLine {
                    // One blank line box in the comment font; nothing is drawn or announced.
                    Text(verbatim: " ")
                        .font(skin.font(context.typography.secondarySize))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(skin.candidateColor)
            .padding(.horizontal, bar.collapsed.cellPaddingX)
            .padding(.vertical, 6)
            .frame(minWidth: 44, minHeight: minimumHeight, alignment: alignment)
            .frame(maxWidth: .infinity, alignment: alignment)
            .overlay(alignment: .leading) {
                if highlighted {
                    Capsule().fill(
                        skin.candidateColor.opacity(
                            CandidateTouchMetrics.indicatorOpacity(increasedContrast: contrast == .increased))
                    )
                    .frame(width: 2, height: 18)
                    .padding(.leading, 1)
                }
            }
            .contentShape(Rectangle())
        }
        // Same inset backing as the collapsed strip: each cell shows its own
        // boundary on touch-down while the glyphs stay native and opaque.
        .buttonStyle(
            CandidateTapStyle(
                tint: skin.candidateColor,
                prepareAction: { actions.prepare(selection) })
        )
        .candidateAccessibility(entry, highlighted: highlighted)
    }
}

private func candidateAccessibilityValue(_ entry: BrowserCandidate) -> String {
    var parts: [String] = []
    if let key = entry.selectKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
        parts.append(
            String(
                format: String(localized: "candidate.accessibility.selectKey", bundle: .module), key))
    }
    if !entry.comment.isEmpty { parts.append(entry.comment) }
    return InterfacePunctuation.clauses(parts)
}

extension CandidateRendererDescriptor {
    /// Minimal fallback renderer: real candidate text only (used when the registry is empty).
    public static let plainText = CandidateRendererDescriptor(
        id: "plain-text",
        makeCollapsed: { context in
            AnyView(Text(context.state.candidates.map(\.text).joined(separator: " ")))
        },
        makeExpanded: { context in
            AnyView(Text(context.state.candidates.map(\.text).joined(separator: " ")))
        }
    )
}

/// How many candidates the collapsed strip shows whole at its start: expanded, the list below
/// the strip starts after them.
public struct CandidateStripFirstRowKey: PreferenceKey {
    public static let defaultValue = 0
    public static func reduce(value: inout Int, nextValue: () -> Int) { value = max(value, nextValue()) }
}
