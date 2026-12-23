import CoreLocation
import XCTest

/// Audit only, not a part of the product: walks the unchanged app against a throw-away local server with invented people and takes pictures.
final class AuditTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private let base = URL(string: "http://127.0.0.1:8080")!
    private var lang = "ru"
    @MainActor private lazy var ru: [String: String] = {
        let raw = (try? Data(contentsOf: URL(fileURLWithPath: (env["REPO"] ?? "") + "/app/tools/ru.json"))) ?? Data()
        return ((try? JSONSerialization.jsonObject(with: raw)) as? [String: Any])?["app"] as? [String: String] ?? [:]
    }()
    @MainActor private func t(_ key: String) -> String { lang == "ru" ? ru[key] ?? key : key }

    // MARK: server
    @MainActor private func api(_ method: String, _ path: String, _ body: Any? = nil, token: String? = nil, raw: Data? = nil) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: path, relativeTo: base)!)
        r.httpMethod = method
        r.httpBody = try raw ?? body.map { try JSONSerialization.data(withJSONObject: $0) }
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, res) = try await URLSession.shared.data(for: r)
        let code = (res as! HTTPURLResponse).statusCode
        if !(200..<300).contains(code) { XCTFail("\(method) \(path) -> \(code) \(String(decoding: data, as: UTF8.self))") }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    @MainActor private func person(_ name: String, _ provider: String = "google", _ account: String = UUID().uuidString, photo: String? = nil) async throws -> String {
        let t = try await api("POST", "/dev/login", ["provider": provider, "account": account, "name": name])["access_token"] as! String
        if let photo, let jpeg = try? Data(contentsOf: URL(fileURLWithPath: (env["REPO"] ?? "") + "/app/Ryadom/Assets.xcassets/portrait-\(photo).imageset/\(photo).jpg")) { _ = try await api("PUT", "/v1/me/avatar", token: t, raw: jpeg) }
        return t
    }
    @MainActor private func place(_ token: String, _ north: Double, _ east: Double, hoursAgo: Double = 0, battery: Int = 80, charging: Bool = false, approximate: Bool = false) async throws {
        _ = try await api("PUT", "/v1/me/location", ["lat": 43.238 + north / 111_195, "lon": 76.889 + east / 81_000, "accuracy": approximate ? 900 : 8, "approximate": approximate, "battery": battery, "charging": charging,
            "captured_at": ISO8601DateFormatter().string(from: .now.addingTimeInterval(-hoursAgo * 3600))], token: token)
    }
    /// `inviter` invites `guest`: counts in the inviter's free limit.
    @MainActor private func befriend(_ inviter: String, _ guest: String, share: Bool = true) async throws {
        let code = try await api("POST", "/v1/invites", ["share": true], token: inviter)["code"] as! String
        _ = try await api("POST", "/v1/invites/accept", ["code": code, "share": share], token: guest)
    }
    @MainActor private func admin(_ change: (inout [String: Any]) -> Void) async throws {
        let now = try await api("GET", "/admin/api/config", token: env["ADMIN"])
        var c = now["config"] as! [String: Any]
        change(&c)
        _ = try await api("PUT", "/admin/api/config", ["version": now["version"]!, "config": c], token: env["ADMIN"])
    }
    /// The test server prints the code instead of sending an SMS.
    @MainActor private func smsCode(_ digits: String) async throws -> String {
        for _ in 0..<20 {
            let log = (try? String(contentsOfFile: env["SERVER_LOG"] ?? "", encoding: .utf8)) ?? ""
            if let line = log.split(separator: "\n").last(where: { $0.contains("SMS (test)") && $0.contains(digits) }) { return String(line.suffix(6)) }
            try await Task.sleep(for: .seconds(0.5))
        }
        XCTFail("no SMS code in the log"); return "000000"
    }

    // MARK: app
    @MainActor private func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
    private let account = UUID().uuidString
    @MainActor private func start(_ lang: String = "ru", region: String = "KZ", dark: Bool = false, offers: Bool = false, intro: Bool = true, me: String? = nil) -> XCUIApplication {
        self.lang = lang
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-appearance", dark ? "dark" : "light", "-AppleLanguages", "(\(lang))", "-AppleLocale", "\(lang)_\(region)", "-test-account-apple", me ?? account]
        if !offers { app.launchArguments += ["-noOffers"] }
        if !intro { app.launchArguments += ["-seenIntro", "YES"] }
        app.launch()
        return app
    }
    @MainActor private func shot(_ name: String, after: Double = 1.3) {
        pause(after)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
        print("SHOT \(name)")
    }
    @MainActor @discardableResult private func tap(_ e: XCUIElement, _ seconds: TimeInterval = 8, line: UInt = #line) -> Bool {
        guard e.waitForExistence(timeout: seconds) else { XCTFail("missing \(e)", line: line); return false }
        e.tap(); return true
    }
    @MainActor private func b(_ app: XCUIApplication, _ key: String) -> XCUIElement { app.buttons[t(key)].firstMatch }
    @MainActor private func back(_ app: XCUIApplication) { tap(app.navigationBars.buttons.firstMatch) }
    @MainActor private func reach(_ app: XCUIApplication, _ e: XCUIElement) { for _ in 0..<6 where !(e.exists && e.isHittable) { app.swipeUp(velocity: .slow) } }
    @MainActor private func top(_ app: XCUIApplication) { for _ in 0..<3 { app.swipeDown(velocity: .fast) } }
    @MainActor private func friend(_ app: XCUIApplication, _ name: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "identifier == 'friend' AND label CONTAINS %@", name)).firstMatch }
    @MainActor private func system(_ label: String) -> XCUIElement { XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons[label] }
    @MainActor private func enter(_ app: XCUIApplication, allow: Bool = true) {
        tap(b(app, "Sign in with Apple")); tap(b(app, "Continue"), 15)
        tap(system(allow ? "Allow While Using App" : "Don’t Allow"), 10)
        XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 12))
    }
    @MainActor private func paywall(_ app: XCUIApplication, _ name: String) { XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 12)); shot(name); tap(app.buttons["close-offer"]); _ = app.buttons["buy"].waitForNonExistence(timeout: 5) }

    // MARK: 1. a new person: first launch, phone number, empty map, invitation
    @MainActor private func firstLaunch(_ p: String, _ language: String, _ region: String, dark: Bool, number: String) async throws {
        let app = start(language, region: region, dark: dark)
        shot("\(p)onboarding-1-people"); tap(b(app, "Next"))
        shot("\(p)onboarding-2-route-drawing", after: 2.2); shot("\(p)onboarding-2-route", after: 4); tap(b(app, "Next"))
        shot("\(p)onboarding-3-secrets", after: 6); tap(b(app, "Next"))
        shot("\(p)onboarding-4-privacy-visible"); tap(app.switches.firstMatch); shot("\(p)onboarding-4-privacy-hidden"); tap(b(app, "Next"))
        shot("\(p)onboarding-5-code"); tap(b(app, "Use code")); shot("\(p)onboarding-5-code-error"); tap(b(app, "I don’t have a code"))
        shot("\(p)auth-1-sign-in"); tap(b(app, "Terms of Use")); shot("\(p)auth-1-terms-stub", after: 0.6)
        tap(b(app, "Sign in with phone")); shot("\(p)auth-2-phone-empty")
        tap(b(app, "Get code")); shot("\(p)auth-2-phone-error")
        tap(app.textFields["phone"]); app.textFields["phone"].typeText(number); shot("\(p)auth-2-phone-filled"); tap(b(app, "Get code"))
        XCTAssertTrue(app.textFields["sms"].waitForExistence(timeout: 8)); shot("\(p)auth-3-sms-empty")
        app.textFields["sms"].typeText("000000"); shot("\(p)auth-3-sms-wrong", after: 2)
        app.textFields["sms"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6))
        app.textFields["sms"].typeText(try await smsCode(String(number.suffix(6))))
        XCTAssertTrue(app.textFields["name"].waitForExistence(timeout: 10)); shot("\(p)auth-4-name-empty")
        app.textFields["name"].typeText(language == "ru" ? "Саша" : "Alex"); shot("\(p)auth-4-name-filled"); tap(b(app, "Next"))
        XCTAssertTrue(b(app, "Continue").waitForExistence(timeout: 10)); shot("\(p)permission-1-explain"); tap(b(app, "Continue"))
        _ = system("Allow While Using App").waitForExistence(timeout: 10); shot("\(p)permission-2-system-location"); tap(system("Allow While Using App"))
        XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 12)); shot("\(p)map-empty", after: 6)

        // a wrong code of a friend
        tap(b(app, "Enter a friend’s code")); shot("\(p)code-page"); app.textFields["code"].typeText("ZZZZ2222"); shot("\(p)code-page-wrong", after: 2); back(app)
        // my invitation, and a friend who accepts it while the page is open
        tap(app.buttons["invite"]); XCTAssertTrue(app.staticTexts["my-code"].waitForExistence(timeout: 12)); shot("\(p)invite-code")
        let code = app.staticTexts["my-code"].label
        tap(b(app, "Copy code")); shot("\(p)invite-code-copied", after: 0.7)
        let kate = try await person(language == "ru" ? "Катя" : "Kate", photo: "olya")
        try await place(kate, 760, -380, battery: 45, charging: true)
        _ = try await api("POST", "/v1/invites/accept", ["code": code, "share": true], token: kate)
        shot("\(p)invite-accepted-banner", after: 2.5); shot("\(p)map-first-friend", after: 7)
        let list = try await api("GET", "/v1/friends", token: kate)["friends"] as! [[String: Any]]
        _ = try await api("POST", "/v1/friends/\(list[0]["id"]!)/ask", token: kate)
        shot("\(p)banner-asked-location", after: 1.5)
        pause(6)
        tap(app.buttons["invite"]); _ = app.staticTexts["my-code"].waitForExistence(timeout: 12)
        tap(b(app, "Share invitation")); shot("\(p)invite-share-sheet", after: 4)
    }
    @MainActor func testFirstLaunchRu() async throws { try await firstLaunch("ru-", "ru", "KZ", dark: false, number: "+77010000101") }
    @MainActor func testFirstLaunchEn() async throws { try await firstLaunch("en-", "en", "US", dark: false, number: "+12025550143") }
    @MainActor func testFirstLaunchDark() async throws { try await firstLaunch("dark-", "ru", "KZ", dark: true, number: "+77010000102") }

    /// Me with friends in every state, all five free invitations used.
    @MainActor private func seed() async throws -> (me: String, anna: String) {
        let en = lang == "en", n = { (e: String, r: String) in en ? e : r }
        let me = try await person(n("Alex", "Саша"), "apple", account)
        let anna = try await person(n("Anna", "Аня"), photo: "anya"), max = try await person(n("Max", "Максим"), photo: "max"), lisa = try await person(n("Lisa", "Лиза")), tim = try await person(n("Tim", "Тимур"), photo: "timur"), olya = try await person(n("Olivia", "Оля"), photo: "olya")
        try await befriend(me, anna); try await befriend(me, max); try await befriend(me, lisa, share: false); try await befriend(me, tim); try await befriend(me, olya)
        for (a, o) in [(-500.0, 100.0), (-420, 380), (-120, 420), (60, 640), (330, 700), (620, 900)] { try await place(anna, a, o, battery: 82); try await Task.sleep(for: .seconds(1.1)) }
        try await place(max, 520, -700, hoursAgo: 5, battery: 9)
        try await place(tim, -650, -420, battery: 45, charging: true)
        try await place(olya, -300, 1100, battery: 64, approximate: true)
        return (me, anna)
    }

    // MARK: 2. a free person with friends
    @MainActor private func free(_ p: String, _ language: String, _ region: String, dark: Bool) async throws {
        lang = language
        _ = try await seed()
        let anna = language == "ru" ? "Аня" : "Anna", max = language == "ru" ? "Максим" : "Max", lisa = language == "ru" ? "Лиза" : "Lisa", olya = language == "ru" ? "Оля" : "Olivia"
        let app = start(language, region: region, dark: dark, intro: false)
        shot("\(p)auth-0-returning"); enter(app); shot("\(p)map-friends", after: 7)
        tap(app.buttons["visibility"]); shot("\(p)map-hidden", after: 0.8); shot("\(p)map-hidden-no-toast", after: 3); tap(app.buttons["visibility"]); pause(3)
        tap(friend(app, anna)); shot("\(p)friend-live", after: 3)
        tap(app.buttons["history"]); paywall(app, "\(p)paywall-history")
        tap(app.buttons["manage"]); shot("\(p)manage")
        tap(b(app, "Remove friend")); shot("\(p)manage-remove-alert"); tap(app.alerts.buttons[t("Cancel")])
        tap(b(app, "Block")); shot("\(p)manage-block-alert"); tap(app.alerts.buttons[t("Cancel")])
        tap(b(app, "Report")); shot("\(p)manage-report-alert"); tap(app.alerts.buttons[t("Report")]); shot("\(p)manage-report-sent", after: 0.7)
        back(app); tap(app.buttons["close"])
        tap(friend(app, max)); shot("\(p)friend-stale", after: 3); tap(app.buttons["close"])
        reach(app, friend(app, lisa)); tap(friend(app, lisa)); shot("\(p)friend-no-location"); tap(b(app, "Ask to share")); shot("\(p)friend-asked", after: 0.7); pause(3)
        tap(b(app, "Ask to share")); shot("\(p)friend-asked-again", after: 0.7); tap(app.buttons["close"])
        reach(app, friend(app, olya)); tap(friend(app, olya)); shot("\(p)friend-approximate", after: 3); tap(app.buttons["close"])
        // limit of free invitations
        tap(app.buttons["invite"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 12)); shot("\(p)paywall-limit-year")
        tap(app.buttons["plan-week"]); shot("\(p)paywall-limit-week"); tap(app.buttons["plan-life"]); shot("\(p)paywall-limit-life")
        tap(app.buttons["buy"]); shot("\(p)paywall-buy-alert"); tap(app.alerts.buttons[t("Cancel")])
        tap(b(app, "Restore")); shot("\(p)paywall-restore-nothing", after: 0.9); tap(app.buttons["close-offer"])
        // search by number
        tap(app.buttons["phone-search"]); shot("\(p)search-empty"); tap(app.buttons["search"]); shot("\(p)search-error")
        app.textFields["search-number"].typeText("+77010000199"); shot("\(p)search-filled"); tap(app.buttons["search"]); paywall(app, "\(p)paywall-search"); back(app)
    }
    @MainActor private func settings(_ p: String, _ language: String, _ region: String, dark: Bool) async throws {
        lang = language
        _ = try await seed()
        let app = start(language, region: region, dark: dark, intro: false)
        enter(app)
        tap(app.buttons["settings"]); shot("\(p)settings-top")
        tap(app.buttons["subscription"]); paywall(app, "\(p)paywall-settings")
        tap(app.buttons["profile"]); shot("\(p)profile"); back(app)
        tap(app.buttons["my-number"]); shot("\(p)my-number-not-linked"); back(app)
        tap(b(app, "Notifications")); shot("\(p)notifications")
        tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", language == "ru" ? "садится телефон" : "Low battery")).firstMatch); paywall(app, "\(p)paywall-alerts"); back(app)
        reach(app, app.buttons["places"]); shot("\(p)settings-middle"); tap(app.buttons["places"]); paywall(app, "\(p)paywall-places")
        tap(app.buttons["groups"]); paywall(app, "\(p)paywall-groups")
        let look = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", t("Appearance"))).firstMatch
        reach(app, look); tap(look); shot("\(p)settings-appearance-menu"); app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.1)).tap()
        reach(app, b(app, "Delete account")); shot("\(p)settings-bottom")
        tap(b(app, "Privacy Policy")); shot("\(p)settings-policy-stub", after: 0.6); pause(2)
        tap(b(app, "Support")); shot("\(p)settings-support-stub", after: 0.6)
        tap(b(app, "Blocked people")); shot("\(p)blocked-empty"); back(app)
        reach(app, b(app, "Delete account")); tap(b(app, "Sign out")); shot("\(p)settings-sign-out-alert"); tap(app.alerts.buttons[t("Cancel")])
        tap(b(app, "Delete account")); shot("\(p)settings-delete-alert"); tap(app.alerts.buttons[t("Cancel")])
        top(app)
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", t("Location access"))).firstMatch); shot("\(p)permission-3-always-explain")
        tap(app.alerts.buttons[t("Continue")]); shot("\(p)permission-4-system-always", after: 3); tap(system("Change to Always Allow"), 6); shot("\(p)settings-always")
        // the account really goes away
        reach(app, b(app, "Delete account")); tap(b(app, "Delete account")); tap(app.alerts.buttons[t("Delete forever")]); shot("\(p)after-delete-account", after: 4)
    }
    @MainActor func testFreeRu() async throws { try await free("ru-", "ru", "KZ", dark: false) }
    @MainActor func testFreeEn() async throws { try await free("en-", "en", "US", dark: false) }
    @MainActor func testFreeDark() async throws { try await free("dark-", "ru", "KZ", dark: true) }
    @MainActor func testSettingsRu() async throws { try await settings("ru-", "ru", "KZ", dark: false) }
    @MainActor func testSettingsEn() async throws { try await settings("en-", "en", "US", dark: false) }
    @MainActor func testSettingsDark() async throws { try await settings("dark-", "ru", "KZ", dark: true) }

    // MARK: 3. Premium and search by number
    @MainActor private func premium(_ p: String, dark: Bool, mine: String, open: String) async throws {
        lang = "ru"
        let (me, anna) = try await seed()
        _ = try await api("POST", "/dev/premium", ["plan": "year"], token: me)
        // one person allows search by number
        let kate = try await person("Катя", "phone", open)
        try await place(kate, 760, -380, battery: 45)
        _ = try await api("PATCH", "/v1/me", ["phone_search": true], token: kate)
        let app = start(dark: dark, intro: false)
        enter(app); pause(3)
        tap(friend(app, "Аня")); tap(app.buttons["history"]); shot("\(p)premium-path", after: 6)
        tap(app.buttons["history"]); tap(app.buttons["close"])
        tap(friend(app, "Максим")); tap(app.buttons["history"]); shot("\(p)premium-path-none", after: 0.9); tap(app.buttons["close"])
        tap(app.buttons["invite"]); _ = app.staticTexts["my-code"].waitForExistence(timeout: 12); shot("\(p)premium-invite"); back(app)
        tap(app.buttons["phone-search"]); app.textFields["search-number"].typeText(open); tap(app.buttons["search"])
        // a slow simulator can lose a tap while the keyboard is moving
        if !app.staticTexts["found-name"].waitForExistence(timeout: 6), app.buttons["search"].exists { print("RETRY search tap"); tap(app.buttons["search"]) }
        XCTAssertTrue(app.staticTexts["found-name"].waitForExistence(timeout: 12)); shot("\(p)search-found", after: 6); back(app)
        tap(app.buttons["clear-number"]); tap(app.textFields["search-number"]); app.textFields["search-number"].typeText("+77010000999"); tap(app.buttons["search"]); shot("\(p)search-requested", after: 2.5)
        tap(b(app, "Back to map"))
        tap(app.buttons["settings"]); shot("\(p)premium-settings"); tap(app.buttons["subscription"]); shot("\(p)premium-subscription"); back(app)
        reach(app, app.buttons["places"]); tap(app.buttons["places"]); shot("\(p)premium-places-soon", after: 0.6); top(app)
        // my own number: confirm, allow, who looked
        tap(app.buttons["my-number"]); tap(app.textFields["my-phone"]); app.textFields["my-phone"].typeText(mine); tap(b(app, "Get code")); pause(2); shot("\(p)my-number-code")
        let sms = app.textFields[t("Code")]; tap(sms); sms.typeText(try await smsCode(String(mine.suffix(6)))); tap(b(app, "Confirm")); pause(2); shot("\(p)my-number-off")
        // a stranger with Premium asks while search is off
        let stranger = try await person("Игорь", photo: "timur")
        _ = try await api("POST", "/dev/premium", ["plan": "week"], token: stranger)
        _ = try await api("POST", "/v1/phone-search", ["phone": mine], token: stranger)
        back(app); back(app); shot("\(p)map-request-dot", after: 4)
        tap(app.buttons["phone-search"]); shot("\(p)search-incoming-request", after: 2); tap(b(app, "Allow")); shot("\(p)search-incoming-consent"); tap(app.alerts.buttons[t("Cancel")]); back(app)
        tap(app.buttons["settings"]); tap(app.buttons["my-number"]); tap(app.switches.firstMatch); shot("\(p)my-number-consent"); tap(app.alerts.buttons[t("Allow")]); shot("\(p)my-number-on", after: 2)
        let other = try await person("Марат")
        _ = try await api("POST", "/dev/premium", ["plan": "week"], token: other)
        try await place(anna, 640, 930); _ = try await api("PUT", "/v1/me/location", ["lat": 43.238, "lon": 76.889, "accuracy": 8, "approximate": false, "captured_at": ISO8601DateFormatter().string(from: .now)], token: me)
        _ = try await api("POST", "/v1/phone-search", ["phone": mine], token: other)
        shot("\(p)my-number-who-looked", after: 3)
        tap(b(app, "Block")); shot("\(p)my-number-block-alert"); tap(app.alerts.buttons[t("Block")]); back(app)
        reach(app, b(app, "Blocked people")); tap(b(app, "Blocked people")); shot("\(p)blocked-one", after: 2.5)
    }
    @MainActor func testPremiumRu() async throws { try await premium("ru-", dark: false, mine: "+77010000201", open: "+77010000301") }
    @MainActor func testPremiumDark() async throws { try await premium("dark-", dark: true, mine: "+77010000202", open: "+77010000302") }

    // MARK: 4. the purchase screen that opens by itself
    @MainActor func testOffers() async throws {
        lang = "ru"
        _ = try await person("Саша", "apple", account)
        var app = start(offers: true, intro: false); enter(app); let began = Date.now
        XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 20)); print("AUTO paywall onboarding, \(Int(Date.now.timeIntervalSince(began))) s after the map")
        paywall(app, "ru-paywall-auto-onboarding")
        tap(app.buttons["settings"]); reach(app, b(app, "Sign out")); tap(b(app, "Sign out")); tap(app.alerts.buttons[t("Sign out")]); shot("ru-after-sign-out", after: 3); app.terminate()

        // another person who already has a friend; no pause between the screens, so that the regular one can be seen
        try await admin { c in var r = c["rules"] as! [String: Any]; r["pause_hours"] = 0; c["rules"] = r }
        let second = UUID().uuidString, me = try await person("Саша", "apple", second), anna = try await person("Аня", photo: "anya")
        try await befriend(me, anna); try await place(anna, 620, 900)
        app = start(offers: true, intro: false, me: second); tap(b(app, "Sign in with Apple"))
        paywall(app, "ru-paywall-auto-first-friend")
        tap(app.buttons["settings"]); _ = app.buttons["profile"].waitForExistence(timeout: 5); back(app)
        paywall(app, "ru-paywall-auto-regular")
        // the subscription has ended
        _ = try await api("POST", "/dev/premium", ["plan": "week"], token: me)
        let id = try await api("GET", "/v1/me", token: me)["id"] as! String
        _ = try await api("POST", "/admin/api/testers/\(id)", ["do": "expired"], token: env["ADMIN"])
        app.terminate(); app.launch()
        paywall(app, "ru-paywall-auto-expired")
        // the two days are over
        try await admin { c in c["offer_hours"] = 0 }
        tap(app.buttons["settings"]); tap(app.buttons["subscription"]); _ = app.buttons["buy"].waitForExistence(timeout: 8); shot("ru-paywall-after-timer", after: 3)
        tap(app.buttons["buy"]); tap(app.alerts.buttons[t("Turn on for testing")]); shot("ru-paywall-after-purchase", after: 1.2)
    }

    // MARK: 5. errors. Between these steps the script stops the server
    @MainActor func testErr1SignIn() async throws {
        let first = "11111111-aaaa-4aaa-8aaa-111111111111"
        lang = "ru"
        let me = try await person("Саша", "apple", first), anna = try await person("Аня", photo: "anya")
        try await befriend(me, anna); try await place(anna, 620, 900)
        let app = start(intro: false, me: first); enter(app); pause(4)
    }
    @MainActor func testErr2ServerDown() async throws {
        let app = start(intro: false)
        shot("ru-error-start-offline", after: 0.3); shot("ru-error-map-offline", after: 7)
        tap(app.buttons["invite"]); shot("ru-error-no-connection-toast", after: 0.8)
        tap(app.buttons["settings"]); shot("ru-error-settings-offline")
        tap(app.buttons["subscription"]); shot("ru-error-paywall-loading", after: 3)
    }
    @MainActor func testErr3SignInDown() async throws {
        let app = start(intro: false)
        tap(b(app, "Sign in with Apple")); shot("ru-error-sign-in-offline", after: 0.8); pause(2)
        tap(b(app, "Sign in with phone")); app.textFields["phone"].typeText("+77010000177"); tap(b(app, "Get code")); shot("ru-error-phone-offline", after: 1.5)
    }
    @MainActor func testErr4Denied() async throws {
        lang = "ru"
        _ = try await seed()
        let app = start(intro: false); enter(app, allow: false); shot("ru-permission-denied-map", after: 6)
        tap(app.buttons["settings"]); shot("ru-permission-denied-settings")
    }
    /// The build people would get: without the DEBUG parts.
    @MainActor func testRelease() async throws {
        let app = start(intro: false)
        shot("release-auth-sign-in"); tap(b(app, "Sign in with phone")); app.textFields["phone"].typeText("+77010000166"); tap(b(app, "Get code"))
        _ = app.textFields["sms"].waitForExistence(timeout: 8); app.textFields["sms"].typeText(try await smsCode("000166"))
        _ = app.textFields["name"].waitForExistence(timeout: 8); app.textFields["name"].typeText("Саша"); tap(b(app, "Next")); tap(b(app, "Continue"), 12); tap(system("Allow While Using App"), 10)
        XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 20)); tap(app.buttons["buy"]); shot("release-buy-alert"); tap(app.alerts.buttons[t("Cancel")]); tap(app.buttons["close-offer"])
        tap(app.buttons["settings"]); reach(app, b(app, "Delete account")); shot("release-settings-bottom")
    }

    /// The page of an invitation that came to me, and the folded list.
    @MainActor private func incoming(_ p: String, dark: Bool) async throws {
        lang = "ru"
        _ = try await person("Саша", "apple", account)
        let kate = try await person("Катя", photo: "olya")
        try await place(kate, 760, -380, battery: 45)
        let code = try await api("POST", "/v1/invites", ["share": true], token: kate)["code"] as! String
        let app = start(dark: dark, intro: false); enter(app)
        tap(b(app, "Enter a friend’s code")); app.textFields["code"].typeText(code)
        XCTAssertTrue(b(app, "Accept").waitForExistence(timeout: 12)); shot("\(p)invite-incoming", after: 2)
        tap(b(app, "Accept")); shot("\(p)invite-accepted-by-me", after: 1); tap(app.buttons["close"])
        tap(b(app, "Collapse or expand the list")); shot("\(p)map-list-folded", after: 2)
    }
    @MainActor func testIncomingRu() async throws { try await incoming("ru-", dark: false) }
    @MainActor func testIncomingDark() async throws { try await incoming("dark-", dark: true) }

    /// Other sizes of the screen: only the pages with the most content.
    @MainActor private func sizes(_ p: String) async throws {
        lang = "ru"
        _ = try await seed()
        let app = start()
        shot("\(p)1-people"); tap(b(app, "Next")); shot("\(p)2-route", after: 6); tap(b(app, "Next")); shot("\(p)3-secrets", after: 6); tap(b(app, "Next")); shot("\(p)4-privacy"); tap(b(app, "Next")); shot("\(p)5-code"); tap(b(app, "I don’t have a code"))
        shot("\(p)6-sign-in"); enter(app); shot("\(p)7-map", after: 6)
        tap(friend(app, "Аня")); shot("\(p)8-friend", after: 3); tap(app.buttons["close"])
        tap(app.buttons["invite"]); _ = app.buttons["buy"].waitForExistence(timeout: 12); shot("\(p)9-paywall-top", after: 2); tap(app.buttons["plan-week"]); shot("\(p)9-paywall-week"); tap(app.buttons["close-offer"])
        tap(app.buttons["settings"]); shot("\(p)10-settings")
    }
    @MainActor func testSizeSmall() async throws { try await sizes("small-") }
    @MainActor func testSizeLarge() async throws { try await sizes("large-") }
}
