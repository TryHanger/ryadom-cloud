import Foundation
import Testing
@testable import Core

let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let stale: TimeInterval = 180 * 60
/// `north` metres from an invented place, `at` seconds after t0.
func pt(_ north: Double = 0, at: TimeInterval = 0, acc: Double = 10, approx: Bool = false) -> Point {
    Point(lat: 10 + north / 111_195, lon: 20, accuracy: acc, approximate: approx, capturedAt: t0.addingTimeInterval(at))
}
let settings = Settings(freeInvites: 1, premiumInvites: 20, maxFriends: 100, staleAfterMinutes: 180, plans: ["week", "year", "life"], defaultPlan: "year")

@Suite struct SendingRulesTests {
    let rules = SendingRules()

    @Test func paceTellsAWalkFromRest() {
        func at(_ lat: Double, _ accuracy: Double = 8) -> Point { Point(lat: lat, lon: 20, accuracy: accuracy, capturedAt: t0) }
        var p = Pace(now: t0)
        func saw(_ x: Point, _ s: Double) -> Bool { p.saw(x, now: t0 + s) }
        func settled(_ s: Double) -> Bool { p.settled(now: t0 + s) }
        #expect(p.moving)
        #expect(!saw(at(10), 0))
        #expect(!saw(at(10.0002), 60)) // 22 m
        #expect(!settled(179))
        #expect(settled(180))
        #expect(!p.moving)
        #expect(!saw(at(10.0009, 150), 200)) // 100 m, but the measurement is ±150 m
        #expect(saw(at(10.0021, 65), 300)) // 233 m
        #expect(p.moving)
        #expect(!settled(400))
        #expect(settled(480))
    }
    @Test func fenceFollowsThePerson() throws {
        func at(_ lat: Double, _ accuracy: Double = 8, rough: Bool = false) -> Point { Point(lat: lat, lon: 20, accuracy: accuracy, approximate: rough, capturedAt: t0) }
        let home = try #require(Fence.around(at(10), instead: nil))
        #expect(home.radius == 100 && home.lat == 10)
        #expect(Fence.around(at(10.0001), instead: home) == nil) // 11 m
        #expect(Fence.around(at(10.0005), instead: home)?.lat == 10.0005) // 55 m
        #expect(Fence.around(at(10, 90), instead: nil)?.radius == 135)
        for bad in [at(10, 500), at(10, -1), at(10, 8, rough: true)] { #expect(Fence.around(bad, instead: nil) == nil) }
    }
    @Test func batteryChangeIsNews() {
        func at(_ seconds: Double, _ battery: Int, charging: Bool = false) -> Point {
            Point(lat: 10, lon: 20, accuracy: 8, capturedAt: t0.addingTimeInterval(seconds), battery: battery, charging: charging)
        }
        let last = at(0, 50)
        #expect(!rules.shouldSend(at(120, 47), after: last, staleAfter: 10_800))
        #expect(rules.shouldSend(at(120, 45), after: last, staleAfter: 10_800))
        #expect(rules.shouldSend(at(120, 50, charging: true), after: last, staleAfter: 10_800))
        #expect(!rules.shouldSend(at(30, 40), after: last, staleAfter: 10_800))
    }
    func send(_ new: Point, _ last: Point?) -> Bool { rules.shouldSend(new, after: last, staleAfter: stale) }

    @Test func distance() {
        #expect(abs(pt().distance(to: pt(1000)) - 1000) < 1)
        #expect(pt().distance(to: pt()) == 0)
    }
    @Test func firstPointGoesEvenIfPoor() { #expect(send(pt(acc: 900), nil)) }
    @Test func invalidPointNeverGoes() { #expect(!send(pt(acc: -1), nil)) }
    @Test func standingStillIsQuiet() { #expect(!send(pt(5, at: 599), pt())) }
    @Test func movingIsSent() { #expect(send(pt(60, at: 10), pt())) }
    @Test func notTooOften() { #expect(!send(pt(60, at: 3), pt())) }
    @Test func jumpInsideErrorIsNoise() { #expect(!send(pt(60, at: 60, acc: 100), pt())) }
    @Test func poorPointIsDropped() { #expect(!send(pt(5000, at: 60, acc: 500), pt())) }
    @Test func goodPointReplacesRoughOne() { #expect(send(pt(20, at: 2), pt(acc: 900))) }
    @Test func approximateIsAllowedToBePoor() {
        #expect(send(pt(9000, at: 60, acc: 5000, approx: true), pt(acc: 5000, approx: true)))
    }
    @Test func switchToApproximateIsSentAtOnce() { #expect(send(pt(at: 1, acc: 5000, approx: true), pt())) }
    @Test func stillPersonStaysFresh() {
        #expect(!send(pt(at: 599), pt()))
        #expect(send(pt(at: 600), pt()))
        // the time grows old sooner than that
        #expect(rules.shouldSend(pt(at: 300), after: pt(), staleAfter: 600))
    }
    @Test func openAppShowsThePersonNow() {
        #expect(!rules.shouldSend(pt(at: 119), after: pt(), staleAfter: stale, onScreen: true))
        #expect(rules.shouldSend(pt(at: 120), after: pt(), staleAfter: stale, onScreen: true))
    }
    @Test func standingStillDoesNotShakeThePlace() {
        #expect(rules.settled(pt(18, at: 600), after: pt()) == pt(at: 600)) // the same place, the new time
        #expect(rules.settled(pt(200, at: 600, acc: 300), after: pt()) == pt(at: 600))
        #expect(rules.settled(pt(18, at: 600, acc: 5), after: pt()) == pt(18, at: 600, acc: 5)) // measured better
        #expect(rules.settled(pt(60, at: 600), after: pt()) == pt(60, at: 600))
        #expect(rules.settled(pt(at: 1, acc: 5000, approx: true), after: pt()) == pt(at: 1, acc: 5000, approx: true)) // exact place is hidden now
        #expect(rules.settled(pt(3), after: nil) == pt(3))
    }
    @Test func olderPointNeverGoes() { #expect(!send(pt(900, at: -10), pt())) }
}

@Suite struct OutboxTests {
    @Test func onlyNewestWaitsWithoutNetwork() {
        var box = Outbox(sharing: true)
        for i in 0..<5 { box.add(pt(Double(i) * 100, at: Double(i) * 60), staleAfter: stale) }
        #expect(box.next(now: t0) == pt(400, at: 240))
        #expect(box.next(now: t0) == nil)
    }
    @Test func stillPersonIsConfirmedInTheSamePlace() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        box.delivered(box.next(now: t0)!)
        box.add(pt(18, at: 300), staleAfter: stale)
        #expect(box.next(now: t0) == nil)
        box.add(pt(18, at: 300), staleAfter: stale, onScreen: true)
        #expect(box.next(now: t0) == pt(at: 300))
    }
    @Test func oneRequestAtATime() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        let first = box.next(now: t0)!
        box.add(pt(100, at: 60), staleAfter: stale)
        #expect(box.next(now: t0) == nil)
        box.delivered(first)
        #expect(box.lastSent == first)
        #expect(box.next(now: t0) == pt(100, at: 60))
    }
    @Test func failedPointReturnsAfterPause() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        box.failed(box.next(now: t0)!, now: t0)
        #expect(box.next(now: t0.addingTimeInterval(1)) == nil)
        #expect(box.next(now: t0.addingTimeInterval(2)) == pt())
    }
    @Test func pauseIsNeverLongerThanFiveMinutes() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        var now = t0
        for _ in 0..<40 {
            box.failed(box.next(now: now)!, now: now)
            now += 300
        }
        #expect(box.next(now: now) == pt())
    }
    @Test func networkReturnSkipsPause() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        box.failed(box.next(now: t0)!, now: t0)
        box.networkReturned()
        #expect(box.next(now: t0) == pt())
    }
    @Test func failedOldPointDoesNotReplaceNewer() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        let old = box.next(now: t0)!
        box.add(pt(100, at: 60), staleAfter: stale)
        box.failed(old, now: t0)
        box.networkReturned()
        #expect(box.next(now: t0) == pt(100, at: 60))
    }
    @Test func lateWayGoesInPartsAndNotOlderThanADay() {
        var box = Outbox(sharing: true)
        for i in 0..<451 { box.add(pt(Double(i) * 100, at: Double(i) * 200), staleAfter: stale) }
        #expect(box.late.count == 451)
        let now = t0 + 450 * 200
        #expect(box.nextLate(now: now) == nil) // friends first need the newest place
        box.delivered(box.next(now: now)!)
        var parts: [Int] = []
        while let p = box.nextLate(now: now) { #expect(box.nextLate(now: now) == nil); parts.append(p.count); box.deliveredLate(p) }
        #expect(parts == [200, 200, 32]) // 18 points are older than a day
    }
    @Test func turningOffForgetsEverything() {
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        let sent = box.next(now: t0)!
        box.add(pt(100, at: 60), staleAfter: stale)
        box.setSharing(false)
        box.failed(sent, now: t0) // the answer came after the switch
        box.add(pt(200, at: 120), staleAfter: stale)
        #expect(box.waiting == nil && box.lastSent == nil && box.late.isEmpty)
        #expect(box.next(now: t0.addingTimeInterval(900)) == nil)
    }
    @Test func turningOnSendsSamePlaceAgain() { // the server deleted the point
        var box = Outbox(sharing: true)
        box.add(pt(), staleAfter: stale)
        box.delivered(box.next(now: t0)!)
        box.setSharing(false)
        box.setSharing(true)
        box.add(pt(at: 30), staleAfter: stale)
        #expect(box.next(now: t0) == pt(at: 30))
    }
}

@Suite struct SocialTests {
    func invite(used: Int = 0, pending: Int = 0, friends: Int = 0, premium: Bool = false) -> InviteDecision {
        .make(used: used, pending: pending, friends: friends, premium: premium, settings: settings)
    }
    @Test func limits() {
        #expect(invite() == .allowed)
        #expect(invite(used: 1) == .showPaywall)
        #expect(invite(pending: 1) == .codePending)
        #expect(invite(used: 1, premium: true) == .allowed)
        #expect(invite(used: 20, premium: true) == .tooManyFriends) // paying again would not help
        #expect(invite(friends: 100, premium: true) == .tooManyFriends)
        #expect(invite(friends: 5) == .allowed) // accepted invitations do not use up the free one
    }
    @Test func codes() {
        #expect(InviteCode(" 7k2m 9qxd ")?.text == "7K2M9QXD")
        #expect(InviteCode.find(in: "Добавь меня на карту в «Рядом». Мой код: 7K2M9QXD.")?.text == "7K2M9QXD")
        #expect(InviteCode.find(in: "My code: 7K2M-9QXD")?.text == "7K2M9QXD") // sent by an older version
        #expect(InviteCode.find(in: "no code here, only well-known words between us, daughter") == nil)
        #expect(InviteCode("7K2M-9QX") == nil)
        #expect(InviteCode("7K2M-9QX0") == nil)
        #expect(InviteCode("7К2М-9QXD") == nil) // Cyrillic К and М
        #expect(InviteCode.format("7k2m") == "7K2M")
        #expect(InviteCode.format("7k2m9") == "7K2M9")
        #expect(InviteCode.format("7k2m-9qxdzz") == "7K2M9QXD")
    }
    @Test func visibility() {
        let shown = Friend(id: "a", name: "A", iShare: true), hidden = Friend(id: "b", name: "B", iShare: false)
        #expect(Visibility.mine(sharing: true, permission: true).seen(by: shown))
        #expect(!Visibility.mine(sharing: true, permission: true).seen(by: hidden))
        #expect(!Visibility.mine(sharing: false, permission: true).seen(by: shown))
        #expect(Visibility.mine(sharing: true, permission: false) == .noPermission)
    }
    @Test func friendGrowsOld() {
        var f = Friend(id: "a", name: "A", iShare: true, location: pt())
        #expect(f.state(now: t0.addingTimeInterval(stale), staleAfter: stale) == .live)
        #expect(f.state(now: t0.addingTimeInterval(stale + 1), staleAfter: stale) == .stale)
        f.location = nil
        #expect(f.state(now: t0, staleAfter: stale) == .noLocation)
    }
}

@Suite struct ContractTests {
    @Test func readsServerFriend() throws {
        let json = #"{"id":"1","name":"A","has_avatar":true,"i_share":false,"state":"live","location":{"lat":1.5,"lon":2,"accuracy":8,"approximate":false,"captured_at":"2026-12-22T10:00:00.123456Z"}}"#
        let f = try API.decoder().decode(Friend.self, from: Data(json.utf8))
        #expect(f.hasAvatar && !f.iShare)
        let whole = try #require(API.parse("2026-12-22T10:00:00Z"))
        #expect(abs(f.location!.capturedAt.timeIntervalSince(whole) - 0.123456) < 0.001)
        #expect(API.parse("yesterday") == nil)
    }
    @Test func readsFriendWithoutLocation() throws {
        let f = try API.decoder().decode(Friend.self, from: Data(#"{"id":"1","name":"","has_avatar":false,"i_share":true,"state":"no_location","location":null}"#.utf8))
        #expect(f.location == nil)
    }
    @Test func pointSurvivesRoundTrip() throws {
        let data = try API.encoder().encode(pt())
        #expect(String(decoding: data, as: UTF8.self).contains("captured_at"))
        #expect(try API.decoder().decode(Point.self, from: data) == pt())
    }
    /// The real file of the server: a renamed field must break this test.
    @Test func readsServerSettings() throws {
        let file = URL(filePath: #filePath).appending(path: "../../../../../server/settings.json").standardized
        let s = try API.decoder().decode(Settings.self, from: Data(contentsOf: file))
        #expect(s.plans.contains(s.defaultPlan) && s.freeInvites > 0 && s.staleAfter > 0)
    }
}
