import Foundation

/// A small stop at the default width. Leaving it takes a little more travel
/// than entering it, so a resting finger does not keep firing the haptic.
struct SidebarWidthDetent {
    private var previous: CGFloat
    private var held: Bool
    /// Where it stops: the default width, or (Yap) the narrowest the
    /// column's head still holds its sidebar door at, so the stop comes
    /// just before the door folds away, not just after.
    private let stop: CGFloat

    init(width: CGFloat, stop: CGFloat = Metrics.side) {
        previous = width
        self.stop = stop
        held = width == stop
    }

    mutating func update(wanted: CGFloat, maximum: CGFloat) -> (width: CGFloat, aligned: Bool) {
        defer { previous = wanted }
        let clamped = min(maximum, max(Metrics.sideMin, wanted))
        guard maximum >= stop else {
            held = false
            return (clamped, false)
        }

        let distance = abs(wanted - stop)
        if held {
            held = distance <= 8
            return (held ? stop : clamped, false)
        }

        let crossed = (previous < stop && wanted >= stop)
            || (previous > stop && wanted <= stop)
        held = distance <= 4
        // Fast drags can cross the stop between events. Still tick once,
        // without pulling the sidebar back against the pointer's movement.
        return (held ? stop : clamped, held || crossed)
    }
}
