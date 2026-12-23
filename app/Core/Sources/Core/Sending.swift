import Foundation

/// Decides whether a new point is worth sending: movement is, standing still is not (ADR-005).
public struct SendingRules: Equatable, Sendable {
    /// A move shorter than this is noise.
    public var minMove: Double = 25
    /// While the app is open and the person moves, not more often than this.
    public var minInterval: TimeInterval = 5
    /// Worse than this the point is useless, unless the person chose approximate location.
    public var maxAccuracy: Double = 200

    public init() {}

    public func shouldSend(_ new: Point, after last: Point?, staleAfter: TimeInterval) -> Bool {
        guard new.accuracy >= 0 else { return false } // Core Location marks invalid points this way
        guard let last else { return true } // any first point is better than none
        let age = new.capturedAt.timeIntervalSince(last.capturedAt)
        guard age > 0 else { return false }
        if new.approximate != last.approximate { return true }
        // someone sitting at home must not look lost
        if age >= staleAfter / 2 { return true }
        if !new.approximate && new.accuracy > maxAccuracy { return false }
        // the first point was a rough guess, now the place is known
        if !new.approximate && last.accuracy > maxAccuracy { return true }
        // friends see the battery too: a big change is news even without moving
        if age >= 60, new.charging != last.charging || abs((new.battery ?? 0) - (last.battery ?? 0)) >= 5 { return true }
        // the move must be larger than the error of the measurement
        return age >= minInterval && new.distance(to: last) >= max(minMove, new.accuracy)
    }
}

/// Keeps the one point that still has to reach the server. No history: a newer point replaces the older one.
public struct Outbox: Equatable, Sendable {
    public private(set) var waiting: Point?
    public private(set) var lastSent: Point?
    public private(set) var sharing: Bool
    private var inFlight: Point?
    private var failures = 0
    private var retryAt = Date.distantPast
    private let rules: SendingRules

    public init(sharing: Bool, rules: SendingRules = .init()) {
        self.sharing = sharing
        self.rules = rules
    }

    /// Nothing is collected while sharing is off.
    public mutating func add(_ p: Point, staleAfter: TimeInterval) {
        guard sharing else { return }
        if let newest = waiting ?? inFlight, newest.capturedAt >= p.capturedAt { return }
        if rules.shouldSend(p, after: waiting ?? inFlight ?? lastSent, staleAfter: staleAfter) { waiting = p }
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
        failures = 0
        retryAt = .distantPast
    }

    /// No network or a server error: 2, 4, 8 … 300 seconds between attempts.
    public mutating func failed(_ p: Point, now: Date) {
        guard inFlight == p else { return }
        inFlight = nil
        if waiting == nil { waiting = p }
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
