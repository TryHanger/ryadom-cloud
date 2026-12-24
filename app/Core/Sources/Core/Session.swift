import Foundation
import Observation

public struct Profile: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var email: String?
    public var hasAvatar: Bool
    public var sharing: Bool
    public var premium: Bool
    /// nil without Premium and when it is for good.
    public var premiumUntil: Date?
    public var invitesUsed: Int
    public var invitesLimit: Int
    /// My confirmed number; nil if I signed in another way. Nobody else gets it.
    public var phone: String?
    /// Anyone with Premium who knows my number sees my point. Missing in the answer means no.
    public var phoneSearch: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, email, sharing, premium, phone
        case phoneSearch = "phone_search", premiumUntil = "premium_until"
        case hasAvatar = "has_avatar", invitesUsed = "invites_used", invitesLimit = "invites_limit"
    }
}

public struct Invite: Codable, Hashable, Sendable {
    public var id: String
    public var code: String?
    public var expiresAt: Date
    enum CodingKeys: String, CodingKey { case id, code, expiresAt = "expires_at" }
}

/// Someone else's invitation, waiting for my answer.
public struct Incoming: Hashable, Sendable, Identifiable {
    public var code: String
    public var name: String
    public var avatar: Data?
    public var id: String { code }
}

public struct Person: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
}

/// A person whose point I may see because they allowed search by their number.
public struct Found: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var location: Point

    public init(id: String, name: String, location: Point) { self.id = id; self.name = name; self.location = location }
}

public enum SearchResult: Equatable, Sendable {
    case found(Found)
    /// The server does not say whether such a person exists; if they do, they got a request.
    case requested
    case paywall
}

public struct PhoneRequest: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var userID: String
    enum CodingKeys: String, CodingKey { case id, name, userID = "user_id" }
}

/// Someone who looked at my point by number.
public struct PhoneView: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var at: Date
}

/// Something to show above the map while the app is open.
public enum Notice: Equatable, Sendable {
    case accepted(friend: String)
    case asked(friend: String)
}

public enum InviteResult: Equatable, Sendable { case code(Invite), paywall, tooManyFriends }

/// Everything the screens show, and everything they can do. No UI code here, so it is tested without a Mac.
@MainActor @Observable public final class Session {
    public enum Phase: Equatable, Sendable { case starting, signedOut, signedIn }

    public private(set) var phase = Phase.starting
    public private(set) var signingIn = false
    public private(set) var me: Profile?
    public private(set) var friends: [Friend] = []
    public private(set) var phoneRequests: [PhoneRequest] = []
    public private(set) var phoneViews: [PhoneView] = []
    /// false until the list has arrived once: an empty list is not the same as an unknown one.
    public private(set) var friendsLoaded = false
    public private(set) var avatars: [String: Data] = [:]
    public private(set) var settings = Settings(freeInvites: 1, premiumInvites: 20, maxFriends: 100, staleAfterMinutes: 180, plans: ["week", "year", "life"], defaultPlan: "year")
    public private(set) var online = true
    /// When the connection was lost: everything on the map is as of then.
    public private(set) var offlineSince: Date?
    /// The time of my last point that reached the server.
    public private(set) var sentAt: Date?
    /// Paid before signing in: the plan waits for the account.
    public private(set) var paidPlan: String?
    public private(set) var myPoint: Point?
    /// iPhone lets the app know where it is. nil until the person has been asked.
    public private(set) var permission: Bool?
    public var incoming: Incoming?
    public var notice: Notice?
    public private(set) var shop: Shop?
    /// Country of the phone and language of the app: they choose the currency and the texts.
    public var market = (region: "", lang: "en")
    /// A friend's code typed before signing in.
    public var savedCode: InviteCode?
    /// The number typed before paying and signing in. Only in memory.
    public var savedPhone: String?

    /// How the person was moving between two moments. Asked from the sensor of the phone.
    @ObservationIgnored public var moves: (@MainActor (Date, Date) async -> [Move])?
    @ObservationIgnored private var movesAt = Date.distantPast
    @ObservationIgnored private var keptAt = Date.distantPast
    @ObservationIgnored private var kept = Kept(sharing: false, late: [])
    @ObservationIgnored private let trail: any Vault
    @ObservationIgnored private let client: Client
    @ObservationIgnored private let vault: any Vault
    @ObservationIgnored private var outbox = Outbox(sharing: false)
    @ObservationIgnored private var onScreen = false
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var entering: Task<Void, Never>?
    @ObservationIgnored private var diary: Diary
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var charge: Charge?
    @ObservationIgnored private let pause: @Sendable (Double) async -> Void

    /// `install`: a random number for counting steps, new after every installation. Not an id of the phone.
    /// `trail`: a protected file for the way that waits for the network.
    public init(transport: any Transport, vault: any Vault, trail: any Vault, install: String = UUID().uuidString,
                pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        client = Client(transport: transport, vault: vault)
        self.vault = vault
        self.trail = trail
        self.pause = pause
        let id = install.lowercased(), old = vault.read("diary").flatMap { try? API.decoder().decode(Diary.self, from: $0) }
        diary = old?.install == id ? old! : Diary(install: id)
        paidPlan = vault.read("paid").map { String(decoding: $0, as: UTF8.self) }
    }

    public var visibility: Visibility { .mine(sharing: me?.sharing ?? false, permission: permission ?? false) }

    public func state(of f: Friend, now: Date = .now) -> Friend.State { f.state(now: now, staleAfter: settings.staleAfter) }

    // MARK: starting and stopping

    public func start() async {
        await enter()
        if let s: Settings = try? await client.call("GET", "/v1/config") { settings = s }
        if phase == .signedIn { try? await loadFriends(); try? await loadPhoneRequests(); await loadShop() }
    }

    /// Only what sending my point needs. iOS may wake a closed app with a point before `start` has run, so both wait for the same work.
    private func enter() async {
        if entering == nil {
            entering = Task {
                guard await client.isSignedIn else { phase = .signedOut; keep(now: true); return }
                // without a network the profile is unknown, but the way must go on being written
                if let old = trail.read("trail").flatMap({ try? API.decoder().decode(Kept.self, from: $0) }), permission != false {
                    kept = old
                    outbox = Outbox(sharing: old.sharing, late: old.late)
                }
                phase = .signedIn
                try? await loadMe()
                await hideWithoutPermission()
            }
        }
        await entering?.value
    }

    /// The live channel is open only while the app is on screen.
    public func activate() {
        onScreen = true
        guard phase == .signedIn, listener == nil else { return }
        outbox.networkReturned()
        listener = Task { [weak self] in await self?.listen() }
        Task { await flush() }
    }

    public func deactivate() {
        onScreen = false
        listener?.cancel()
        listener = nil
    }

    // MARK: signing in and out

    public func sendCode(to phone: String) async throws {
        let _: Empty = try await client.call("POST", "/v1/auth/phone/start", ["phone": phone])
    }

    public func signIn(phone: String, code: String) async throws {
        try await once { try await self.client.call("POST", "/v1/auth/phone/verify", ["phone": phone, "code": code]) }
    }

    /// Stand-in for Apple and Google. The server answers it only in test mode.
    public func signInForTest(provider: String, account: String, name: String) async throws {
        try await once { try await self.client.call("POST", "/dev/login", ["provider": provider, "account": account, "name": name]) }
    }

    /// On a slow connection people press another button. Two sign-ins at once would make two accounts.
    private func once(_ work: () async throws -> Tokens) async throws {
        guard !signingIn, phase == .signedOut else { return }
        signingIn = true
        defer { signingIn = false }
        try await signedIn(work())
    }

    private func signedIn(_ t: Tokens) async throws {
        await client.setTokens(t)
        phase = .signedIn
        try await loadMe()
        track("signed_in")
        if let paidPlan { try? await buyForTest(plan: paidPlan, trigger: "onboarding") }
        await hideWithoutPermission()
        try await loadFriends()
        await loadShop()
    }

    public func signOut() async throws {
        let _: Empty = try await guarded { try await self.client.call("POST", "/v1/auth/logout") }
        await end()
    }

    public func deleteAccount() async throws {
        let _: Empty = try await guarded { try await self.client.call("DELETE", "/v1/me") }
        await end()
    }

    private func end() async {
        deactivate()
        retry?.cancel()
        await client.setTokens(nil)
        vault.write("invite", nil)
        outbox = Outbox(sharing: false)
        keep(now: true)
        movesAt = .distantPast
        sentAt = nil
        me = nil; friends = []; phoneRequests = []; phoneViews = []; friendsLoaded = false; avatars = [:]; incoming = nil; notice = nil; savedCode = nil; savedPhone = nil; shop = nil; charge = nil
        phase = .signedOut
    }

    /// If the server closed the session for good, the app returns to the sign-in screen.
    private func guarded<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch {
            if phase == .signedIn, await !client.isSignedIn { await end() }
            throw error
        }
    }

    // MARK: my profile and visibility

    public func loadMe() async throws { try await apply(guarded { try await self.client.call("GET", "/v1/me") }) }

    private func apply(_ p: Profile) async {
        guard phase == .signedIn else { return }
        me = p
        outbox.networkReturned() // the server has just answered
        setCollecting(p.sharing && permission != false)
        if let myPoint { outbox.add(myPoint, staleAfter: settings.staleAfter, onScreen: onScreen) }
        if p.hasAvatar, avatars[p.id] == nil { avatars[p.id] = try? await client.raw("GET", "/v1/users/\(p.id)/avatar") }
        await flush()
    }

    private struct Patch: Encodable, Sendable { var name: String?, email: String?, sharing: Bool?, phone_search: Bool? }

    public func save(name: String, email: String) async throws {
        try await apply(guarded { try await self.client.call("PATCH", "/v1/me", Patch(name: name, email: email)) })
    }

    public func setSharing(_ on: Bool) async throws {
        if !on { setCollecting(false) } // stop sending before the server answers
        do {
            try await apply(guarded { try await self.client.call("PATCH", "/v1/me", Patch(sharing: on)) })
        } catch {
            setCollecting(me?.sharing ?? false)
            throw error
        }
    }

    public func setAvatar(_ jpeg: Data) async throws {
        _ = try await guarded { try await self.client.raw("PUT", "/v1/me/avatar", jpeg) }
        if let id = me?.id { avatars[id] = jpeg; me?.hasAvatar = true }
    }

    // MARK: my location

    /// Without permission the old point must not stay on friends' maps.
    public func setPermission(_ allowed: Bool) async {
        let before = permission
        permission = allowed
        track(allowed ? "location_allowed" : "location_denied")
        guard before != allowed, phase == .signedIn else { return }
        if !allowed {
            myPoint = nil
            setCollecting(false)
            await hideWithoutPermission()
        }
    }

    /// Location may have been forbidden in Settings while the app was closed.
    private func hideWithoutPermission() async {
        if permission == false, me?.sharing == true { try? await setSharing(false) }
    }

    /// What happened to a point. `waiting`: no connection, it goes later.
    public enum Outcome: String, Sendable { case sent, waiting, skipped, off }

    /// Returns when the point has left or cannot leave now, so the app may ask iOS not to put it to sleep until then.
    @discardableResult public func moved(to p: Point) async -> Outcome {
        if let old = myPoint, old.capturedAt > p.capturedAt { return .skipped }
        myPoint = p
        if phase == .starting { await enter() }
        if phase == .signedIn, me == nil { try? await loadMe() } // there was no connection at the start
        guard phase == .signedIn else { return .off }
        outbox.add(p, staleAfter: settings.staleAfter, onScreen: onScreen)
        await flush()
        if outbox.lastSent?.capturedAt == p.capturedAt { return .sent }
        if me == nil || outbox.waiting != nil { return .waiting }
        return outbox.sharing ? .skipped : .off
    }

    /// iPhone noticed that the person came somewhere or left, maybe while the app was closed.
    public func visited(_ points: [Point]) async {
        if phase == .starting { await enter() }
        guard phase == .signedIn else { return }
        for p in points { outbox.visited(p) }
        await flush()
    }

    // MARK: the way that waits for the network

    private struct Kept: Codable, Equatable, Sendable { var sharing: Bool, late: [LatePoint] }

    private func setCollecting(_ on: Bool) {
        outbox.setSharing(on)
        if on != kept.sharing { keep(now: true) }
    }

    /// At most once a minute, but what has to be forgotten is forgotten at once.
    private func keep(now: Bool = false) {
        let new = Kept(sharing: outbox.sharing, late: outbox.late)
        if !new.sharing {
            guard now || new != kept else { return }
            trail.write("trail", nil)
        } else if new != kept, now || new.late.isEmpty || Date.now.timeIntervalSince(keptAt) >= 60 {
            trail.write("trail", try? API.encoder().encode(new))
            keptAt = .now
        } else { return }
        kept = new
    }

    private struct Way: Encodable, Sendable { var sent_at = Date.now, points: [LatePoint] = [], moves: [Move] = [] }

    /// How the person was moving since the last time. The sensor is late by some minutes, so a part is told twice.
    public func tellMoves(now: Date = .now) async {
        guard let moves, phase == .signedIn, outbox.sharing else { return }
        let from = max(now.addingTimeInterval(-Outbox.day), movesAt.addingTimeInterval(-900)), before = movesAt
        movesAt = now // two at once are not needed
        let list = await moves(from, now)
        guard !list.isEmpty else { return }
        do {
            let _: Empty = try await guarded { try await self.client.call("PUT", "/v1/me/path", Way(moves: Array(list.suffix(500)))) }
        } catch { movesAt = before }
    }

    private struct Charge: Encodable, Equatable, Sendable { var battery: Int, charging: Bool }

    /// The battery changes while the person sits still, and then no point is sent. The place and its time stay as they were.
    @discardableResult public func batteryChanged(_ level: Int, charging: Bool) async -> Outcome {
        if phase == .starting { await enter() }
        guard phase == .signedIn else { return .off }
        if me == nil { try? await loadMe() }
        guard me?.sharing == true else { return me == nil ? .waiting : .off }
        let now = Charge(battery: level, charging: charging)
        guard now != charge else { return .skipped }
        do {
            let _: Empty = try await guarded { try await self.client.call("PUT", "/v1/me/battery", now) }
            charge = now
            return .sent
        } catch { return .waiting } // the next change or the next point brings it
    }

    private func flush() async {
        defer { keep() }
        var wasLate = false
        while phase == .signedIn {
            if let p = outbox.next(now: .now) {
                guard await deliver({ try await self.client.call("PUT", "/v1/me/location", p) }, then: { ok in
                    self.outbox.delivered(p)
                    guard ok else { return }
                    self.sentAt = p.capturedAt
                    self.charge = p.battery.map { Charge(battery: $0, charging: p.charging ?? false) }
                }, failed: { self.outbox.failed(p, now: .now) }) else { return }
            } else if let part = outbox.nextLate(now: .now) {
                guard await deliver({ try await self.client.call("PUT", "/v1/me/path", Way(points: part)) }, then: { _ in
                    self.outbox.deliveredLate(part)
                    wasLate = true
                }, failed: { self.outbox.failedLate(now: .now) }) else { return }
            } else { break }
        }
        if wasLate || Date.now.timeIntervalSince(movesAt) >= 300 { await tellMoves() }
    }

    /// `then(false)`: the server will never take this. Returns false when it has to wait for the network.
    private func deliver(_ work: () async throws -> Empty, then: (Bool) -> Void, failed: () -> Void) async -> Bool {
        do {
            _ = try await guarded(work)
            then(true)
        } catch let e as APIError where e.code == "sharing_off" {
            hiddenElsewhere()
        } catch let e as APIError where e.isFinal {
            then(false)
        } catch {
            failed()
            tryLater()
            return false
        }
        return true
    }

    /// Turned off on another device.
    private func hiddenElsewhere() {
        setCollecting(false)
        me?.sharing = false
    }

    private func tryLater() {
        retry?.cancel()
        let wait = outbox.wait(now: .now)
        retry = Task { [weak self, pause] in
            await pause(wait)
            if !Task.isCancelled { await self?.flush() }
        }
    }

    // MARK: friends

    /// Lists and live points go through one queue: a point that arrives while the list is loading must not be lost.
    private func inOrder(_ job: @escaping @MainActor () async -> Void) async {
        let before = tail
        let task = Task { await before?.value; await job() }
        tail = task
        await task.value
    }

    public func loadFriends(newPhotos: Bool = false) async throws {
        var failure: (any Error)?
        await inOrder { [self] in
            do { try await readFriends(newPhotos: newPhotos) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    private struct FriendList: Decodable, Sendable { var friends: [Friend]? }

    private func readFriends(newPhotos: Bool) async throws {
        let list: FriendList = try await guarded { try await self.client.call("GET", "/v1/friends") }
        guard phase == .signedIn else { return }
        friends = list.friends ?? []
        friendsLoaded = true
        for f in friends {
            if !f.hasAvatar { avatars[f.id] = nil } else if newPhotos || avatars[f.id] == nil {
                if let photo = try? await client.raw("GET", "/v1/users/\(f.id)/avatar") { avatars[f.id] = photo }
            }
        }
        let known = Set(friends.map(\.id)).union([me?.id ?? ""])
        avatars = avatars.filter { known.contains($0.key) }
    }

    public func setShare(_ on: Bool, with id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("PATCH", "/v1/friends/\(id)", ["share": on]) }
        if let i = friends.firstIndex(where: { $0.id == id }) { friends[i].iShare = on }
    }

    public func remove(_ id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("DELETE", "/v1/friends/\(id)") }
        try await afterLosing(id)
    }

    public func block(_ id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("PUT", "/v1/blocks/\(id)") }
        try await afterLosing(id)
    }

    private func afterLosing(_ id: String) async throws {
        friends.removeAll { $0.id == id }
        try? await loadMe() // a place may be free again
        try? await loadFriends()
    }

    public func ask(_ id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("POST", "/v1/friends/\(id)/ask") }
    }

    public func report(_ id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("POST", "/v1/friends/\(id)/report", ["reason": ""]) }
    }

    private struct BlockList: Decodable, Sendable { var blocks: [Person]? }

    public func blocked() async throws -> [Person] {
        let list: BlockList = try await guarded { try await self.client.call("GET", "/v1/blocks") }
        return list.blocks ?? []
    }

    public func unblock(_ id: String) async throws {
        let _: Empty = try await guarded { try await self.client.call("DELETE", "/v1/blocks/\(id)") }
    }

    // MARK: invitations

    private struct InviteList: Decodable, Sendable { var invites: [Invite]? }

    /// My code: the one already made if it still works, otherwise a new one.
    public func myInvite() async throws -> InviteResult {
        try await loadMe()
        let list: InviteList = try await guarded { try await self.client.call("GET", "/v1/invites") }
        let open = list.invites ?? []
        let saved = vault.read("invite").flatMap { try? API.decoder().decode(Invite.self, from: $0) }
        if let saved, open.contains(where: { $0.id == saved.id }) { return .code(saved) }
        // the server shows a code once; one made on another phone cannot be shown again
        for i in open { let _: Empty = try await guarded { try await self.client.call("DELETE", "/v1/invites/\(i.id)") } }
        do {
            let new: Invite = try await guarded { try await self.client.call("POST", "/v1/invites", ["share": true]) }
            vault.write("invite", try? API.encoder().encode(new))
            track("invite_shared")
            return .code(new)
        } catch let e as APIError where e.code == "premium_required" {
            return me?.premium == true ? .tooManyFriends : .paywall
        } catch let e as APIError where e.code == "too_many_friends" {
            return .tooManyFriends
        }
    }

    private struct Preview: Decodable, Sendable { var name: String, avatar: Data? }

    public func open(_ code: InviteCode) async throws {
        let p: Preview = try await guarded { try await self.client.call("POST", "/v1/invites/preview", ["code": code.text]) }
        incoming = Incoming(code: code.text, name: p.name, avatar: p.avatar)
    }

    /// Uses the code typed before signing in.
    public func openSaved() async throws {
        guard let code = savedCode else { return }
        savedCode = nil
        try await open(code)
    }

    private struct Accept: Encodable, Sendable { var code: String, share: Bool }
    private struct Accepted: Decodable, Sendable { var friend_id: String }

    /// Returns the new friend. Whether they see me is always an explicit choice.
    public func accept(_ i: Incoming, share: Bool) async throws -> String {
        let r: Accepted = try await guarded { try await self.client.call("POST", "/v1/invites/accept", Accept(code: i.code, share: share)) }
        incoming = nil
        track("friend_added")
        try? await loadFriends()
        return r.friend_id
    }

    /// Always asked anew: the friend may have hidden a moment ago.
    public func path(of id: String) async throws -> PathResult {
                do {
            return try await .path(guarded { try await self.client.call("GET", "/v1/friends/\(id)/path") })
        } catch let e as APIError where e.code == "premium_required" {
            return .paywall
        }
    }

    // MARK: subscription

    /// Also before signing in: the first screen with prices is a part of the first launch.
    public func loadShop() async {
        let before = phase
        guard before != .starting else { return }
        let new: Shop? = try? await guarded { try await self.client.call("GET", "/v1/paywall?region=\(self.market.region)&lang=\(self.market.lang)&install=\(self.diary.install)") }
        if phase == before, let new { shop = new }
    }

    private var offers: Offers {
        get {
            let id = me?.id ?? ""
            let old = vault.read("offers").flatMap { try? API.decoder().decode(Offers.self, from: $0) }
            guard var old, old.person == id || old.person.isEmpty else { return Offers(person: id) }
            old.person = id // seen before signing in: the same person
            return old
        }
        set { vault.write("offers", try? API.encoder().encode(newValue)) }
    }

    /// Whether the purchase screen may open by itself now, and which one.
    public func offer(now: Date = .now) -> String? {
        guard let shop, let me, friendsLoaded else { return nil }
        var o = offers
        o.opened(now: now)
        if o != offers { offers = o }
        return o.next(now: now, premium: me.premium, friends: !friends.isEmpty, shop: shop)
    }

    /// Someone came by a friend's invitation: first the friend, the purchase screen may come another day.
    public func postponeOffers(now: Date = .now) { offers.shown("onboarding", auto: true, now: now, limit: .max) }

    public func paywallShown(_ trigger: String, auto: Bool, now: Date = .now) {
        offers.shown(trigger, auto: auto, now: now, limit: shop?.rules.refusals ?? 3)
        track("paywall_view", trigger: trigger)
    }

    public func paywallClosed(_ trigger: String, auto: Bool, now: Date = .now) {
        offers.closed(auto: auto, now: now)
        track("paywall_close", trigger: trigger)
    }

    // MARK: counting steps

    public func track(_ name: String, trigger: String = "", plan: String = "", now: Date = .now) {
        diary.add(.init(name: name, at: now, trigger: trigger, plan: plan))
        vault.write("diary", try? API.encoder().encode(diary))
        Task { await sendDiary() }
    }

    private struct Steps: Encodable, Sendable { var install: String, events: [Diary.Event] }

    private func sendDiary() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        while !diary.waiting.isEmpty {
            let batch = diary.waiting
            do {
                let _: Empty = try await guarded { try await self.client.call("POST", "/v1/events", Steps(install: self.diary.install, events: batch)) }
            } catch let e as APIError where e.status == 400 {
                // the server will never take these
            } catch {
                if diary.waiting.count > batch.count { continue } // a step came meanwhile, maybe together with the connection
                return // with the next step
            }
            diary.waiting.removeFirst(min(batch.count, diary.waiting.count))
            vault.write("diary", try? API.encoder().encode(diary))
        }
    }

    /// Stand-in for the App Store. The server answers it only in test mode.
    public func buyForTest(plan: String, trigger: String = "") async throws {
        guard phase == .signedIn else {
            paidPlan = plan
            vault.write("paid", Data(plan.utf8))
            return
        }
        try await apply(guarded { try await self.client.call("POST", "/dev/premium", ["plan": plan]) })
        guard me?.premium == true else { return }
        paidPlan = nil
        vault.write("paid", nil)
        offers.bought()
        track("purchased", trigger: trigger, plan: plan)
    }

    // MARK: search by number

    private struct PhoneRequestList: Decodable, Sendable { var requests: [PhoneRequest]? }
    private struct PhoneViewList: Decodable, Sendable { var views: [PhoneView]? }
    private struct SearchAnswer: Decodable, Sendable { var person: Found? }

    public func loadPhoneRequests() async throws {
        let account = me?.id
        let list: PhoneRequestList = try await guarded { try await self.client.call("GET", "/v1/phone-requests") }
        guard phase == .signedIn, me?.id == account else { return }
        phoneRequests = list.requests ?? []
    }

    public func loadPhoneViews() async throws {
        let account = me?.id
        let list: PhoneViewList = try await guarded { try await self.client.call("GET", "/v1/phone-views") }
        guard phase == .signedIn, me?.id == account else { return }
        phoneViews = list.views ?? []
    }

    /// A real point if the owner allowed it, otherwise a request to them.
    public func search(phone: String) async throws -> SearchResult {
        do {
            let a: SearchAnswer = try await guarded { try await self.client.call("POST", "/v1/phone-search", ["phone": phone]) }
            return a.person.map(SearchResult.found) ?? .requested
        } catch let e as APIError where e.code == "premium_required" {
            try? await loadMe()
            return .paywall
        }
    }

    /// The number typed on the first launch, once, and only when it is paid for.
    public func takeSavedPhone() -> String? {
        guard phase == .signedIn, me?.premium == true else { return nil }
        defer { savedPhone = nil }
        return savedPhone
    }

    public func setPhoneSearch(_ on: Bool) async throws {
        try await apply(guarded { try await self.client.call("PATCH", "/v1/me", Patch(phone_search: on)) })
    }

    /// The code comes from `sendCode`.
    public func link(phone: String, code: String) async throws {
        try await apply(guarded { try await self.client.call("PUT", "/v1/me/phone", ["phone": phone, "code": code]) })
    }

    /// Blocks someone who searched for me.
    public func blockSearcher(_ id: String) async throws {
        try await block(id)
        phoneViews.removeAll { $0.id == id }
        phoneRequests.removeAll { $0.userID == id }
    }

    public func answerPhoneRequest(_ id: String, approve: Bool) async throws {
        let _: Empty = try await guarded { try await self.client.call("PATCH", "/v1/phone-requests/\(id)", ["approve": approve]) }
        try? await loadPhoneRequests()
        if approve { try? await loadFriends() }
    }

    // MARK: live channel

    private struct Event: Decodable, Sendable {
        var type: String
        var user_id: String?
        var location: Point?
    }

    private func listen() async {
        var attempt = 0.0, lost: Date?
        while !Task.isCancelled, phase == .signedIn, let stream = await client.live() {
            do {
                for try await signal in stream {
                    switch signal {
                    case .opened:
                        attempt = 0
                        online = true
                        lost = nil
                        offlineSince = nil
                        outbox.networkReturned()
                        await flush()
                        try? await loadFriends()
                        try? await loadPhoneRequests()
                    case .message(let data):
                        if let e = try? API.decoder().decode(Event.self, from: data) { await handle(e) }
                    }
                }
            } catch {}
            if Task.isCancelled { return }
            online = false
            lost = lost ?? .now
            if attempt >= 2 { offlineSince = offlineSince ?? lost } // a blink of the network is not worth a message
            await pause(min(15, 0.5 * pow(2, attempt)))
            attempt += 1
            if Task.isCancelled { return }
            try? await loadMe() // renews an expired token before the next try
        }
    }

    private func handle(_ e: Event) async {
        switch e.type {
        case "location":
            await inOrder { [self] in
                if let i = friends.firstIndex(where: { $0.id == e.user_id }) { friends[i].location = e.location }
            }
        case "friends_changed":
            try? await loadFriends(newPhotos: true)
        case "invite_accepted":
            vault.write("invite", nil)
            try? await loadMe()
            try? await loadFriends()
            if let id = e.user_id, friends.contains(where: { $0.id == id }) { notice = .accepted(friend: id); track("friend_added") }
        case "location_request":
            if let id = e.user_id, friends.contains(where: { $0.id == id }) { notice = .asked(friend: id) }
        case "phone_requests_changed":
            try? await loadPhoneRequests()
        case "phone_views_changed":
            try? await loadPhoneViews()
        case "phone_request_approved":
            try? await loadMe()
            try? await loadFriends()
            if let id = e.user_id, friends.contains(where: { $0.id == id }) { notice = .accepted(friend: id) }
        default: break
        }
    }
}
