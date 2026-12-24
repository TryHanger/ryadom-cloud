#if DEBUG
import Core
import Foundation
import UIKit

/// A server in memory with invented people, for UI tests and screenshots: `-demo`. Not in the release build.
enum Demo {
    static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }
    static var russian: Bool { Locale.current.language.languageCode?.identifier == "ru" }
    static var myName: String { russian ? "Никита" : "Nikita" }
    static let me = point(0, 0)
    /// `-myPhoto`: I have a photo too.
    static var myPhoto: Bool { ProcessInfo.processInfo.arguments.contains("-myPhoto") }
    static func photo(_ id: String) -> Data? {
        ["0000": "anya", "0001": "max", "0005": "olya", "me": "timur"][id].flatMap { UIImage(named: "portrait-" + $0) }?.jpegData(compressionQuality: 0.9)
    }
    @MainActor static var places: [String: String] {
        [PlaceNames.key(anna): russian ? "Садовая улица, 8" : "8 Garden Street", PlaceNames.key(stops[0]): russian ? "Садовая улица, 2" : "2 Garden Street", PlaceNames.key(stops[1]): russian ? "Парковая, 5" : "5 Park Road", PlaceNames.key(max): russian ? "Лесной проспект, 14" : "14 Forest Avenue", PlaceNames.key(kate): russian ? "Портовая, 21" : "21 Harbor Road"]
    }
    static let stops = [point(-640, 200, hoursAgo: 7.5), point(120, 660, hoursAgo: 4)]
    static let anna = point(620, 900, battery: 82), max = point(-700, 520, hoursAgo: 5, battery: 9), kate = point(-380, 760, battery: 45, charging: true)

    /// Metres north and east of a made-up home.
    static func point(_ north: Double, _ east: Double, hoursAgo: Double = 0, battery: Int? = nil, charging: Bool = false) -> Point {
        Point(lat: 43.238 + north / 111_195, lon: 76.889 + east / 81_000, accuracy: 8, capturedAt: .now.addingTimeInterval(-hoursAgo * 3600), battery: battery, charging: charging)
    }

    /// The same words as in server/remote.json.
    static var shop: String {
        func t(_ en: String, _ ru: String) -> String { russian ? ru : en }
        let features = [("search", t("Search by phone number", "Поиск по номеру телефона"), true), ("history", t("Location history", "История перемещений"), true), ("friends", t("Up to 100 friends", "До 100 друзей"), true), ("live", t("Friends’ live location", "Друзья на карте вживую"), false), ("battery", t("Friends’ battery level", "Заряд телефона друзей"), false)]
            .map { #"{"key":"\#($0.0)","title":"\#($0.1)","soon":false,"listed":\#($0.2)}"# }.joined(separator: ",")
        let more = t("Unlock more with Premium", "Откройте больше с Premium")
        let screens = [("onboarding", "search", more), ("onboarding_love", "search", t("Stay close to the one you love", "Будьте ближе к любимому человеку")), ("onboarding_family", "search", t("Your whole family on one map", "Вся семья на одной карте")), ("onboarding_friends", "search", t("All your friends on one map", "Все друзья на одной карте")), ("onboarding_far", "search", t("Family feels close, even far away", "Родные рядом, даже если далеко")), ("friend_limit", "friends", t("Bring everyone together", "Соберите всех своих")), ("search", "search", t("Find a person by number", "Найдите человека по номеру")), ("history", "history", t("Your friend’s whole day in one line", "Весь день друга одной линией")), ("settings", "search", more)]
            .map { #"{"trigger":"\#($0.0)","feature":"\#($0.1)","title":"\#($0.2)","text":""}"# }.joined(separator: ",")
        return #"{"currency":"\#(russian ? "KZT" : "USD")","default_plan":"year","expired":false,"offer_ends_at":\#(russian ? "\"" + Date.now.addingTimeInterval(170_000).ISO8601Format() + "\"" : "null"),"plans":[{"id":"week","price":\#(russian ? 49900 : 99),"then":\#(russian ? 249000 : 499),"save_percent":0,"limited":false},{"id":"year","price":\#(russian ? 1999000 : 3999),"save_percent":84,"limited":false},{"id":"life","price":\#(russian ? 3499000 : 6999),\#(russian ? #""instead":4499000,"save_percent":22,"limited":true"# : #""save_percent":0,"limited":false"#)}],"features":[\#(features)],"screens":[\#(screens)],"rules":{"pause_hours":48,"refusals":3,"long_pause_days":7,"days":[1,3,7,14,28]}}"#
    }

    /// `-alone`: no friends yet. `-offline`: the connection breaks some seconds after the start.
    static var alone: Bool { ProcessInfo.processInfo.arguments.contains("-alone") }
    static var offline: Bool { ProcessInfo.processInfo.arguments.contains("-offline") }
    static let started = Date.now

    final class Memory: Vault, @unchecked Sendable {
        private let lock = NSLock()
        private var d: [String: Data] = [:]
        func read(_ key: String) -> Data? { lock.withLock { d[key] } }
        func write(_ key: String, _ value: Data?) { lock.withLock { d[key] = value } }
    }

    actor Server: Transport {
        private var sharing = true, phoneSearch = false, premium = false, name = "", codes: [String] = []
        private var friends = alone ? [] : [
            Friend(id: "0000", name: russian ? "Аня" : "Anna", hasAvatar: true, iShare: true, location: anna),
            Friend(id: "0001", name: russian ? "Максим" : "Max", hasAvatar: true, iShare: true, location: Demo.max),
            Friend(id: "0004", name: russian ? "Лиза" : "Lisa", iShare: false),
        ]

        private struct Body: Decodable { var name: String?, sharing: Bool?, share: Bool?, phone_search: Bool?, phone: String? }
        private struct List: Encodable { var friends: [Friend] }

        func send(_ r: Request) async throws -> Response {
            let body = r.body.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
            func json(_ s: String) -> Response { Response(status: 200, body: Data(s.utf8)) }
            func fail(_ status: Int, _ code: String) -> Response { Response(status: status, body: Data(#"{"error":"\#(code)"}"#.utf8)) }
            var profile: Response {
                json(#"{"id":"me","name":"\#(name)","email":null,"has_avatar":\#(myPhoto),"sharing":\#(sharing),"premium":\#(premium),"premium_until":\#(premium ? #""2027-12-23T09:00:00Z""# : "null"),"phone":"+77010000000","phone_search":\#(phoneSearch),"invites_used":5,"invites_limit":5}"#)
            }
            let parts = r.path.prefix { $0 != "?" }.split(separator: "/").map(String.init)
            switch (r.method, parts.dropFirst().first ?? "") {
            case ("GET", "config"): return json(#"{"free_invites":5,"premium_invites":100,"max_friends":100,"stale_after_minutes":180,"plans":["week","year","life"],"default_plan":"year"}"#)
            case ("GET", "paywall"): return json(Demo.shop)
            case ("GET", "friends") where parts.last == "path":
                guard premium else { return fail(402, "premium_required") }
                let steps = [(-900.0, -200.0, 8.5), (-700, -150, 8.3), (-640, 200, 8.1), (-640, 200, 5), (-300, 260, 4.9), (-250, 620, 4.6), (120, 660, 4.4), (120, 660, 2), (330, 330, 1.5), (520, 560, 1.2), (620, 900, 0.8)].map { Demo.point($0.0, $0.1, hoursAgo: $0.2) }
                let day = [("way", 0, 2, 780, "walk"), ("stay", 2, 3, 0, ""), ("way", 3, 6, 1100, "car"), ("stay", 6, 7, 0, ""), ("gap", 7, 8, 0, ""), ("way", 8, 10, 650, ""), ("stay", 10, 10, 0, "")].map { kind, a, b, way, move -> String in
                    let places = steps[a...b].map { "[\($0.lat),\($0.lon)]" }.joined(separator: ",")
                    let road = move == "car" ? #","road":[\#(places)]"# : ""
                    return #"{"kind":"\#(kind)","from":"\#(steps[a].capturedAt.ISO8601Format())","to":\#(b > a ? "\"" + steps[b].capturedAt.ISO8601Format() + "\"" : "null"),"lat":\#(steps[a].lat),"lon":\#(steps[a].lon),"metres":\#(way),"move":\#(move.isEmpty ? "null" : "\"" + move + "\""),"first":\#(a),"last":\#(b)\#(road)}"#
                }.joined(separator: ",")
                return json(#"{"points":["# + steps.map { #"{"lat":\#($0.lat),"lon":\#($0.lon),"at":"\#($0.capturedAt.ISO8601Format())"}"# }.joined(separator: ",") + #"],"day":["# + day + "]}")
            case ("POST", "auth") where parts.last == "start" || parts.last == "logout": return Response(status: 204)
            case ("POST", "login"), ("POST", "auth"):
                name = body?.name ?? ""
                return json(#"{"access_token":"a","refresh_token":"r","new_user":true}"#)
            case ("PATCH", "me"):
                name = body?.name ?? name
                sharing = body?.sharing ?? sharing
                phoneSearch = body?.phone_search ?? phoneSearch
                return profile
            case ("GET", "me"): return profile
            case ("GET", "users"): return Response(status: 200, body: Demo.photo(parts[2]) ?? Data())
            case ("POST", "premium"): premium = true; return profile
            case ("GET", "friends"): return Response(status: 200, body: try API.encoder().encode(List(friends: friends)))
            case ("PATCH", "friends"):
                if let i = friends.firstIndex(where: { $0.id == parts[2] }) { friends[i].iShare = body?.share ?? true }
                return Response(status: 204)
            case ("DELETE", "friends"), ("PUT", "blocks"): friends.removeAll { $0.id == parts[2] }; return Response(status: 204)
            case ("GET", "blocks"): return json(#"{"blocks":[]}"#)
            case ("GET", "phone-requests"): return json(#"{"requests":[]}"#)
            case ("GET", "phone-views"): return json(#"{"views":[{"id":"0005","name":"\#(russian ? "Катя" : "Kate")","at":"2026-12-23T09:20:00Z"}]}"#)
            case ("POST", "phone-search"):
                guard premium else { return fail(402, "premium_required") }
                // one invented number allows search, the others get a request
                guard body?.phone?.filter(\.isNumber) == "77011112233" else { return json(#"{"person":null}"#) }
                return Response(status: 200, body: try API.encoder().encode(["person": Found(id: "0005", name: russian ? "Катя" : "Kate", location: kate)]))
            case ("GET", "invites"): return json(#"{"invites":[]}"#)
            case ("POST", "invites"):
                if parts.last == "preview" { return json(#"{"name":"\#(russian ? "Катя" : "Kate")","avatar":"\#(Demo.photo("0005")?.base64EncodedString() ?? "")"}"#) }
                if parts.last == "accept" {
                    friends.append(Friend(id: "0005", name: russian ? "Катя" : "Kate", hasAvatar: true, iShare: body?.share ?? false, location: kate))
                    return json(#"{"friend_id":"0005"}"#)
                }
                return premium || alone ? json(#"{"id":"i","code":"7K2M9QXD","expires_at":"2099-01-01T00:00:00Z"}"#) : fail(402, "premium_required")
            default: return Response(status: 204)
            }
        }

        nonisolated func live(token: String) -> AsyncThrowingStream<Signal, any Error> {
            AsyncThrowingStream { c in
                let left = 14 + Demo.started.timeIntervalSinceNow
                if !offline || left > 0 { c.yield(.opened) }
                if offline { Task { try? await Task.sleep(for: .seconds(Swift.max(0, left))); c.finish(throwing: URLError(.notConnectedToInternet)) } }
            }
        }
    }
}
#endif
