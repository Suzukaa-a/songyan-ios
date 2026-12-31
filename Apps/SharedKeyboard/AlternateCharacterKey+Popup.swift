import CandidateKit
import Combine
import KeyboardCore
import LayoutKit
import SwiftUI

extension AlternateCharacterKey.CharacterButton {
    /// An ordinary character key (not the keyboard switcher, not a
    /// preference-writing quick-symbol slot): its popup opens with a visible
    /// default alternate already selected.
    private var opensOnDefaultAlternate: Bool { !layoutPicker && !requiresExplicitAlternateSelection }

    /// Alone in the list, dictation needs no choosing: the same hold already speaks.
    var holdsOnlyDictation: Bool { alternates.count == 1 && alternates[0].action == .dictation && !holdsCursor }

    /// One option replaces the key's preview bubble, except over a space bar, whose bubble would be as wide.
    private var opensAsBubble: Bool { opensOnDefaultAlternate && alternates.count == 1 && cap?.action != .space }

    /// The hold delay elapsed. An ordinary key counts as held only once its
    /// popup has actually opened (`showAlternates` sets `didHold`): if the
    /// popup cannot open, the press stays a tap, so releasing on the key still
    /// types it instead of being silently dropped. The keyboard switcher and
    /// the quick-symbol slots keep swallowing that release — typing their
    /// primary action after a long press is never what was meant, and nothing
    /// here can reach their preference writes.
    func holdDelayElapsed() {
        holdTimer = nil
        if !layoutPicker, holdsOnlyDictation {
            _ = beginDictation(held: true)
            return
        }
        if holdsCursor, alternates.isEmpty {
            beginCursor()
            return
        }
        if !opensOnDefaultAlternate { didHold = true }
        showAlternates()
    }

    /// Hands this touch to the toolbar's microphone. False leaves the key an ordinary press, so while
    /// a composition is open a long press still types the key itself.
    func beginDictation(held: Bool) -> Bool {
        guard let voiceKey else { return false }
        switch voiceKey.press(at: lastLocation, held: held) {
        case .refused: return false
        case .held:
            keyPreview?.hide(for: self, immediately: true)
            keyPreview = nil
            KeyRollover.release(self)
            dictating = true
            didHold = true
            return true
        case .handsFree:
            cancelPress()
            consumed = true
            return true
        }
    }

    /// The popup release uses the one pure policy
    /// (`AlternateDragPicker.releaseResolution`): only a highlighted, fully
    /// visible option commits; a deliberate horizontal slide-out, a
    /// deliberate drop away below the opening point (the cancel an edge key
    /// can reach), or a highlight scrolled out of view, commits nothing. An ordinary key's
    /// popup opens on its default alternate, so a stationary hold commits
    /// that alternate. The keyboard switcher keeps its own preselected
    /// default, and the quick-symbol slots commit (write a setting) only
    /// after an explicit selection; neither ever types its primary action.
    func popupReleaseSelection(at point: CGPoint, in popup: UIScrollView) -> KeyCap? {
        guard let window, let geometry = liveDragGeometry(in: popup) else { return nil }
        let resolution = AlternateDragPicker.releaseResolution(
            highlighted: highlightedAlternate,
            point: popup.convert(point, from: window),
            geometry: geometry,
            drop: dragDrop(at: point))
        guard case .alternate(let index) = resolution else { return nil }
        guard cellAlternates.indices.contains(index) else { return nil }
        return alternates[cellAlternates[index]]
    }

    /// The blind-drag grid clipped to what the popup shows right now. A
    /// scroll view's bounds are its viewport in content coordinates and move
    /// with the edge auto-scroll, so a row scrolled out of view (or a cell
    /// clipped by the popup frame) is neither highlighted nor committed.
    private func liveDragGeometry(in popup: UIScrollView) -> AlternateDragPicker.Geometry? {
        dragGeometry?.withViewport(popup.bounds)
    }

    /// Screen-space downward travel of a window point since the popup
    /// opened: what `AlternateDragPicker` measures the drop-away cancel on.
    func dragDrop(at point: CGPoint) -> Double {
        Double(point.y - dragOriginInWindow.y)
    }

    /// The keyboard is hiding or this key became another key under the finger:
    /// the rest of the touch (a slide-off, a lift on the key) types nothing.
    @objc func abandonPress() {
        cancelPress()
        consumed = isTracking
    }

    @objc func cancelPress() {
        if dictating {
            dictating = false
            voiceKey?.remote.cancel()
        }
        takeBackLetter()
        resetFlickVisual()
        holdTimer?.invalidate()
        holdTimer = nil
        closePopup()
        movingCursor = false
        cursorHold = CursorHold()
        fadeLabels(false)
        // A released key keeps its callout for a moment, like the system keyboard;
        // the next press takes the callout over at once.
        keyPreview?.hide(for: self, immediately: false)
        keyPreview = nil
        didHold = false
        didSwipeUp = false
        slidOff = false
        exitedUpward = false
        exitedDownward = false
        flickDirection = nil
        resetLetterSwipe()
        KeyRollover.release(self)
        isHighlighted = false
    }

    func closePopup() {
        scrollTimer?.invalidate()
        scrollTimer = nil
        if let tap = popupTapRecognizer {
            popup?.removeGestureRecognizer(tap)
            popupTapRecognizer = nil
        }
        popupBackdrop?.removeFromSuperview()
        popupBackdrop = nil
        layoutPickerPinned = false
        (popupHost as? KeyCalloutView)?.removeFromSuperview()
        popup?.removeFromSuperview()
        popup = nil
        popupLabels = []
        layoutCheckmarks = [:]
        cellAlternates = []
        popupHost = nil
        highlightedAlternate = nil
        openingAlternate = nil
        explicitSelection = ExplicitAlternateSelection()
        dragGeometry = nil
        motionGuard = nil
        dragAnchor = nil
    }

    private func showAlternates() {
        guard isHighlighted, window != nil, let host = popupSurface, host.window == window,
            !alternates.isEmpty
        else { return }
        holdTimer = nil
        resetFlickVisual()
        let keyFrame = convert(bounds, to: host)
        let safe = host.bounds.insetBy(dx: 6, dy: 6)
        guard safe.width >= 48, safe.height >= 48 else { return }
        takeBackLetter()
        // Keep the fifth choice (four keyboards plus tools) visible above the
        // language key on a standard-height keyboard. Larger lists still scroll;
        // each option retains its 44-point touch target.
        let singleBubble = opensAsBubble ? keyPreviewFrame(in: host) : nil
        let rowHeight: CGFloat = singleBubble?.height ?? (layoutPicker ? 44 : 46)
        let font = appearance.uiFont(
            singleBubble != nil
                ? max(appearance.keyTextSize + 8, 28)
                : (layoutPicker ? appearance.controlTextSize : min(20, appearance.skin.typography.keySize)))
        // Content width: measured from the longest entry's text + checkmark/insets, clamped within the available screen bounds;
        // not a fixed full width, and layout names are not force-truncated.
        let textWidth = alternates.reduce(CGFloat(0)) { longest, alternate in
            max(longest, (alternate.menuText as NSString).size(withAttributes: [.font: font]).width)
        }
        let cellWidth: CGFloat
        let columns: Int
        if let singleBubble {
            columns = 1
            cellWidth = singleBubble.width
        } else if layoutPicker {
            columns = 1
            cellWidth = min(max(textWidth + 56, 150), safe.width)
        } else {
            let cell = max(44, min(72, textWidth + 20))
            columns = max(1, min(alternates.count, Int((safe.width + 4) / (cell + 4))))
            cellWidth = cell
        }
        let width = CGFloat(columns) * cellWidth + CGFloat(max(0, columns - 1)) * 4
        let rows = (alternates.count + columns - 1) / columns
        let contentHeight = CGFloat(rows) * rowHeight
        // About 5 rows visible, the rest scrolls; prefers expanding upward so the height does not take over the whole keyboard.
        let maxVisible = layoutPicker ? 5 : max(rows, 1)
        // A popup never shows a half row; a list taller than its room shrinks to whole rows that
        // scroll. An ordinary popup prefers the room above the key (at least two rows); the menu
        // may cover a few points of the held key (the drag maps by position, not by hit).
        let above = keyFrame.minY - safe.minY - 6
        let room = layoutPicker ? safe.height : min(max(above, rowHeight * 2), safe.height)
        let fitting = max(1, (room / rowHeight).rounded(.down))
        let height = min(contentHeight, CGFloat(maxVisible) * rowHeight, fitting * rowHeight)
        // An ordinary popup grows from the key toward the screen centre, so its
        // first option sits right above the finger: left-half keys open to the
        // right, right-half keys mirror and open to the left.
        // A space bar is much wider than its popup, which opens above the finger instead.
        let isSpace = cap?.action == .space && !layoutPicker
        let mirrored = !layoutPicker && !isSpace && keyFrame.midX > host.bounds.midX
        let preferredX =
            layoutPicker
            ? keyFrame.midX - width / 2
            : (isSpace
                ? host.convert(lastLocation, from: window).x - cellWidth / 2
                : (mirrored ? keyFrame.maxX - width : keyFrame.minX))
        let x = min(max(preferredX, safe.minX), max(safe.minX, safe.maxX - width))
        cellAlternates = (0..<alternates.count).map { cell in
            let row = cell / columns, column = cell % columns
            let inRow = min(columns, alternates.count - row * columns)
            return row * columns + (mirrored ? inRow - 1 - column : column)
        }
        // Lifted like the letter preview it expands from, so the finger leaves the options visible.
        let lift = layoutPicker ? 6 : max(6, KeyCalloutGeometry.lift(keyHeight: keyFrame.height, spare: above - height))
        let y = max(safe.minY, min(keyFrame.minY - height - lift, safe.maxY - height))
        let scroll = UIScrollView(frame: singleBubble ?? CGRect(x: x, y: y, width: width, height: height))
        // Blind-drag grid in the popup's content space. Rows are packed edge
        // to edge (label y = row * rowHeight), columns 4pt apart — exactly the
        // label frames built below.
        let grid = AlternateDragPicker.Geometry(
            optionCount: alternates.count, columns: columns,
            cellWidth: Double(cellWidth),
            cellHeight: Double(rowHeight),
            spacing: 4, rowSpacing: 0)
        // An ordinary key opens on a deterministic default that is actually on
        // screen (the first fully visible alternate — the key-face hint). A
        // popup that could show none is not an opened popup: the press stays a
        // tap rather than a hold that can commit nothing.
        // The default is the first alternate (in alternate order) whose cell is
        // fully visible — the rightmost cell for a mirrored popup.
        let visibleGrid = grid.withViewport(scroll.bounds)
        let openingDefault =
            opensOnDefaultAlternate
            ? (0..<alternates.count).lazy
                .compactMap { alternate in self.cellAlternates.firstIndex(of: alternate) }
                .first { visibleGrid.isVisible(index: $0) }
            : nil
        if opensOnDefaultAlternate, openingDefault == nil { return }
        scroll.contentSize = CGSize(width: width, height: contentHeight)
        scroll.backgroundColor = layoutPicker ? appearance.uiColor("key") : .clear
        scroll.layer.cornerRadius =
            layoutPicker
            ? max(12, appearance.keyCornerRadius)
            : max(10, appearance.keyCornerRadius)
        scroll.layer.cornerCurve = .continuous
        scroll.layer.borderWidth = layoutPicker ? appearance.skin.keycap.borderWidth : 0
        scroll.layer.borderColor = appearance.uiColor("border").cgColor
        scroll.isUserInteractionEnabled = false
        scroll.accessibilityElementsHidden = true  // VoiceOver uses ordered custom actions.
        if layoutPicker, let currentRow = defaultLayoutAlternate {
            let offsetY = AlternateDragPicker.initialScrollOffset(
                row: currentRow, rowHeight: Double(rowHeight),
                contentHeight: Double(contentHeight), viewportHeight: Double(height))
            scroll.contentOffset = CGPoint(x: 0, y: CGFloat(offsetY))
        }
        // iOS 26 blurs scroll edges by default. The popup is clamped inside the
        // shorter 26-key panel, so the list scrolls and the top option was blurred.
        if #available(iOS 26.0, *) {
            scroll.topEdgeEffect.isHidden = true
            scroll.bottomEdgeEffect.isHidden = true
        }
        for (index, alternateIndex) in cellAlternates.enumerated() {
            let alternate = alternates[alternateIndex]
            let label = UILabel()
            if layoutPicker {
                // Leading/trailing insets come from the paragraph style; the
                // highlight fills the full inset row (iOS menu geometry).
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = 12
                style.headIndent = 12
                style.tailIndent = alternate.marksCurrent ? -34 : -12
                style.lineBreakMode = .byTruncatingTail
                let text = NSMutableAttributedString(
                    string: alternate.title,
                    attributes: [.paragraphStyle: style])
                if let package = alternate.menuPackageName {
                    // The package name trails the keyboard name, quieter, so two packages' same-named
                    // keyboards can be told apart.
                    text.append(
                        NSAttributedString(
                            string: "  " + package,
                            attributes: [
                                .paragraphStyle: style, .foregroundColor: UIColor.secondaryLabel,
                                .font: font.withSize(max(11, font.pointSize - 3)),
                            ]))
                }
                label.attributedText = text
            } else {
                label.text = alternate.title
            }
            if layoutPicker, alternate.marksCurrent {
                // A real checkmark glyph on the trailing edge, not " ✓" glued to the name.
                let check = UIImageView(
                    image: UIImage(
                        systemName: "checkmark",
                        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
                check.tintColor = appearance.uiAccentForeground
                check.contentMode = .center
                check.frame = CGRect(x: cellWidth - 8 - 30, y: 0, width: 26, height: rowHeight)
                label.addSubview(check)
                layoutCheckmarks[index] = check
            }
            label.textAlignment = layoutPicker ? .left : .center
            label.font = font
            label.adjustsFontSizeToFitWidth = singleBubble != nil
            label.minimumScaleFactor = 0.6
            label.numberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.layer.cornerRadius = 7
            label.clipsToBounds = true
            let column = index % columns
            let row = index / columns
            label.frame =
                layoutPicker
                ? CGRect(x: 4, y: CGFloat(row) * rowHeight, width: cellWidth - 8, height: rowHeight)
                : CGRect(
                    x: CGFloat(column) * (cellWidth + 4), y: CGFloat(row) * rowHeight,
                    width: cellWidth, height: rowHeight)
            scroll.addSubview(label)
            popupLabels.append(label)
        }
        if layoutPicker {
            host.addSubview(scroll)
            popupHost = host
        } else {
            let callout = KeyCalloutView(frame: host.bounds)
            callout.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(callout)
            callout.show(
                "", bubble: scroll.frame, key: convert(appearance.visualRect(in: bounds), to: host),
                keyRadius: appearance.keyCornerRadius,
                fill: appearance.uiColor("key"), textColor: appearance.text(on: "key"),
                border: appearance.uiColor("border"), borderWidth: appearance.skin.keycap.borderWidth,
                font: font, for: self, expandingFrom: keyPreview)
            callout.containAlternates(scroll, replacing: singleBubble != nil ? keyPreview : nil)
            popupHost = callout
        }
        keyPreview?.hide(for: self, immediately: true)
        keyPreview = nil
        popupHostSize = host.bounds.size
        popup = scroll
        // Blind drag baseline: the origin and the grid in the popup's content
        // space. The origin is the long-press point (the finger is on the key,
        // usually *below* the popup), so horizontal distance from it — not a
        // cell hit — addresses the columns.
        dragOrigin = scroll.convert(lastLocation, from: window)
        dragOriginInWindow = lastLocation
        dragGeometry = grid
        // The popup is really open: from here the release belongs to it.
        didHold = true
        if let openingDefault {
            // Selected and painted before the finger moves (the
            // `updateSelection` below keeps it through the dead zone), so a
            // stationary release commits exactly what is highlighted.
            highlightedAlternate = openingDefault
            openingAlternate = openingDefault
            dragAnchor = openingDefault
            motionGuard = AlternateDragPicker.MotionGuard(origin: dragOrigin)
        }
        explicitSelection.begin(
            x: Double(lastLocation.x), y: Double(lastLocation.y),
            overlappingItem: popupItem(at: lastLocation))
        if holdsCursor, cursorComesFirst { fadeLabels(true) }
        scroll.flashScrollIndicators()
        // Scrolls once per frame by the time elapsed, so the list glides instead of stepping.
        // Leaving the window cancels the press, which invalidates the link; a link that outlives
        // its key stops itself (the proxy holds the key weakly).
        let link = CADisplayLink(target: PopupScrollTicker(key: self), selector: #selector(PopupScrollTicker.tick(_:)))
        scrollTimer = link
        link.add(to: .main, forMode: .common)
        updateSelection(at: lastLocation)
    }

    /// Letter callout for 26-key caps, drawn as one shape with the keycap like the
    /// system keyboard. It lives in the same panel-local clipped overlay as
    /// alternate popups, so the top row is clamped inside the keyboard instead of
    /// changing panel height.
    var showsCallout: Bool { showsKeyPreview && cap?.title.count == 1 }

    func showKeyPreviewIfNeeded() {
        guard showsCallout, let cap else { return }
        presentKeyPreview(text: cap.title)
    }

    /// Draws the callout over the key; also used by the flick transition for keys without one.
    func presentKeyPreview(text: String) {
        guard let host = popupSurface, host.window == window else { return }
        let safe = host.bounds.insetBy(dx: 4, dy: 4)
        guard safe.width >= 44, safe.height >= 44 else { return }
        let keyRect = convert(appearance.visualRect(in: bounds), to: host)
        let callout = KeyCalloutView.shared(in: host)
        callout.show(
            text, bubble: keyPreviewFrame(in: host), key: keyRect,
            keyRadius: appearance.keyCornerRadius,
            fill: appearance.uiColor("key"), textColor: appearance.text(on: "key"),
            border: appearance.uiColor("border"), borderWidth: appearance.skin.keycap.borderWidth,
            font: appearance.uiFont(max(appearance.keyTextSize + 8, 28)), for: self)
        keyPreview = callout
    }

    private func keyPreviewFrame(in host: UIView) -> CGRect {
        KeyCalloutGeometry.bubbleFrame(
            key: convert(appearance.visualRect(in: bounds), to: host),
            safe: host.bounds.insetBy(dx: 4, dy: 4))
    }

    func advancePopupScroll(elapsed: CFTimeInterval) {
        guard let popup, let window, let host = popupHost else {
            cancelPress()
            return
        }
        guard host.bounds.size == popupHostSize else {
            cancelPress()
            return
        }
        // A popup covering an unmoved finger must not scroll underneath it
        // and manufacture a setting selection. The language-switcher menu also
        // opens above a finger resting on the bottom row; keep it still until
        // the finger deliberately moves out of the hold dead zone.
        guard !requiresExplicitAlternateSelection || explicitSelection.hasDepartedInitialRegion else { return }
        if layoutPicker, hypot(lastLocation.x - layoutHoldOrigin.x, lastLocation.y - layoutHoldOrigin.y) <= 14 {
            return
        }
        let point = popup.convert(lastLocation, from: window)
        // Nor may it scroll an ordinary key's opening default out of view
        // (a scrolled-out option can never commit) under an unmoved finger.
        if opensOnDefaultAlternate,
            AlternateDragPicker.isWithinDeadZone(origin: dragOrigin, point: point)
        {
            return
        }
        if holdsCursor, !cursorHold.isChoosing { return }
        // Past the top or bottom the list keeps moving; beside it nothing scrolls.
        guard point.x >= popup.bounds.minX, point.x <= popup.bounds.maxX else {
            updateSelection(at: lastLocation)
            return
        }
        let speed = AlternateDragPicker.edgeScrollSpeed(
            y: Double(point.y), minY: Double(popup.bounds.minY), height: Double(popup.bounds.height))
        guard speed != 0 else { return }
        let limit = max(0, popup.contentSize.height - popup.bounds.height)
        let step = CGFloat(speed * min(elapsed, 1.0 / 30))
        popup.contentOffset.y = min(limit, max(0, popup.contentOffset.y + step))
        updateSelection(at: lastLocation)
    }

    /// Keeps the language-switcher popup open after a stationary hold-and-release so users with
    /// many keyboards can scroll freely and tap any entry, or tap outside to dismiss.
    func pinLayoutPicker() {
        guard layoutPicker, let popup, let host = popupHost else {
            cancelPress()
            return
        }
        scrollTimer?.invalidate()
        scrollTimer = nil
        isHighlighted = false
        KeyRollover.release(self)
        layoutPickerPinned = true

        let backdrop = UIControl(frame: host.bounds)
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.backgroundColor = .clear
        backdrop.addTarget(self, action: #selector(dismissPinnedLayoutPicker), for: .touchDown)
        host.insertSubview(backdrop, belowSubview: popup)
        popupBackdrop = backdrop

        popup.isUserInteractionEnabled = true
        popup.alwaysBounceVertical = popup.contentSize.height > popup.bounds.height
        popup.showsVerticalScrollIndicator = popup.contentSize.height > popup.bounds.height
        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePinnedLayoutTap(_:)))
        popup.addGestureRecognizer(tap)
        popupTapRecognizer = tap
        popup.flashScrollIndicators()
    }

    @objc private func dismissPinnedLayoutPicker() {
        cancelPress()
    }

    @objc private func handlePinnedLayoutTap(_ recognizer: UITapGestureRecognizer) {
        guard layoutPickerPinned, let popup else { return }
        let local = recognizer.location(in: popup)
        guard let index = popupLabels.firstIndex(where: { $0.frame.contains(local) }),
            cellAlternates.indices.contains(index)
        else { return }
        let picked = alternates[cellAlternates[index]]
        KeyboardFeedbackService.shared.selectionChanged()
        cancelPress()
        onSelect?(picked)
    }

    private func popupItem(at point: CGPoint) -> Int? {
        guard let popup, let window else { return nil }
        let local = popup.convert(point, from: window)
        return popup.bounds.contains(local) ? popupLabels.firstIndex(where: { $0.frame.contains(local) }) : nil
    }

    /// The language key's hold menu opens on the *current* keyboard, like the
    /// system globe menu: a long press released in place changes nothing.
    /// (Preselecting the next keyboard made an accidental hold switch layouts.)
    /// Switching or opening Keyboard Settings always takes a deliberate slide.
    private var defaultLayoutAlternate: Int? {
        guard layoutPicker, !alternates.isEmpty else { return nil }
        return alternates.firstIndex {
            $0.id.hasPrefix("user-keyboard:")
                && $0.marksCurrent
        }
    }

    /// Blind-drag selection. The finger does not have to land on a cell: the
    /// column follows the horizontal distance from the long-press origin
    /// (`AlternateDragPicker`, dead-zoned + hysteretic), the row follows the
    /// clamped vertical position (so drifting above/below the popup keeps the
    /// option), and a deliberate horizontal overshoot still cancels. The
    /// explicit-selection gate for preference-writing pickers is unchanged and
    /// still applied last, so nothing commits below its threshold. An
    /// ordinary key's popup opens on its default alternate (`showAlternates`):
    /// a stationary finger keeps it, and `motionGuard` stops it from jumping
    /// against the finger's motion.
    ///
    /// `emitHighlight` is false on release: the commit path already emits its
    /// own feedback, so the last mapping must not add a second tick.
    func updateSelection(at point: CGPoint, emitHighlight: Bool = true) {
        let mapped: Int?
        if holdsCursor, !cursorHold.isChoosing {
            // The finger is still on the key: its slide would be the cursor's, not a pick.
            mapped = cursorComesFirst ? nil : openingAlternate
        } else if let popup, let window, let geometry = liveDragGeometry(in: popup) {
            let local = popup.convert(point, from: window)
            let proposed = AlternateDragPicker.selection(
                origin: dragOrigin, point: local,
                geometry: geometry, current: highlightedAlternate,
                drop: dragDrop(at: point), anchor: dragAnchor)
            if var motion = motionGuard {
                mapped = motion.resolve(
                    proposed: proposed, current: highlightedAlternate,
                    point: local, geometry: geometry)
                motionGuard = motion
            } else {
                mapped = proposed
            }
        } else {
            mapped = popupItem(at: point)
        }
        let chosen =
            requiresExplicitAlternateSelection
            ? explicitSelection.selection(x: Double(point.x), y: Double(point.y), hitItem: mapped)
            : mapped
        // The popup sits above the held key. Its appearance must immediately
        // highlight a real default even if UIKit relayouts the key by a few
        // points while the finger is stationary. A small natural tremor still
        // counts as holding; a deliberate slide selects another row or cancels.
        let travel = hypot(point.x - layoutHoldOrigin.x, point.y - layoutHoldOrigin.y)
        let index =
            layoutPicker && travel <= 14
            ? defaultLayoutAlternate : chosen
        if emitHighlight, index != highlightedAlternate, index != nil, !layoutPicker {
            // Crossing into a different option while picking an alternate:
            // the same selection haptic the rest of the keyboard uses, without
            // the key click of a commit. The layout menu keeps its existing
            // "highlight only, feedback on commit" behaviour.
            KeyboardFeedbackService.shared.alternateHighlightMoved()
        }
        highlightedAlternate = index
        if !layoutPicker, let callout = popupHost as? KeyCalloutView {
            callout.setDropProgress(CGFloat(AlternateDragPicker.dropProgress(dragDrop(at: point))))
        }
        for (offset, view) in popupLabels.enumerated() {
            if layoutPicker {
                // Menu-style highlight: a solid accent fill with white text,
                // no outline (the outline read as a focus ring, not a choice).
                let isHighlighted = offset == index
                view.backgroundColor = isHighlighted ? appearance.uiAccentForeground : .clear
                view.textColor = isHighlighted ? .white : appearance.text(on: "key")
                layoutCheckmarks[offset]?.tintColor = isHighlighted ? .white : appearance.uiAccentForeground
                view.layer.borderWidth = 0
                continue
            }
            if opensAsBubble {
                view.backgroundColor = .clear
                view.textColor = appearance.text(on: "key")
                view.alpha = offset == index ? 1 : 0.45
                view.layer.borderWidth = 0
                continue
            }
            let role = offset == index ? "selected" : "key"
            view.backgroundColor = appearance.uiColor(role)
            view.textColor = appearance.text(on: role)
            view.layer.borderWidth = offset == index ? 2 : 0
            view.layer.borderColor = appearance.text(on: role).cgColor
        }
    }
}

extension KeyCap {
    /// The package name of a keyboard-menu item that belongs to another package (carried in `subtitle`).
    var otherPackageName: String? {
        id.hasPrefix(OtherPackageKeyboard.capIDPrefix) ? subtitle : nil
    }

    /// The keyboard menu's checkmark: a subtitle on the current package's own items marks the running keyboard.
    var marksCurrent: Bool {
        subtitle != nil && !id.hasPrefix(OtherPackageKeyboard.capIDPrefix)
    }

    /// The package name the menu draws: left out when the keyboard's name already carries it.
    var menuPackageName: String? {
        otherPackageName.flatMap { title.contains($0) ? nil : $0 }
    }

    /// The text the keyboard menu draws for the item, used to size the menu.
    var menuText: String { menuPackageName.map { title + "  " + $0 } ?? title }
}

/// The display link's target: holds the key weakly, so a link that outlives its key stops itself.
@MainActor
private final class PopupScrollTicker: NSObject {
    weak var key: AlternateCharacterKey.CharacterButton?

    init(key: AlternateCharacterKey.CharacterButton) { self.key = key }

    @objc func tick(_ link: CADisplayLink) {
        guard let key else {
            link.invalidate()
            return
        }
        key.advancePopupScroll(elapsed: link.targetTimestamp - link.timestamp)
    }
}
