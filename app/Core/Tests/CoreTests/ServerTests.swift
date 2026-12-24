import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import Core

/// The same code against the real server in test mode. Runs only when SERVER_URL is set: `test.ps1 -Server`.
private let address = ProcessInfo.processInfo.environment["SERVER_URL"]

private struct RealServer: Transport {
    func send(_ r: Request) async throws -> Response {
        var u = URLRequest(url: URL(string: address! + r.path)!)
        u.httpMethod = r.method
        u.httpBody = r.body
        if let t = r.token { u.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        let (data, res) = try await URLSession.shared.data(for: u)
        return Response(status: (res as! HTTPURLResponse).statusCode, body: data)
    }
    func live(token: String) -> AsyncThrowingStream<Signal, any Error> { AsyncThrowingStream { _ in } }
}

@MainActor @Suite(.enabled(if: address != nil)) struct ServerTests {
    private func person(_ name: String) async throws -> Session {
        let s = Session(transport: RealServer(), vault: MemoryVault(), trail: MemoryVault())
        await s.start()
        await s.setPermission(true)
        try await s.signInForTest(provider: "apple", account: UUID().uuidString, name: name)
        return s
    }

    @Test func twoPeopleMeetAndPart() async throws {
        let anna = try await person("Anna"), max = try await person("Max")
        #expect(anna.me?.name == "Anna" && anna.settings.maxFriends > 1)
        await anna.moved(to: Point(lat: 10, lon: 20, accuracy: 8, capturedAt: .now))
        await max.moved(to: Point(lat: 10.01, lon: 20, accuracy: 8, capturedAt: .now))

        guard case .code(let invite) = try await anna.myInvite() else { Issue.record("no code"); return }
        try await max.open(#require(InviteCode(invite.code ?? "")))
        let incoming = try #require(max.incoming)
        #expect(incoming.name == "Anna")
        let annaID = try await max.accept(incoming, share: false)
        #expect(max.friends.first?.location?.lat == 10)

        try await anna.loadFriends()
        let friend = try #require(anna.friends.first)
        #expect(friend.name == "Max" && friend.location == nil) // Max chose not to be seen
        try await max.setShare(true, with: annaID)
        try await anna.loadFriends()
        #expect(anna.friends.first?.location?.lat == 10.01)

        try await max.setSharing(false)
        try await anna.loadFriends()
        #expect(anna.friends.first?.location == nil)

        try await max.setSharing(true)
        #expect(try await anna.path(of: friend.id) == .paywall)
        anna.market = ("KZ", "ru")
        await anna.loadShop()
        #expect(anna.shop?.currency == "KZT" && anna.shop?.plans.isEmpty == false && anna.offer() == "first_friend")
        try await anna.buyForTest(plan: "week", trigger: "history")
        #expect(anna.me?.premium == true && anna.offer() == nil)
        for lat in [10.01, 10.02, 10.03] { await max.moved(to: Point(lat: lat, lon: 20, accuracy: 8, capturedAt: .now)) }
        guard case .path(let day) = try await anna.path(of: friend.id) else { Issue.record("no path"); return }
        #expect(!day.points.isEmpty && day.points.allSatisfy { $0.lon == 20 }) // quick steps are thinned out before sending
        guard case .code = try await anna.myInvite() else { Issue.record("premium did not help"); return }

        try await anna.save(name: "Anna B", email: "")
        try await anna.ask(friend.id)
        await #expect(throws: APIError(status: 429, code: "too_many_requests")) { try await anna.ask(friend.id) }
        try await anna.block(friend.id)
        #expect(try await anna.blocked().map(\.name) == ["Max"] && anna.friends.isEmpty)
        try await max.loadFriends()
        #expect(max.friends.isEmpty)

        try await anna.deleteAccount()
        try await max.deleteAccount()
        #expect(anna.phase == .signedOut)
    }
}
