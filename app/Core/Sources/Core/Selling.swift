import Foundation

/// `GET /v1/paywall`: everything the purchase screen shows. Prices, texts and rules are edited on the admin page.
public struct Shop: Codable, Equatable, Sendable {
    public struct Plan: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        /// Charged now, in hundredths.
        public var price: Int
        /// Week: every following week.
        public var then: Int?
        /// Lifetime: the price after the timer.
        public var instead: Int?
        public var save: Int
        public var limited: Bool
        enum CodingKeys: String, CodingKey { case id, price, then, instead, limited, save = "save_percent" }
    }
    public struct Feature: Codable, Equatable, Identifiable, Sendable {
        public var key: String
        public var title: String
        public var soon: Bool
        public var listed: Bool
        public var id: String { key }
    }
    public struct Screen: Codable, Equatable, Sendable {
        public var trigger: String
        public var feature: String
        public var title: String
        public var text: String
    }
    public struct Rules: Codable, Equatable, Sendable {
        public var pauseHours: Double
        public var refusals: Int
        public var longPauseDays: Double
        public var days: [Int]
        enum CodingKeys: String, CodingKey { case refusals, days, pauseHours = "pause_hours", longPauseDays = "long_pause_days" }
    }

    public var currency: String
    public var plans: [Plan]
    public var defaultPlan: String
    public var features: [Feature]
    public var screens: [Screen]
    public var rules: Rules
    public var expired: Bool
    public var offerEndsAt: Date?
    enum CodingKeys: String, CodingKey { case currency, plans, features, screens, rules, expired, defaultPlan = "default_plan", offerEndsAt = "offer_ends_at" }

    /// The screen for this moment. "onboarding_love" may be turned off, then it is the ordinary "onboarding"; "settings" is the common one.
    public func screen(_ trigger: String) -> Screen? {
        [trigger, trigger.hasPrefix("onboarding") ? "onboarding" : "settings", "settings"].lazy.compactMap { t in screens.first { $0.trigger == t } }.first
    }

    /// What this screen is about goes first.
    public func list(for s: Screen?) -> [Feature] {
        features.filter { $0.key == s?.feature } + features.filter { $0.listed && $0.key != s?.feature }
    }

    /// What a plan costs in a month, to the nearest cent, or to the nearest whole when the sum is large.
    public static func monthly(_ year: Int) -> Int {
        let month = (year + 6) / 12
        return month < 10000 ? month : (month + 50) / 100 * 100
    }

    public func has(_ key: String) -> Bool { features.contains { $0.key == key } }
}

/// When the purchase screen may open by itself. Remembered on the phone.
struct Offers: Codable, Equatable, Sendable {
    var person: String
    var lastSeen: Date?
    /// Automatic screens closed without buying, in a row.
    var refusals = 0
    /// One-time moments that have already been used.
    var used: Set<String> = []
    var activeDays = 0
    var lastDay: Date?
    /// The highest day of activity already used.
    var usedDay = 0

    mutating func opened(now: Date, calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: now)
        if day != lastDay { lastDay = day; activeDays += 1 }
    }

    /// nil: do not disturb now.
    func next(now: Date, premium: Bool, friends: Bool, shop: Shop) -> String? {
        if premium { return nil }
        if let lastSeen {
            let pause = refusals >= shop.rules.refusals ? shop.rules.longPauseDays * 86400 : shop.rules.pauseHours * 3600
            if now < lastSeen.addingTimeInterval(pause) { return nil }
        }
        let on = Set(shop.screens.map(\.trigger))
        if shop.expired, on.contains("expired"), !used.contains("expired") { return "expired" }
        if friends, on.contains("first_friend"), !used.contains("first_friend") { return "first_friend" }
        if on.contains("onboarding"), !used.contains("onboarding"), !used.contains("first_friend") { return "onboarding" }
        // only people with a friend already know what they would pay for
        if friends, on.contains("regular"), shop.rules.days.contains(where: { $0 > usedDay && $0 <= activeDays }) { return "regular" }
        return nil
    }

    mutating func shown(_ trigger: String, auto: Bool, now: Date, limit: Int) {
        lastSeen = now
        guard auto else { return }
        if refusals >= limit { refusals = 0 } // the long pause is over
        if trigger == "regular" { usedDay = activeDays } else { used.insert(trigger.hasPrefix("onboarding") ? "onboarding" : trigger) }
    }

    mutating func closed(auto: Bool, now: Date) {
        lastSeen = now
        if auto { refusals += 1 }
    }

    /// The next time a subscription ends is a new occasion.
    mutating func bought() { refusals = 0; used.remove("expired") }
}

/// Steps for the funnel, waiting to be sent. No coordinates, names or codes: the server refuses anything else.
struct Diary: Codable, Sendable {
    struct Event: Codable, Equatable, Sendable { var name: String, at: Date, trigger = "", plan = "" }
    var install: String
    var once: Set<String> = []
    var waiting: [Event] = []
    var lastOpen: Date?

    mutating func add(_ e: Event) {
        // steps of the way are counted once per person, screens and purchases every time
        if !["app_open", "paywall_view", "paywall_close", "paywall_buy", "purchased"].contains(e.name), !once.insert(e.name).inserted { return }
        if e.name == "app_open" {
            if let lastOpen, e.at.timeIntervalSince(lastOpen) < 1800 { return }
            lastOpen = e.at
        }
        waiting.append(e)
        if waiting.count > 100 { waiting.removeFirst() }
    }
}

/// Where a friend has been during the last 24 hours.
public struct PathPoint: Codable, Equatable, Sendable {
    public var lat: Double
    public var lon: Double
    public var at: Date
    public init(lat: Double, lon: Double, at: Date) { self.lat = lat; self.lon = lon; self.at = at }
}

/// How the person was moving from one moment to another.
public struct Move: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case walk, bike, car }
    public var from: Date
    public var to: Date
    public var kind: Kind
    public init(from: Date, to: Date, kind: Kind) { self.from = from; self.to = to; self.kind = kind }
}

/// One line of the friend's day.
public struct Leg: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case stay, way, gap }
    public var kind: Kind
    public var from: Date
    /// nil: still there.
    public var to: Date?
    public var lat: Double
    public var lon: Double
    public var metres: Double
    public var move: Move.Kind?
    /// Places in the list of points.
    public var first: Int
    public var last: Int
    /// The way along the streets, pairs of latitude and longitude. Missing where the server is not sure.
    public var road: [[Double]]?
}

public struct DayPath: Codable, Equatable, Sendable {
    public var points: [PathPoint]
    public var day: [Leg]

    /// The line of a leg. It starts and ends at the marks of the stays, not some metres away from them.
    public func line(_ i: Int) -> [PathPoint] {
        let leg = day[i]
        guard leg.kind != .stay else { return [PathPoint(lat: leg.lat, lon: leg.lon, at: leg.from)] }
        guard leg.first >= 0, leg.first <= leg.last, leg.last < points.count else { return [] }
        if let road = leg.road, road.count > 1, road.allSatisfy({ $0.count == 2 }) {
            var line = road.map { PathPoint(lat: $0[0], lon: $0[1], at: leg.from) }
            // from the street to the door
            if i > 0, day[i - 1].kind == .stay { line.insert(PathPoint(lat: day[i - 1].lat, lon: day[i - 1].lon, at: leg.from), at: 0) }
            if i + 1 < day.count, day[i + 1].kind == .stay { line.append(PathPoint(lat: day[i + 1].lat, lon: day[i + 1].lon, at: leg.from)) }
            return line
        }
        var line = Array(points[leg.first...leg.last])
        if i > 0, day[i - 1].kind == .stay { line[0].lat = day[i - 1].lat; line[0].lon = day[i - 1].lon }
        if i + 1 < day.count, day[i + 1].kind == .stay { line[line.count - 1].lat = day[i + 1].lat; line[line.count - 1].lon = day[i + 1].lon }
        return line
    }
}

public enum PathResult: Equatable, Sendable { case path(DayPath), paywall }
