import Foundation
import LayoutKit

/// One-handed keyboard choice: which side the key content hugs, if any.
public enum KeyboardOneHandMode: String, CaseIterable, Sendable {
    case off
    /// Content hugs the left edge; the restore gutter sits on the right.
    case left
    /// Content hugs the right edge; the restore gutter sits on the left.
    case right

    /// Unknown or missing stored values resolve to off.
    public static func resolve(_ storedValue: String?) -> Self {
        storedValue.flatMap(Self.init(rawValue:)) ?? .off
    }
}

/// The narrowed layout: only the laid-out width shrinks, with no scale transform.
public struct KeyboardOneHandPlan: Equatable, Sendable {
    /// false = lay out exactly as before, full width.
    public let active: Bool
    /// Actual content width when active (full panel width when not).
    public let contentWidth: Double
    /// Actual blank gutter width when active (0 when not).
    public let gutterWidth: Double
    /// Whether the blank gutter sits on the left (right-handed mode) or the right (left-handed mode).
    public let gutterOnLeft: Bool

    public static func inactive(panelWidth: Double) -> Self {
        Self(active: false, contentWidth: panelWidth, gutterWidth: 0, gutterOnLeft: false)
    }
}

/// Decides when one-handed narrowing applies and the widths it produces.
///
/// Only narrow, tall phone surfaces offer one-handed narrowing. Device idiom alone
/// cannot distinguish a folded phone from its expanded or multitasking surface.
public enum KeyboardOneHandLayoutPolicy {
    /// The narrowed keyboard's width the user can pick, in percent of the panel width, and its step.
    public static let widthPercentRange = 60...90
    public static let widthPercentStep = 1
    public static let defaultWidthPercent = 85

    /// Out-of-range values snap into the offered choices.
    public static func clampedWidthPercent(_ value: Int) -> Int {
        min(max(value, widthPercentRange.lowerBound), widthPercentRange.upperBound)
    }
    /// Lower bound of the narrowed content so the full 60%..90% range works on standard iPhones
    /// (60% of 375 pt = 225 pt) while keeping alphabetic keys tappable.
    public static let minimumContentWidth: Double = 225
    /// The gutter carries the restore control, which needs a 44pt target.
    public static let minimumGutterWidth: Double = 44
    /// Standard iPhone portrait widths start here.
    public static let minimumPanelWidth: Double = 375

    public static func isAvailable(
        panelWidth: Double, isPhone: Bool, compactHeight: Bool, regularWidth: Bool
    ) -> Bool {
        isPhone && !compactHeight && !regularWidth && fitsPhoneWidth(panelWidth)
    }

    /// `isAvailable` is the caller's `isAvailable(...)` result for the same surface.
    /// `widthPercent` is the user's keyboard width in percent of the panel (`clampedWidthPercent`).
    public static func plan(
        mode: KeyboardOneHandMode,
        panelWidth: Double,
        isAvailable: Bool,
        widthPercent: Int = defaultWidthPercent
    ) -> KeyboardOneHandPlan {
        // The width is checked again because a resize can land before the availability facts update.
        guard mode != .off, isAvailable, fitsPhoneWidth(panelWidth) else { return .inactive(panelWidth: panelWidth) }
        let ratio = Double(clampedWidthPercent(widthPercent)) / 100
        // A wide choice still leaves the gutter its control's room instead of switching the mode off.
        let content = min(
            max(minimumContentWidth, (panelWidth * ratio).rounded(.down)), panelWidth - minimumGutterWidth)
        let gutter = panelWidth - content
        guard gutter >= minimumGutterWidth else { return .inactive(panelWidth: panelWidth) }
        return KeyboardOneHandPlan(
            active: true,
            contentWidth: content,
            gutterWidth: gutter,
            gutterOnLeft: mode == .right)
    }

    /// Narrowing stays within phone-sized surfaces, even before size classes update.
    private static func fitsPhoneWidth(_ width: Double) -> Bool {
        width >= minimumPanelWidth && width <= KeyboardSurfaceWidth.phoneMaximum
    }
}
