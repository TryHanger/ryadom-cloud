import Foundation

/// Decides whether a new point is worth sending: movement is, standing still is not (ADR-005).
public struct SendingRules: Equatable, Sendable {
    /// A move shorter than this is noise.
    public var minMove: Double = 25
    /// While the app is open and the person moves, not more often than this.
    public var minInterval: TimeInterval = 5
    /// Worse than this the point is useless, unless the person chose approximate location.
    public var maxAccuracy: Double = 200

    /// Friends see when the place was last confirmed. While the app is on screen they should see "now", and that is said for three minutes.
    public var confirmOnScreen: TimeInterval = 120
    /// In the background, as often as the server keeps a point of a stay.
    public var confirm: TimeInterval = 600

    public init() {}

    public func shouldSend(_ new: Point, after last: Point?, staleAfter: TimeInterval, onScreen: Bool = false) -> Bool {
        guard new.accuracy >= 0 else { return false } // Core Location marks invalid points this way
        guard let last else { return true } // any first point is better than none
        let age = new.capturedAt.timeIntervalSince(last.capturedAt)
        guard age > 0 else { return false }
        if new.approximate != last.approximate { return true }
        // someone sitting at home must not look lost
        if age >= min(staleAfter / 2, onScreen ? confirmOnScreen : confirm) { return true }
        if !new.approximate && new.accuracy > maxAccuracy { return false }
        // the first point was a rough guess, now the place is known
        if !new.approximate && last.accuracy > maxAccuracy { return true }
        // friends see the battery too: a big change is news even without moving
        if age >= 60, new.charging != last.charging || abs((new.battery ?? 0) - (last.battery ?? 0)) >= 5 { return true }
        // the move must be larger than the error of the measurement
        return age >= minInterval && moved(new, from: last)
    }

    private func moved(_ new: Point, from last: Point) -> Bool { new.distance(to: last) >= max(minMove, new.accuracy) }

    /// A person who stands still stays in the same place on the map: satellites shake it by some metres.
    func settled(_ new: Point, after last: Point?) -> Point {
        guard let last, new.approximate == last.approximate, new.accuracy >= last.accuracy, !moved(new, from: last) else { return new }
        var p = new
        (p.lat, p.lon, p.accuracy) = (last.lat, last.lon, last.accuracy)
        return p
    }
}

/// A point of the way that has not reached the server yet.
public struct LatePoint: Codable, Equatable, Sendable {
    public var lat: Double
    public var lon: Double
    public var accuracy: Double
    public var at: Date
    /// iPhone's own guess about a stay, not a measurement.
    public var visit: Bool
}

/// Keeps what still has to reach the server: the latest point for the map, where a newer one replaces the older one,
/// and every point of the way for the friend's path.
public struct Outbox: Equatable, Sendable {
    /// Worse points would draw the line through houses. The server has the same limit.
    static let lineAccuracy = 65.0
    static let day: TimeInterval = 86400
    static let maxLate = 5000, batch = 200

    /// Only what was not delivered; empty while the network works.
    public private(set) var late: [LatePoint] = []
    private var sendingLate = false
    public private(set) var waiting: Point?
    public private(set) var lastSent: Point?
    public private(set) var sharing: Bool
    private var inFlight: Point?
    private var failures = 0
    private var retryAt = Date.distantPast
    private let rules: SendingRules

    public init(sharing: Bool, late: [LatePoint] = [], rules: SendingRules = .init()) {
        self.sharing = sharing
        self.late = late
        self.rules = rules
    }

    /// Nothing is collected while sharing is off.
    public mutating func add(_ new: Point, staleAfter: TimeInterval, onScreen: Bool = false) {
        guard sharing else { return }
        if let newest = waiting ?? inFlight, newest.capturedAt >= new.capturedAt { return }
        let last = waiting ?? inFlight ?? lastSent
        if rules.shouldSend(new, after: last, staleAfter: staleAfter, onScreen: onScreen) {
            let p = rules.settled(new, after: last)
            waiting = p
            if !p.approximate { keep(LatePoint(lat: p.lat, lon: p.lon, accuracy: p.accuracy, at: p.capturedAt, visit: false)) }
        }
    }

    /// iPhone noticed that the person came somewhere or left.
    public mutating func visited(_ p: Point) {
        guard sharing, !p.approximate else { return }
        keep(LatePoint(lat: p.lat, lon: p.lon, accuracy: p.accuracy, at: p.capturedAt, visit: true))
    }

    private mutating func keep(_ p: LatePoint) {
        guard p.accuracy >= 0, p.accuracy <= Self.lineAccuracy else { return }
        late.append(p)
        if late.count > Self.maxLate { late.removeFirst(late.count - Self.maxLate) }
    }

    /// The part of the way to send now, after the latest point: friends need that one first.
    public mutating func nextLate(now: Date) -> [LatePoint]? {
        guard sharing, inFlight == nil, waiting == nil, !sendingLate, now >= retryAt else { return nil }
        late.removeAll { now.timeIntervalSince($0.at) > Self.day }
        guard !late.isEmpty else { return nil }
        sendingLate = true
        return Array(late.prefix(Self.batch))
    }

    public mutating func deliveredLate(_ sent: [LatePoint]) {
        guard sendingLate else { return }
        sendingLate = false
        late.removeAll { sent.contains($0) }
    }

    public mutating func failedLate(now: Date) {
        guard sendingLate else { return }
        sendingLate = false
        pause(now)
    }

    /// The point to send now. One request at a time, so an old point cannot arrive after a new one.
    public mutating func next(now: Date) -> Point? {
        guard sharing, inFlight == nil, now >= retryAt, let p = waiting else { return nil }
        waiting = nil
        inFlight = p
        return p
    }

    public mutating func delivered(_ p: Point) {
        guard inFlight == p else { return }
        inFlight = nil
        lastSent = p
        late.removeAll { !$0.visit && $0.at == p.capturedAt }
        failures = 0
        retryAt = .distantPast
    }

    /// No network or a server error: 2, 4, 8 … 300 seconds between attempts.
    public mutating func failed(_ p: Point, now: Date) {
        guard inFlight == p else { return }
        inFlight = nil
        if waiting == nil { waiting = p }
        pause(now)
    }

    private mutating func pause(_ now: Date) {
        failures += 1
        retryAt = now.addingTimeInterval(min(300, pow(2, Double(min(failures, 9)))))
    }

    /// Seconds until the next attempt.
    public func wait(now: Date) -> Double { max(0, retryAt.timeIntervalSince(now)) }

    /// The network is back: do not wait for the pause to end.
    public mutating func networkReturned() { retryAt = .distantPast }

    /// The switch, or the server's `sharing_off`. Turning off forgets every point at once.
    public mutating func setSharing(_ on: Bool) {
        guard on != sharing else { return }
        self = Outbox(sharing: on, rules: rules)
    }
}
