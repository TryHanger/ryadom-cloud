import Foundation

/// One location of a person, in the server's format.
public struct Point: Codable, Hashable, Sendable {
    public var lat: Double
    public var lon: Double
    public var accuracy: Double
    public var approximate: Bool
    public var capturedAt: Date
    /// Percent. nil if the phone did not say.
    public var battery: Int?
    public var charging: Bool?

    public init(lat: Double, lon: Double, accuracy: Double, approximate: Bool = false, capturedAt: Date, battery: Int? = nil, charging: Bool? = nil) {
        self.lat = lat
        self.lon = lon
        self.accuracy = accuracy
        self.approximate = approximate
        self.capturedAt = capturedAt
        self.battery = battery
        self.charging = charging
    }

    enum CodingKeys: String, CodingKey {
        case lat, lon, accuracy, approximate, battery, charging
        case capturedAt = "captured_at"
    }

    /// Straight line in metres.
    public func distance(to other: Point) -> Double {
        let rad = Double.pi / 180
        let dLat = (other.lat - lat) * rad, dLon = (other.lon - lon) * rad
        let a = pow(sin(dLat / 2), 2) + cos(lat * rad) * cos(other.lat * rad) * pow(sin(dLon / 2), 2)
        return 2 * 6_371_000 * asin(min(1, sqrt(a)))
    }
}

/// `GET /v1/config`. Limits live on the server, so changing them needs no new build.
public struct Settings: Codable, Equatable, Sendable {
    public var freeInvites: Int
    public var premiumInvites: Int
    public var maxFriends: Int
    public var staleAfterMinutes: Int
    public var plans: [String]
    public var defaultPlan: String

    public init(freeInvites: Int, premiumInvites: Int, maxFriends: Int, staleAfterMinutes: Int, plans: [String], defaultPlan: String) {
        self.freeInvites = freeInvites
        self.premiumInvites = premiumInvites
        self.maxFriends = maxFriends
        self.staleAfterMinutes = staleAfterMinutes
        self.plans = plans
        self.defaultPlan = defaultPlan
    }

    enum CodingKeys: String, CodingKey {
        case plans
        case freeInvites = "free_invites"
        case premiumInvites = "premium_invites"
        case maxFriends = "max_friends"
        case staleAfterMinutes = "stale_after_minutes"
        case defaultPlan = "default_plan"
    }

    public var staleAfter: TimeInterval { TimeInterval(staleAfterMinutes) * 60 }
}

public struct Friend: Codable, Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable { case live, stale, noLocation }

    public var id: String
    public var name: String
    public var hasAvatar: Bool
    /// I let this friend see me.
    public var iShare: Bool
    public var location: Point?

    public init(id: String, name: String, hasAvatar: Bool = false, iShare: Bool, location: Point? = nil) {
        self.id = id
        self.name = name
        self.hasAvatar = hasAvatar
        self.iShare = iShare
        self.location = location
    }

    enum CodingKeys: String, CodingKey {
        case id, name, location
        case hasAvatar = "has_avatar"
        case iShare = "i_share"
    }

    /// Counted from the point's own time: it grows old on screen without news from the server.
    public func state(now: Date, staleAfter: TimeInterval) -> State {
        guard let location else { return .noLocation }
        return now.timeIntervalSince(location.capturedAt) > staleAfter ? .stale : .live
    }
}

/// Dates as the Go server writes them: RFC 3339, with or without fractions of a second.
public enum API {
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let date = parse(s) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad date")
        }
        return d
    }

    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return e
    }

    static func parse(_ s: String) -> Date? {
        // Go sends up to nine digits; the fraction is read separately so that any length works
        guard let dot = s.firstIndex(of: ".") else { return try? Date(s, strategy: .iso8601) }
        let digits = s[s.index(after: dot)...].prefix { $0.isNumber }
        guard let whole = try? Date(s[..<dot] + s[digits.endIndex...], strategy: .iso8601),
              let fraction = Double("0." + digits) else { return nil }
        return whole.addingTimeInterval(fraction)
    }
}
