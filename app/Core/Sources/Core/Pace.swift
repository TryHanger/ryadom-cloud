import Foundation

/// Is the person on the way or in one place? On the way the phone measures precisely, in one place it saves the battery.
public struct Pace: Equatable, Sendable {
    /// So long without a real move means the person has stopped.
    public static let rest: TimeInterval = 180
    public private(set) var moving = true
    private var place: Point?
    private var since: Date

    public init(now: Date) { since = now }

    /// True if the person has just moved away. A shift smaller than the error of the measurement is not a move.
    @discardableResult public mutating func saw(_ p: Point, now: Date) -> Bool {
        guard p.accuracy >= 0 else { return false }
        guard let old = place else { place = p; return false }
        guard p.distance(to: old) >= max(40, p.accuracy, old.accuracy) else {
            if p.accuracy < old.accuracy { place = p }
            return false
        }
        place = p
        since = now
        moving = true
        return true
    }

    /// Call when `rest` has passed; true if the person has been in one place all this time.
    public mutating func settled(now: Date) -> Bool {
        if now.timeIntervalSince(since) >= Self.rest { moving = false }
        return !moving
    }
}
