import Foundation

public struct Request: Equatable, Sendable {
    public var method: String
    public var path: String
    public var body: Data?
    public var token: String?
}

public struct Response: Sendable {
    public var status: Int
    public var body: Data
    public init(status: Int, body: Data = Data()) {
        self.status = status
        self.body = body
    }
}

/// What the live channel says. `opened` comes first: only then is the friends list worth reading, or events get lost.
public enum Signal: Sendable { case opened, message(Data) }

/// The network. The app uses URLSession, tests and the demo answer from memory.
public protocol Transport: Sendable {
    func send(_ request: Request) async throws -> Response
    func live(token: String) -> AsyncThrowingStream<Signal, any Error>
}

/// Small secrets. The app keeps them in Keychain.
public protocol Vault: Sendable {
    func read(_ key: String) -> Data?
    func write(_ key: String, _ value: Data?)
}

public struct Tokens: Codable, Equatable, Sendable {
    public var access: String
    public var refresh: String
    public var newUser: Bool?

    enum CodingKeys: String, CodingKey {
        case access = "access_token", refresh = "refresh_token", newUser = "new_user"
    }
}

public struct APIError: Error, Equatable, Sendable {
    public var status: Int
    public var code: String
    public init(status: Int, code: String) {
        self.status = status
        self.code = code
    }
    /// The same request will never be taken, trying again is useless.
    var isFinal: Bool { (400..<500).contains(status) && status != 429 && status != 401 }
}

public struct Empty: Codable, Sendable { public init() {} }

/// Talks to the server and keeps the session alive: an expired token is renewed once, whoever asked first.
public actor Client {
    private let transport: any Transport
    private let vault: any Vault
    private var tokens: Tokens?
    private var refreshing: Task<Void, any Error>?

    public init(transport: any Transport, vault: any Vault) {
        self.transport = transport
        self.vault = vault
        tokens = vault.read("tokens").flatMap { try? JSONDecoder().decode(Tokens.self, from: $0) }
    }

    public var isSignedIn: Bool { tokens != nil }

    public func setTokens(_ t: Tokens?) {
        tokens = t
        vault.write("tokens", t.flatMap { try? JSONEncoder().encode($0) })
    }

    public func live() -> AsyncThrowingStream<Signal, any Error>? {
        tokens.map { transport.live(token: $0.access) }
    }

    public func call<T: Decodable & Sendable>(_ method: String, _ path: String, _ body: (any Encodable & Sendable)? = nil) async throws -> T {
        let data = try await raw(method, path, body.map { try API.encoder().encode($0) })
        if let empty = Empty() as? T { return empty }
        return try API.decoder().decode(T.self, from: data)
    }

    public func raw(_ method: String, _ path: String, _ body: Data? = nil) async throws -> Data {
        let used = tokens
        var res = try await transport.send(Request(method: method, path: path, body: body, token: used?.access))
        if res.status == 401, let used {
            // someone else may have renewed it while this request was on its way
            if tokens?.access == used.access { try await refresh() }
            guard let now = tokens else { throw APIError(status: 401, code: "unauthorized") }
            res = try await transport.send(Request(method: method, path: path, body: body, token: now.access))
        }
        guard (200..<300).contains(res.status) else {
            struct Failure: Decodable { var error: String }
            throw APIError(status: res.status, code: (try? JSONDecoder().decode(Failure.self, from: res.body))?.error ?? "error")
        }
        return res.body
    }

    private func refresh() async throws {
        if let refreshing { return try await refreshing.value }
        let task = Task { try await renew() }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private func renew() async throws {
        guard let old = tokens else { return }
        let body = try JSONEncoder().encode(["refresh_token": old.refresh])
        let res = try await transport.send(Request(method: "POST", path: "/v1/auth/refresh", body: body, token: nil))
        guard tokens?.refresh == old.refresh else { return } // signed out meanwhile: do not bring the session back
        if res.status == 200 {
            setTokens(try JSONDecoder().decode(Tokens.self, from: res.body))
        } else if res.status == 401 {
            setTokens(nil)
        } else {
            // the server is unwell, that is no reason to sign the person out
            throw APIError(status: res.status, code: "error")
        }
    }
}
