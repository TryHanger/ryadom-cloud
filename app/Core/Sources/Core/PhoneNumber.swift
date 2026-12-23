import Foundation

/// A number while it is being typed: always starts with "+", groups appear by themselves.
public struct PhoneNumber: Equatable, Sendable {
    /// Only digits, with the country code.
    public private(set) var digits: String

    /// `region` helps with numbers written the local way: 8 701… or 701….
    public init(_ text: String, region: String = "") {
        let plus = text.contains("+")
        // "+7 +7 701…": a whole number pasted after the code that was already there
        var d = String((plus ? text.split(separator: "+").last.map(String.init) ?? "" : text).filter { $0.isASCII && $0.isNumber })
        if d.hasPrefix("00") { d.removeFirst(2) }
        else if d.hasPrefix("87") || d.hasPrefix("89") { d = "7" + d.dropFirst() } // no country has these codes
        else if !plus, d.count == 11, d.hasPrefix("8") { d = "7" + d.dropFirst() }
        else if !plus, d.count == 10, let home = Self.codes.first(where: { $0.regions.contains(region) }), home.length == 11 { d = home.code + d }
        digits = String(d.prefix(Self.country(d)?.length ?? 15))
    }

    /// "+7 701 111 22 33"
    public var text: String {
        guard let c = Self.country(digits) else { return "+" + digits }
        var out = "+" + c.code, rest = digits.dropFirst(c.code.count)
        for (i, n) in c.groups.enumerated() where !rest.isEmpty {
            let last = i == c.groups.count - 1
            out += " " + (last ? rest : rest.prefix(n))
            rest = last ? "" : rest.dropFirst(n)
        }
        return out
    }

    public var isComplete: Bool {
        guard let c = Self.country(digits) else { return digits.count >= 10 }
        return c.length < 15 ? digits.count == c.length : digits.count >= 10
    }

    /// Only when the number itself says it: Kazakhstan and Russia share a code.
    var region: String? {
        guard Self.country(digits)?.code == "7" else { return nil }
        return digits.hasPrefix("76") || digits.hasPrefix("77") ? "KZ" : digits.count > 1 ? "RU" : nil
    }

    /// Flag of the country, nil while it is not clear.
    public var flag: String? {
        guard let c = Self.country(digits) else { return nil }
        var region = c.regions[0]
        if c.code == "7" {
            guard let known = self.region else { return nil }
            region = known
        }
        if c.code == "1" { return nil } // several countries share it
        return PhoneCountry.flag(region)
    }

    struct Country { var code: String, regions: [String], length = 15, groups = [3, 3, 9] }

    static func country(_ d: String) -> Country? { codes.first { d.hasPrefix($0.code) } }

    /// The markets of the app first; any other number works too, only without a flag.
    static let codes: [Country] = [
        .init(code: "7", regions: ["KZ", "RU"], length: 11, groups: [3, 3, 2, 2]),
        .init(code: "1", regions: ["US", "CA"], length: 11, groups: [3, 3, 4]),
        .init(code: "375", regions: ["BY"], length: 12, groups: [2, 3, 2, 2]),
        .init(code: "380", regions: ["UA"], length: 12, groups: [2, 3, 2, 2]),
        .init(code: "998", regions: ["UZ"], length: 12, groups: [2, 3, 2, 2]),
        .init(code: "996", regions: ["KG"], length: 12, groups: [3, 3, 3]),
        .init(code: "992", regions: ["TJ"], length: 12, groups: [2, 3, 2, 2]),
        .init(code: "993", regions: ["TM"], length: 11, groups: [2, 2, 2, 2]),
        .init(code: "994", regions: ["AZ"], length: 12, groups: [2, 3, 2, 2]),
        .init(code: "995", regions: ["GE"], length: 12, groups: [3, 2, 2, 2]),
        .init(code: "374", regions: ["AM"], length: 11, groups: [2, 3, 3]),
        .init(code: "373", regions: ["MD"], length: 11, groups: [2, 3, 3]),
        .init(code: "90", regions: ["TR"], length: 12, groups: [3, 3, 2, 2]),
        .init(code: "971", regions: ["AE"], groups: [2, 3, 6]),
        .init(code: "44", regions: ["GB"], groups: [4, 8]),
        .init(code: "49", regions: ["DE"], groups: [3, 4, 8]),
        .init(code: "33", regions: ["FR"], length: 11, groups: [1, 2, 2, 2, 2]),
        .init(code: "34", regions: ["ES"], length: 11, groups: [3, 3, 3]),
        .init(code: "39", regions: ["IT"], groups: [3, 3, 9]),
        .init(code: "48", regions: ["PL"], length: 11, groups: [3, 3, 3]),
        .init(code: "972", regions: ["IL"], groups: [2, 3, 7]),
        .init(code: "91", regions: ["IN"], length: 12, groups: [5, 5]),
        .init(code: "86", regions: ["CN"], length: 13, groups: [3, 4, 4]),
    ]
}

/// One line of the country list next to the number.
public struct PhoneCountry: Hashable, Identifiable, Sendable {
    public var region: String
    public var code: String
    public var id: String { region }
    public var flag: String { Self.flag(region) }
    /// "000 000 00 00": how many digits are expected.
    public var example: String {
        guard let c = PhoneNumber.country(code) else { return "" }
        var left = c.length - c.code.count
        return c.groups.map { n in let k = min(n, left); left -= k; return String(repeating: "0", count: k) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func flag(_ region: String) -> String {
        String(String.UnicodeScalarView(region.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }))
    }

    /// The markets of the app go first.
    public static let all: [PhoneCountry] = {
        let first = ["KZ", "RU", "UZ", "KG", "BY", "US"]
        let list = PhoneNumber.codes.flatMap { c in c.regions.map { PhoneCountry(region: $0, code: c.code) } }
        return first.compactMap { r in list.first { $0.region == r } } + list.filter { !first.contains($0.region) }
    }()

    public static func home(region: String) -> PhoneCountry { all.first { $0.region == region } ?? all[0] }
}

/// The number as two parts: the country is chosen from the list, only the rest is typed.
public struct PhoneEntry: Equatable, Sendable {
    /// nil: a country that is not in the list, the whole number is typed with its plus.
    public private(set) var country: PhoneCountry?
    /// What the text field shows.
    public private(set) var rest = ""

    private let home: String

    public init(region: String) { home = region; country = .home(region: region) }

    /// The whole number for the server, empty while nothing is typed.
    public var number: String { country.map { rest.isEmpty ? "" : "+" + $0.code + rest.filter(\.isNumber) } ?? rest }
    public var isComplete: Bool { PhoneNumber(number).isComplete }

    public mutating func choose(_ c: PhoneCountry?) { country = c; rest = c == nil ? "+" : "" }

    /// The new text of the field. `pasted`: many characters at once, so it may be a whole number.
    public mutating func type(_ text: String, pasted: Bool = false) {
        let digits = text.filter { $0.isASCII && $0.isNumber }
        if country == nil, !text.contains("+") { type("+" + digits, pasted: pasted); return }
        if text.contains("+") || pasted && digits.count > 9 {
            let whole = PhoneNumber(text, region: country?.region ?? home)
            let found = PhoneNumber.country(whole.digits)
            if let c = found, text.contains("+") || c.code == country?.code || digits.count > room && whole.isComplete {
                if country?.code != c.code {
                    country = PhoneCountry.all.first { $0.code == c.code && $0.region == home } ?? PhoneCountry.all.first { $0.code == c.code }
                }
                if let region = whole.region, region != country?.region { country = .home(region: region) }
                set(String(whole.digits.dropFirst(c.code.count)))
                return
            }
            if text.contains("+") { country = nil; rest = whole.text; return } // not in the list, still works
        }
        set(digits)
    }

    /// How many digits fit after the country code.
    private var room: Int { country.map { c in (PhoneNumber.country(c.code)?.length ?? 15) - c.code.count } ?? 15 }

    private mutating func set(_ digits: String) {
        guard let country else { return }
        var d = digits
        if country.code == "7", d.hasPrefix("87") || d.hasPrefix("89") { d.removeFirst() } // 8 701… out of habit
        let whole = PhoneNumber("+" + country.code + d)
        if country.code == "7", let region = whole.region, region != country.region { self.country = .home(region: region) } // +7 701 is Kazakhstan, +7 900 is Russia
        rest = String(whole.text.dropFirst(country.code.count + 1)).trimmingCharacters(in: .whitespaces)
    }
}
