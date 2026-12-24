import Foundation
import Testing
@testable import Core

private let shopJSON = #"""
{"currency":"KZT","default_plan":"year","expired":false,"offer_ends_at":"2099-01-01T00:00:00Z",
"plans":[{"id":"year","price":1599000,"save_percent":97,"limited":false},{"id":"life","price":2299000,"instead":2999000,"save_percent":23,"limited":true},{"id":"week","price":49900,"then":1199900,"save_percent":0,"limited":false}],
"features":[{"key":"live","title":"Live","soon":false,"listed":true},{"key":"history","title":"Path","soon":false,"listed":true},{"key":"groups","title":"Groups","soon":true,"listed":false}],
"screens":[{"trigger":"onboarding","feature":"live","title":"O","text":""},{"trigger":"first_friend","feature":"live","title":"F","text":""},{"trigger":"regular","feature":"live","title":"R","text":""},{"trigger":"expired","feature":"live","title":"E","text":""},{"trigger":"groups","feature":"groups","title":"G","text":""},{"trigger":"settings","feature":"live","title":"S","text":""}],
"rules":{"pause_hours":48,"refusals":3,"long_pause_days":7,"days":[1,3,7,14,28]}}
"""#
private let shop = try! API.decoder().decode(Shop.self, from: Data(shopJSON.utf8))
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private func hours(_ h: Double) -> Date { start.addingTimeInterval(h * 3600) }

struct OfferTests {
    @Test func pausesAndRefusals() {
        var o = Offers(person: "me")
        #expect(o.next(now: start, premium: true, friends: true, shop: shop) == nil) // never for those who paid
        #expect(o.next(now: start, premium: false, friends: false, shop: shop) == "onboarding")
        o.shown("onboarding", auto: true, now: start, limit: 3); o.closed(auto: true, now: start)
        #expect(o.next(now: hours(47), premium: false, friends: true, shop: shop) == nil)
        #expect(o.next(now: hours(49), premium: false, friends: true, shop: shop) == "first_friend")
        o.shown("first_friend", auto: true, now: hours(49), limit: 3); o.closed(auto: true, now: hours(49))
        o.opened(now: hours(100))
        #expect(o.next(now: hours(100), premium: false, friends: false, shop: shop) == nil) // no friend yet: do not repeat
        #expect(o.next(now: hours(100), premium: false, friends: true, shop: shop) == "regular")
        o.shown("regular", auto: true, now: hours(100), limit: 3); o.closed(auto: true, now: hours(100))
        // three refusals: a week of silence
        for h in [130.0, 160, 190] { o.opened(now: hours(h)) }
        #expect(o.next(now: hours(200), premium: false, friends: true, shop: shop) == nil)
        #expect(o.next(now: hours(100 + 169), premium: false, friends: true, shop: shop) == "regular")
        o.shown("regular", auto: true, now: hours(269), limit: 3)
        #expect(o.refusals == 0)
    }

    @Test func activeDaysAreCountedOnce() {
        var o = Offers(person: "me")
        for h in [0.0, 1, 2] { o.opened(now: hours(h)) }
        #expect(o.activeDays == 1)
        o.opened(now: hours(30)); #expect(o.activeDays == 2)
        o.usedDay = 1
        o.used = ["onboarding", "first_friend"]
        #expect(o.next(now: hours(30), premium: false, friends: true, shop: shop) == nil) // day 2 is not in the list
    }

    @Test func openingItYourselfIsNotARefusal() {
        var o = Offers(person: "me")
        o.shown("settings", auto: false, now: start, limit: 3); o.closed(auto: false, now: start)
        #expect(o.refusals == 0 && o.used.isEmpty)
    }

    @Test func endOfSubscriptionIsToldOnceEachTime() {
        var ended = shop; ended.expired = true
        var o = Offers(person: "me")
        #expect(o.next(now: start, premium: false, friends: true, shop: ended) == "expired")
        o.shown("expired", auto: true, now: start, limit: 3)
        #expect(o.next(now: hours(50), premium: false, friends: true, shop: ended) == "first_friend")
        o.bought()
        #expect(o.next(now: hours(50), premium: false, friends: true, shop: ended) == "expired")
    }

    @Test func screenListsItsOwnFeatureFirst() {
        #expect(shop.list(for: shop.screen("groups")).map(\.key) == ["groups", "live", "history"])
        #expect(shop.screen("places")?.title == "S" && shop.screen("onboarding_love")?.title == "O")
        #expect(Shop.monthly(1999000) == 166600 && Shop.monthly(3999) == 333)
    }
}

@MainActor struct StepsTests {
    private func signedIn(_ server: FakeServer, _ vault: MemoryVault = MemoryVault(), install: String = "A") async throws -> Session {
        server.on("POST /v1/events", 204, "")
        server.on("GET /v1/paywall?region=KZ&lang=ru&install=\(install.lowercased())", 200, shopJSON)
        let s = Session(transport: server, vault: vault, trail: MemoryVault(), install: install)
        s.market = ("KZ", "ru")
        await s.start()
        if s.phase == .signedOut { try await s.signInForTest(provider: "apple", account: "x", name: "N") }
        return s
    }

    @Test func offerIsRememberedAfterRestart() async throws {
        let server = FakeServer(), vault = MemoryVault()
        let s = try await signedIn(server, vault)
        #expect(s.shop?.currency == "KZT" && s.offer() == "onboarding")
        s.paywallShown("onboarding", auto: true); s.paywallClosed("onboarding", auto: true)
        #expect(s.offer() == nil)
        let again = try await signedIn(server, vault)
        #expect(again.phase == .signedIn && again.offer() == nil)
        await until("sent") { server.bodies("POST /v1/events").joined().contains("paywall_close") }
    }

    @Test func stepsWaitForConnectionAndAreSentOnce() async throws {
        let server = FakeServer(), vault = MemoryVault()
        let s = try await signedIn(server, vault)
        await until("first") { server.bodies("POST /v1/events").joined().contains("signed_in") }
        server.setOffline(true)
        s.track("intro_done"); s.track("intro_done")
        try await Task.sleep(for: .milliseconds(30))
        server.setOffline(false)
        let before = server.count("POST /v1/events")
        s.track("app_open")
        await until("later") { server.count("POST /v1/events") > before }
        let last = server.bodies("POST /v1/events").last ?? ""
        #expect(last.components(separatedBy: "intro_done").count == 2 && last.contains("app_open"))
    }

    @Test func newInstallationIsCountedAnew() async throws {
        let server = FakeServer(), vault = MemoryVault()
        _ = try await signedIn(server, vault, install: "A")
        await until("first") { server.bodies("POST /v1/events").joined().contains("signed_in") }
        let s = Session(transport: server, vault: vault, trail: MemoryVault(), install: "B")
        s.track("intro_done")
        await until("second") { server.bodies("POST /v1/events").last?.contains(#""install":"b""#) == true }
    }

    /// The first launch: prices, a purchase, and only then the account.
    @Test func paidBeforeSigningIn() async throws {
        let server = FakeServer(), vault = MemoryVault()
        server.on("POST /v1/events", 204, "")
        server.on("GET /v1/paywall?region=KZ&lang=ru&install=a", 200, shopJSON)
        var s = Session(transport: server, vault: vault, trail: MemoryVault(), install: "A")
        s.market = ("KZ", "ru")
        await s.start()
        #expect(s.phase == .signedOut)
        await s.loadShop()
        #expect(s.shop?.currency == "KZT")
        s.paywallShown("onboarding_love", auto: true)
        try await s.buyForTest(plan: "year", trigger: "onboarding_love")
        #expect(s.paidPlan == "year" && server.count("POST /dev/premium") == 0)
        s = Session(transport: server, vault: vault, trail: MemoryVault(), install: "A") // the app was closed on the way
        s.market = ("KZ", "ru")
        await s.start()
        #expect(s.paidPlan == "year")
        server.on("POST /dev/premium", 200, FakeServer.me(premium: true))
        try await s.signInForTest(provider: "apple", account: "x", name: "N")
        #expect(s.me?.premium == true && s.paidPlan == nil && server.count("POST /dev/premium") == 1)
    }

    /// The number typed on the first launch is searched once, and only when it is paid for.
    @Test func numberWaitsForPayment() async throws {
        let server = FakeServer()
        server.on("POST /v1/events", 204, "")
        let s = Session(transport: server, vault: MemoryVault(), trail: MemoryVault(), install: "A")
        await s.start()
        s.savedPhone = "+77010000000"
        #expect(s.takeSavedPhone() == nil)
        try await s.signInForTest(provider: "apple", account: "x", name: "N")
        #expect(s.me?.premium == false && s.takeSavedPhone() == nil)
        server.on("GET /v1/me", 200, FakeServer.me(premium: true))
        try await s.loadMe()
        #expect(s.takeSavedPhone() == "+77010000000" && s.takeSavedPhone() == nil)
    }

    @Test func offerSeenBeforeSigningInDoesNotRepeat() async throws {
        let server = FakeServer()
        server.on("POST /v1/events", 204, "")
        server.on("GET /v1/paywall?region=KZ&lang=ru&install=a", 200, shopJSON)
        let s = Session(transport: server, vault: MemoryVault(), trail: MemoryVault(), install: "A")
        s.market = ("KZ", "ru")
        await s.start(); await s.loadShop()
        s.paywallShown("onboarding_far", auto: true); s.paywallClosed("onboarding_far", auto: true)
        try await s.signInForTest(provider: "apple", account: "x", name: "N")
        #expect(s.offer() == nil && s.offer(now: .now.addingTimeInterval(50 * 3600)) == nil)
    }

    @Test func invitedPersonIsNotOfferedAtOnce() async throws {
        let server = FakeServer()
        let s = try await signedIn(server)
        #expect(s.offer() == "onboarding")
        s.postponeOffers()
        #expect(s.offer() == nil)
    }

    @Test func pathNeedsPremium() async throws {
        let server = FakeServer()
        let s = try await signedIn(server)
        server.on("GET /v1/friends/f/path", 402, #"{"error":"premium_required"}"#)
        #expect(try await s.path(of: "f") == .paywall)
        server.on("GET /v1/friends/f/path", 200, #"""
            {"points":[{"lat":1,"lon":2,"at":"2026-12-23T10:00:00.5Z"},{"lat":1.001,"lon":2,"at":"2026-12-23T10:40:00Z"},{"lat":1.01,"lon":2,"at":"2026-12-23T10:50:00Z"}],"stops":[],
             "day":[{"kind":"stay","from":"2026-12-23T10:00:00.5Z","to":"2026-12-23T10:40:00Z","lat":1.0005,"lon":2,"metres":0,"move":null,"first":0,"last":1},
                    {"kind":"way","from":"2026-12-23T10:40:00Z","to":"2026-12-23T10:50:00Z","lat":0,"lon":0,"metres":1000,"move":"walk","first":1,"last":2},
                    {"kind":"stay","from":"2026-12-23T10:50:00Z","to":null,"lat":1.01,"lon":2,"metres":0,"move":null,"first":2,"last":2}]}
            """#)
        guard case .path(let p) = try await s.path(of: "f") else { Issue.record("no path"); return }
        #expect(p.day.count == 3 && p.day[1].move == .walk && p.day[2].to == nil)
        #expect(p.line(0).map(\.lat) == [1.0005] && p.line(1).map(\.lat) == [1.0005, 1.01]) // the line comes to the mark
        var onStreets = p
        onStreets.day[1].road = [[1.001, 2.0001], [1.005, 2.0001], [1.01, 2.0001]]
        #expect(onStreets.line(1).map(\.lat) == [1.0005, 1.001, 1.005, 1.01, 1.01] && onStreets.line(1).map(\.lon) == [2, 2.0001, 2.0001, 2.0001, 2])
        onStreets.day[1].road = [[1.001]] // a broken answer: the points are still there
        #expect(onStreets.line(1) == p.line(1))
    }
}
