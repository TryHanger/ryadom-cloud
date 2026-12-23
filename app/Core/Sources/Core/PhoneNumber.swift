import Foundation

/// A number while it is being typed: always starts with "+", groups appear by themselves.
public struct PhoneNumber: Equatable, Sendable {
    /// Only digits, with the country code.
    public private(set) var digits: String

    /// What to show in an empty field: "+7 " in Kazakhstan and Russia, "+" where the code is not known.
    public static func start(region: String) -> String {
        guard let code = codes.first(where: { $0.regions.contains(region) })?.code else { return "+" }
        return "+\(code) "
    }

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

    /// Flag of the country, nil while it is not clear.
    public var flag: String? {
        guard let c = Self.country(digits) else { return nil }
        var region = c.regions[0]
        if c.code == "7" {
            guard digits.count > 1 else { return nil }
            region = digits.hasPrefix("76") || digits.hasPrefix("77") ? "KZ" : "RU"
        }
        if c.code == "1" { return nil } // several countries share it
        return String(String.UnicodeScalarView(region.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }))
    }

    private struct Country { var code: String, regions: [String], length = 15, groups = [3, 3, 9] }

    private static func country(_ d: String) -> Country? { codes.first { d.hasPrefix($0.code) } }

    /// The markets of the app first; any other number works too, only without a flag.
    private static let codes: [Country] = [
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
