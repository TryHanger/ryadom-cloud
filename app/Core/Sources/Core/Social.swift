import Foundation

/// What the Invite button should do. The server checks the same again; this only avoids a useless request.
public enum InviteDecision: Equatable, Sendable {
    case allowed
    case showPaywall
    /// An unused code exists and takes the last place.
    case codePending
    case tooManyFriends

    public static func make(used: Int, pending: Int, friends: Int, premium: Bool, settings: Settings) -> InviteDecision {
        let left = (premium ? settings.premiumInvites : settings.freeInvites) - used
        if left <= 0 { return premium ? .tooManyFriends : .showPaywall }
        if friends >= settings.maxFriends { return .tooManyFriends }
        return pending >= left ? .codePending : .allowed
    }
}

/// Invite code such as 7K2M9QXD. One word: people did not know whether to type the dash. Old codes with a dash are read too.
/// The alphabet matches the server: no 0, 1, I, L, O.
public struct InviteCode: Equatable, Sendable {
    public let text: String

    static let alphabet = Set("23456789ABCDEFGHJKMNPQRSTUVWXYZ")

    public init?(_ input: String) {
        let c = Self.clean(input)
        guard c.count == 8, c.allSatisfy(Self.alphabet.contains) else { return nil }
        text = c
    }

    /// The code inside a whole pasted message.
    public static func find(in text: String) -> InviteCode? {
        // capitals only, or an ordinary word of eight letters would pass for a code
        text.matches(of: /\b[A-Z0-9]{4}-?[A-Z0-9]{4}\b/).lazy.compactMap { InviteCode(String($0.output)) }.last
    }

    /// For the text field: capitals appear by themselves.
    public static func format(_ input: String) -> String {
        String(clean(input).prefix(8))
    }

    private static func clean(_ s: String) -> String {
        s.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

/// Whether friends can see me, for the badge above the map and the switch in a friend's card.
public enum Visibility: Equatable, Sendable {
    case visible
    case turnedOff
    case noPermission

    public static func mine(sharing: Bool, permission: Bool) -> Visibility {
        if !permission { return .noPermission }
        return sharing ? .visible : .turnedOff
    }

    public func seen(by friend: Friend) -> Bool { self == .visible && friend.iShare }
}
