/// Whose slide it is on a held key that both moves the cursor and offers options: along the key it
/// moves the cursor, a rise towards the popup chooses. Back at the key the finger may do either again.
public struct CursorHold: Equatable, Sendable {
    /// The finger rose from the key to choose an option.
    public private(set) var isChoosing = false

    public init() {}

    /// `dx` and `rise` are the finger's travel since it touched the key. True once the slide is the cursor's.
    public mutating func slidesCursor(dx: Double, rise: Double) -> Bool {
        let start = KeyboardCursorDragPolicy.startDistance
        if isChoosing {
            isChoosing = rise >= KeyFlick.returnDistance
        } else if rise >= start, rise > abs(dx) {
            isChoosing = true
        }
        return !isChoosing && abs(dx) >= start
    }
}
