import Foundation
import Testing
@testable import Core

final class MemoryVault: Vault, @unchecked Sendable {
    private let lock = NSLock()
    private var d: [String: Data] = [:]
    func read(_ key: String) -> Data? { lock.withLock { d[key] } }
    func write(_ key: String, _ value: Data?) { lock.withLock { d[key] = value } }
}

/// A server made of answers. "METHOD /path" -> what to say; the last answer repeats.
final class FakeServer: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [(Int, String)]] = [:]
    private var log: [Request] = []
    private var validToken = "a1"
    private var offline = false
    private var refreshStatus = 200
    private var channel: AsyncThrowingStream<Signal, any Error>.Continuation?
    private var gate: [String: CheckedContinuation<Void, Never>] = [:]
    private var gated: Set<String> = []

    init() {
        on("GET /v1/config", 200, #"{"free_invites":1,"premium_invites":20,"max_friends":100,"stale_after_minutes":180,"plans":["year"],"default_plan":"year"}"#)
        on("GET /v1/me", 200, Self.me())
        on("GET /v1/friends", 200, #"{"friends":[]}"#)
        on("POST /dev/login", 200, #"{"access_token":"a1","refresh_token":"r1","expires_in":3600,"new_user":true}"#)
        for r in ["PUT /v1/me/location", "POST /v1/auth/logout", "DELETE /v1/me"] { on(r, 204, "") }
    }
    static func me(sharing: Bool = true, premium: Bool = false) -> String {
        #"{"id":"me","name":"N","email":null,"has_avatar":false,"sharing":\#(sharing),"premium":\#(premium),"location_at":null,"invites_used":0,"invites_limit":1}"#
    }
    static func friend(_ id: String, at: String? = nil) -> String {
        let loc = at.map { #"{"lat":1,"lon":2,"accuracy":5,"approximate":false,"captured_at":"\#($0)"}"# } ?? "null"
        return #"{"id":"\#(id)","name":"F","has_avatar":false,"i_share":true,"state":"live","location":\#(loc)}"#
    }
    func on(_ route: String, _ status: Int, _ body: String) { lock.withLock { answers[route] = [(status, body)] } }
    func next(_ route: String, _ list: [(Int, String)]) { lock.withLock { answers[route] = list } }
    func expire() { lock.withLock { validToken = "a2" } }
    func refuseRefresh(_ status: Int) { lock.withLock { refreshStatus = status } }
    func setOffline(_ v: Bool) { lock.withLock { offline = v } }
    func hold(_ route: String) { lock.withLock { _ = gated.insert(route) } }
    func release(_ route: String) { lock.withLock { gated.remove(route); return gate.removeValue(forKey: route) }?.resume() }
    func isHeld(_ route: String) -> Bool { lock.withLock { gate[route] != nil } }
    func count(_ route: String) -> Int { lock.withLock { log.filter { "\($0.method) \($0.path)" == route }.count } }
    func bodies(_ route: String) -> [String] { lock.withLock { log.filter { "\($0.method) \($0.path)" == route }.map { String(decoding: $0.body ?? Data(), as: UTF8.self) } } }
    func push(_ json: String) { _ = lock.withLock { channel }?.yield(.message(Data(json.utf8))) }
    func drop() { lock.withLock { channel }?.finish() }
    var connected: Bool { lock.withLock { channel != nil } }

    func send(_ r: Request) async throws -> Response {
        let route = "\(r.method) \(r.path)"
        let held = lock.withLock { log.append(r); return gated.contains(route) }
        if held { await withCheckedContinuation { c in lock.withLock { gate[route] = c } } }
        return try lock.withLock {
            if offline { throw URLError(.notConnectedToInternet) }
            if route == "POST /v1/auth/refresh" {
                return refreshStatus == 200 ? Response(status: 200, body: Data(#"{"access_token":"\#(validToken)","refresh_token":"r2","expires_in":1}"#.utf8)) : Response(status: refreshStatus)
            }
            if let t = r.token, t != validToken { return Response(status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8)) }
            guard var list = answers[route] else { return Response(status: 404, body: Data(#"{"error":"not_found"}"#.utf8)) }
            let a = list[0]
            if list.count > 1 { list.removeFirst(); answers[route] = list }
            return Response(status: a.0, body: Data(a.1.utf8))
        }
    }
    func live(token: String) -> AsyncThrowingStream<Signal, any Error> {
        AsyncThrowingStream { c in
            lock.withLock { channel = c }
            c.yield(.opened)
        }
    }
}

@MainActor func until(_ what: String = "", _ ok: @MainActor () -> Bool) async {
    for _ in 0..<2000 { if ok() { return }; try? await Task.sleep(for: .milliseconds(1)) }
    Issue.record("never happened: \(what)")
}

@MainActor @Suite struct SessionTests {
    let server = FakeServer(), vault = MemoryVault(), trail = MemoryVault()

    func signedIn() async throws -> Session {
        let s = Session(transport: server, vault: vault, trail: trail, pause: { _ in try? await Task.sleep(for: .milliseconds(1)) })
        await s.start()
        #expect(s.phase == .signedOut)
        await s.setPermission(true)
        try await s.signInForTest(provider: "apple", account: "12345678", name: "N")
        return s
    }

    @Test func staysSignedInAfterRestart() async throws {
        _ = try await signedIn()
        let again = Session(transport: server, vault: vault, trail: trail)
        await again.start()
        #expect(again.phase == .signedIn && again.me?.id == "me")
    }
    @Test func expiredTokenIsRenewedOnceForManyRequests() async throws {
        let s = try await signedIn()
        server.expire()
        async let a: Void = s.loadMe()
        async let b: Void = s.loadFriends()
        async let c: Void = s.loadMe()
        _ = try await (a, b, c)
        #expect(server.count("POST /v1/auth/refresh") == 1)
        #expect(s.phase == .signedIn)
    }
    @Test func closedSessionReturnsToSignIn() async throws {
        let s = try await signedIn()
        server.expire(); server.refuseRefresh(401)
        await #expect(throws: APIError.self) { try await s.loadMe() }
        #expect(s.phase == .signedOut && s.me == nil && vault.read("tokens") == nil)
    }
    @Test func brokenServerDoesNotSignOut() async throws {
        let s = try await signedIn()
        server.expire(); server.refuseRefresh(500)
        await #expect(throws: APIError.self) { try await s.loadMe() }
        #expect(s.phase == .signedIn && vault.read("tokens") != nil)
    }
    @Test func signOutDuringRenewalStaysSignedOut() async throws {
        let client = Client(transport: server, vault: vault)
        await client.setTokens(Tokens(access: "a1", refresh: "r1"))
        server.expire(); server.hold("POST /v1/auth/refresh")
        let call = Task { try? await client.raw("GET", "/v1/me") }
        await until("held") { server.isHeld("POST /v1/auth/refresh") }
        await client.setTokens(nil)
        server.release("POST /v1/auth/refresh")
        _ = await call.value
        #expect(await !client.isSignedIn)
        #expect(vault.read("tokens") == nil)
    }
    @Test func signOutForgetsEverything() async throws {
        server.on("GET /v1/friends", 200, "{\"friends\":[\(FakeServer.friend("f"))]}")
        let s = try await signedIn()
        vault.write("invite", Data("x".utf8))
        try await s.signOut()
        #expect(s.friends.isEmpty && s.me == nil && vault.read("tokens") == nil && vault.read("invite") == nil)
        await s.moved(to: pt())
        #expect(server.count("PUT /v1/me/location") == 0)
    }

    @Test func pointIsSentOnlyWhileSharing() async throws {
        let s = try await signedIn()
        await s.moved(to: pt())
        #expect(server.count("PUT /v1/me/location") == 1)
        server.on("PATCH /v1/me", 200, FakeServer.me(sharing: false))
        try await s.setSharing(false)
        await s.moved(to: pt(500, at: 60))
        #expect(server.count("PUT /v1/me/location") == 1)
        server.on("PATCH /v1/me", 200, FakeServer.me())
        try await s.setSharing(true) // the latest place goes at once, without waiting for a move
        #expect(server.count("PUT /v1/me/location") == 2)
    }
    @Test func failedSwitchTellsTheTruth() async throws {
        let s = try await signedIn()
        server.setOffline(true)
        await #expect(throws: (any Error).self) { try await s.setSharing(false) }
        #expect(s.me?.sharing == true) // friends still see the point, the screen must not say otherwise
    }
    @Test func pointWaitsForNetwork() async throws {
        let s = try await signedIn()
        server.setOffline(true)
        await s.moved(to: pt())
        await s.moved(to: pt(500, at: 60))
        server.setOffline(false)
        s.activate()
        await until("newest point arrived") { server.bodies("PUT /v1/me/location").last?.contains("\(pt(500).lat)") == true }
        s.deactivate()
    }
    // MARK: the way without a network

    private func late() -> Int { server.bodies("PUT /v1/me/path").last.map { $0.components(separatedBy: "\"visit\"").count - 1 } ?? 0 }

    @Test func wayWithoutNetworkComesLater() async throws {
        server.on("PUT /v1/me/path", 204, "")
        let s = try await signedIn()
        await s.moved(to: pt())
        #expect(server.count("PUT /v1/me/path") == 0 && s.sentAt != nil)
        server.setOffline(true)
        for i in 1...5 { await s.moved(to: pt(Double(i) * 100, at: Double(i) * 60, acc: i == 2 ? 90 : 10)) }
        server.setOffline(false)
        s.activate()
        await until("the way arrived") { late() > 0 }
        s.deactivate()
        #expect(server.count("PUT /v1/me/path") >= 1 && late() == 3) // the newest went as the place on the map, the rough one stayed
    }
    @Test func wayOutlivesTheApp() async throws {
        server.on("PUT /v1/me/path", 204, "")
        let first = try await signedIn()
        server.setOffline(true)
        await first.moved(to: pt())
        let second = Session(transport: server, vault: vault, trail: trail, pause: { _ in try? await Task.sleep(for: .seconds(60)) })
        await second.moved(to: pt(200, at: 60)) // iOS woke the app, there is still no network
        #expect(second.me == nil)
        server.setOffline(false)
        await second.moved(to: pt(400, at: 120))
        await second.start()
        second.activate()
        await until("the way arrived") { late() > 0 }
        second.deactivate()
        #expect(late() >= 1 && server.bodies("PUT /v1/me/path").joined().contains("\(pt().lat)"))
    }
    @Test func hidingErasesTheWaitingWay() async throws {
        let s = try await signedIn()
        server.setOffline(true)
        await s.moved(to: pt())
        #expect(trail.read("trail") != nil)
        await #expect(throws: (any Error).self) { try await s.setSharing(false) } // the server has not heard it, the phone has
        #expect(trail.read("trail").map { !String(decoding: $0, as: UTF8.self).contains(#""lat""#) } ?? true)
        server.setOffline(false)
        server.on("PATCH /v1/me", 200, FakeServer.me(sharing: false))
        try await s.setSharing(false)
        #expect(trail.read("trail") == nil)
        s.activate(); await until("connected") { server.connected }; s.deactivate()
        #expect(server.count("PUT /v1/me/path") == 0)
    }
    @Test func signOutErasesTheWaitingWay() async throws {
        let s = try await signedIn()
        server.setOffline(true)
        await s.moved(to: pt())
        #expect(trail.read("trail") != nil)
        server.setOffline(false)
        try await s.signOut()
        #expect(trail.read("trail") == nil)
    }
    @Test func refusedWayIsNotSentForever() async throws {
        server.on("PUT /v1/me/path", 400, #"{"error":"bad_clock"}"#)
        let s = try await signedIn()
        await s.visited([pt(500)])
        await s.visited([])
        #expect(server.count("PUT /v1/me/path") == 1)
        server.on("PUT /v1/me/path", 409, #"{"error":"sharing_off"}"#)
        await s.visited([pt(600)])
        #expect(s.me?.sharing == false && trail.read("trail") == nil)
    }
    @Test func movesAreToldWithThePoints() async throws {
        server.on("PUT /v1/me/path", 204, "")
        let s = try await signedIn()
        var asked = 0
        s.moves = { from, _ in asked += 1; return [Move(from: from, to: from + 60, kind: .walk)] }
        await s.moved(to: pt())
        await s.moved(to: pt(100, at: 60)) // too soon to ask the sensor again
        #expect(asked == 1 && server.bodies("PUT /v1/me/path").last?.contains(#""kind":"walk""#) == true)
        server.on("PATCH /v1/me", 200, FakeServer.me(sharing: false))
        try await s.setSharing(false)
        await s.tellMoves()
        #expect(asked == 1)
    }
    @Test func unknownListIsNotAnEmptyOne() async throws {
        _ = try await signedIn()
        let s = Session(transport: server, vault: vault, trail: trail, pause: { _ in })
        server.setOffline(true)
        await s.start()
        #expect(s.phase == .signedIn && !s.friendsLoaded)
        server.setOffline(false)
        try await s.loadFriends()
        #expect(s.friendsLoaded)
        try await s.signOut()
        #expect(!s.friendsLoaded)
    }
    @Test func batteryTravelsWithThePoint() async throws {
        server.on("GET /v1/friends", 200, #"{"friends":[{"id":"f","name":"F","has_avatar":false,"i_share":true,"state":"live","location":{"lat":1,"lon":2,"accuracy":5,"approximate":false,"captured_at":"2026-01-01T00:00:00Z","battery":8,"charging":true}}]}"#)
        let s = try await signedIn()
        #expect(s.friends.first?.location?.battery == 8 && s.friends.first?.location?.charging == true)
        var p = pt(); p.battery = 55
        await s.moved(to: p)
        #expect(server.bodies("PUT /v1/me/location").last?.contains("\"battery\":55") == true)
    }
    @Test func batteryIsSentWithoutMoving() async throws {
        server.on("PUT /v1/me/battery", 204, "")
        let s = try await signedIn()
        #expect(await s.batteryChanged(54, charging: false) == .sent)
        #expect(await s.batteryChanged(54, charging: false) == .skipped)
        server.setOffline(true); #expect(await s.batteryChanged(53, charging: false) == .waiting)
        server.setOffline(false); #expect(await s.batteryChanged(53, charging: false) == .sent)
        #expect(server.bodies("PUT /v1/me/battery").allSatisfy { !$0.contains("lat") })
        var p = pt(); p.battery = 40; p.charging = true
        await s.moved(to: p)
        #expect(await s.batteryChanged(40, charging: true) == .skipped) // the point has already said it
        let before = server.count("PUT /v1/me/battery")
        try await s.signOut()
        #expect(await s.batteryChanged(30, charging: false) == .off && server.count("PUT /v1/me/battery") == before)
    }
    @Test func secondSignInWaitsForTheFirst() async throws {
        let s = Session(transport: server, vault: vault, trail: trail, pause: { _ in })
        await s.start()
        server.hold("POST /dev/login")
        let first = Task { try await s.signInForTest(provider: "apple", account: "account-a", name: "N") }
        await until("the first is on its way") { server.isHeld("POST /dev/login") }
        #expect(s.signingIn)
        try await s.signInForTest(provider: "google", account: "account-g", name: "N")
        server.release("POST /dev/login")
        try await first.value
        #expect(server.count("POST /dev/login") == 1 && s.phase == .signedIn && !s.signingIn)
    }
    /// iOS wakes a closed app: the point may come before the app has read who is signed in.
    @Test func pointThatWokeTheAppIsSent() async throws {
        _ = try await signedIn() // leaves the sign-in in the vault
        let woken = Session(transport: server, vault: vault, trail: trail, pause: { _ in })
        #expect(await woken.moved(to: pt()) == .sent)
        #expect(server.count("PUT /v1/me/location") == 1)
        #expect(await woken.moved(to: pt(1, at: 60)) == .skipped)
    }
    @Test func pointAfterOfflineStartIsSent() async throws {
        _ = try await signedIn()
        let woken = Session(transport: server, vault: vault, trail: trail, pause: { _ in })
        server.setOffline(true)
        await woken.start()
        #expect(await woken.moved(to: pt()) == .waiting)
        server.setOffline(false)
        #expect(await woken.moved(to: pt(500, at: 60)) == .sent)
        #expect(server.bodies("PUT /v1/me/location").last?.contains("\(pt(500).lat)") == true)
    }
    @Test func signedOutAppSendsNothing() async throws {
        let s = Session(transport: server, vault: MemoryVault(), trail: MemoryVault(), pause: { _ in })
        #expect(await s.moved(to: pt()) == .off)
        #expect(server.count("PUT /v1/me/location") == 0)
    }
    @Test func sharingTurnedOffElsewhere() async throws {
        let s = try await signedIn()
        server.on("PUT /v1/me/location", 409, #"{"error":"sharing_off"}"#)
        await s.moved(to: pt())
        #expect(s.me?.sharing == false && s.visibility == .turnedOff)
    }
    @Test func withoutPermissionPointIsRemoved() async throws {
        let s = try await signedIn()
        server.on("PATCH /v1/me", 200, FakeServer.me(sharing: false))
        await s.setPermission(false)
        #expect(server.bodies("PATCH /v1/me") == [#"{"sharing":false}"#])
        #expect(s.visibility == .noPermission && s.myPoint == nil)
    }

    @Test func permissionLostWhileClosedRemovesPoint() async throws {
        _ = try await signedIn()
        server.on("PATCH /v1/me", 200, FakeServer.me(sharing: false))
        let again = Session(transport: server, vault: vault, trail: trail)
        await again.setPermission(false) // iOS tells this before the session is read
        await again.start()
        #expect(server.bodies("PATCH /v1/me") == [#"{"sharing":false}"#])
    }

    @Test func pointArrivingDuringListIsKept() async throws {
        server.on("GET /v1/friends", 200, "{\"friends\":[\(FakeServer.friend("f"))]}")
        let s = try await signedIn()
        s.activate()
        await until("list read") { server.count("GET /v1/friends") == 2 }
        server.hold("GET /v1/friends")
        server.push(#"{"type":"friends_changed"}"#)
        await until("held") { server.isHeld("GET /v1/friends") }
        server.push(#"{"type":"location","user_id":"f","location":{"lat":7,"lon":2,"accuracy":5,"approximate":false,"captured_at":"2026-12-22T10:00:00Z"}}"#)
        server.release("GET /v1/friends")
        await until("point shown") { s.friends.first?.location?.lat == 7 }
        s.deactivate()
    }
    @Test func reconnectsAfterBreak() async throws {
        let s = try await signedIn()
        s.activate()
        await until("connected") { server.count("GET /v1/friends") == 2 }
        server.drop()
        await until("list read again") { server.count("GET /v1/friends") == 3 && s.online }
        s.deactivate()
    }
    @Test func requestFromStrangerIsIgnored() async throws {
        server.on("GET /v1/friends", 200, "{\"friends\":[\(FakeServer.friend("f"))]}")
        let s = try await signedIn()
        s.activate()
        await until("connected") { server.connected }
        server.push(#"{"type":"location_request","user_id":"x"}"#)
        server.push(#"{"type":"location_request","user_id":"f"}"#)
        await until("asked") { s.notice != nil }
        #expect(s.notice == .asked(friend: "f"))
        s.deactivate()
    }

    @Test func inviteCodeIsReused() async throws {
        let s = try await signedIn()
        let made = #"{"id":"i1","code":"7K2M-9QXD","expires_at":"2030-01-01T00:00:00Z"}"#
        server.next("GET /v1/invites", [(200, #"{"invites":[]}"#), (200, #"{"invites":[{"id":"i1","expires_at":"2030-01-01T00:00:00Z"}]}"#)])
        server.on("POST /v1/invites", 200, made)
        let first = try await s.myInvite(), second = try await s.myInvite()
        guard case .code(let i) = first else { Issue.record("no code"); return }
        #expect(i.code == "7K2M-9QXD" && first == second)
        #expect(server.count("POST /v1/invites") == 1)
    }
    @Test func limitShowsPaywallOnlyToFree() async throws {
        let s = try await signedIn()
        server.on("GET /v1/invites", 200, #"{"invites":[]}"#)
        server.on("POST /v1/invites", 402, #"{"error":"premium_required"}"#)
        #expect(try await s.myInvite() == .paywall)
        server.on("GET /v1/me", 200, FakeServer.me(premium: true))
        #expect(try await s.myInvite() == .tooManyFriends)
    }
    @Test func savedCodeOpensAfterSignInAndChoiceIsSent() async throws {
        let s = try await signedIn()
        s.savedCode = InviteCode("7K2M9QXD")
        server.on("POST /v1/invites/preview", 200, #"{"name":"Kate","avatar":null}"#)
        server.on("POST /v1/invites/accept", 200, #"{"friend_id":"k"}"#)
        try await s.openSaved()
        let i = try #require(s.incoming)
        #expect(i.name == "Kate" && s.savedCode == nil)
        #expect(try await s.accept(i, share: false) == "k")
        #expect(server.bodies("POST /v1/invites/accept")[0].contains(#""share":false"#))
        #expect(s.incoming == nil)
    }

    // MARK: search by number

    @Test func searchAsksForPremiumThenFinds() async throws {
        let s = try await signedIn()
        server.on("POST /v1/phone-search", 402, #"{"error":"premium_required"}"#)
        #expect(try await s.search(phone: "+77010000000") == .paywall)
        server.on("POST /v1/phone-search", 200, #"{"person":{"id":"p","name":"P","state":"live","location":{"lat":1,"lon":2,"accuracy":5,"approximate":false,"captured_at":"2026-12-23T10:00:00Z"}}}"#)
        guard case .found(let p) = try await s.search(phone: "+77010000000") else { Issue.record("not found"); return }
        #expect(p.name == "P" && p.location.lat == 1)
        #expect(s.friends.isEmpty)
        server.on("POST /v1/phone-search", 200, #"{"person":null}"#)
        #expect(try await s.search(phone: "+77010000000") == .requested)
    }

    @Test func searchPermissionTravelsAlone() async throws {
        let s = try await signedIn()
        #expect(s.me?.phoneSearch != true)
        server.on("PATCH /v1/me", 200, FakeServer.me().replacingOccurrences(of: #""name":"N""#, with: #""name":"N","phone":"+77010000000","phone_search":true"#))
        try await s.setPhoneSearch(true)
        #expect(server.bodies("PATCH /v1/me").last == #"{"phone_search":true}"#)
        #expect(s.me?.phoneSearch == true && s.me?.phone == "+77010000000")
    }

    @Test func searcherCanBeBlocked() async throws {
        let s = try await signedIn()
        server.on("GET /v1/phone-requests", 200, #"{"requests":[{"id":"r","name":"X","user_id":"x"}]}"#)
        server.on("GET /v1/phone-views", 200, #"{"views":[{"id":"x","name":"X","at":"2026-12-23T10:00:00.123Z"}]}"#)
        server.on("PUT /v1/blocks/x", 204, "")
        try await s.loadPhoneRequests()
        try await s.loadPhoneViews()
        #expect(s.phoneRequests.count == 1 && s.phoneViews.count == 1)
        try await s.blockSearcher("x")
        #expect(s.phoneRequests.isEmpty && s.phoneViews.isEmpty)
    }
}
