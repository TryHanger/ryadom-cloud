import Foundation

/// A circle around the last known place. iOS wakes the closed app when the phone leaves it: "significant" moves alone start at about 500 metres,
/// and a walk around the block stayed unseen until the app was opened.
public struct Fence: Equatable, Sendable {
    public let lat: Double, lon: Double, radius: Double

    public init(lat: Double, lon: Double, radius: Double) {
        self.lat = lat
        self.lon = lon
        self.radius = radius
    }

    /// The circle to watch after a new point; nil: keep the old one.
    public static func around(_ p: Point, instead old: Fence?) -> Fence? {
        // a rough point may be outside its own circle
        guard p.accuracy >= 0, !p.approximate, p.accuracy <= 200 else { return nil }
        let new = Fence(lat: p.lat, lon: p.lon, radius: max(100, p.accuracy * 1.5))
        guard let old else { return new }
        // while the app is open points come every second: do not set the circle again for each step
        let moved = p.distance(to: Point(lat: old.lat, lon: old.lon, accuracy: 0, capturedAt: p.capturedAt))
        return moved > 30 ? new : nil
    }
}
