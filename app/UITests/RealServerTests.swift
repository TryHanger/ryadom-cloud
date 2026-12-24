import CoreLocation
import XCTest

/// The app with its real network, Keychain and location against our server next to the simulator. Run by the "Real server" step only.
final class RealServerTests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:8080")!

    @MainActor private func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, token: String? = nil) async throws -> [String: Any] {
        var r = URLRequest(url: base.appending(path: path))
        r.httpMethod = method
        r.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, res) = try await URLSession.shared.data(for: r)
        XCTAssertTrue((200..<300).contains((res as! HTTPURLResponse).statusCode), "\(method) \(path): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Stops the test: in an async test a failed assertion alone lets it run on.
    @MainActor private func need(_ e: XCUIElement, _ seconds: TimeInterval, line: UInt = #line) throws {
        _ = try XCTUnwrap(e.waitForExistence(timeout: seconds) ? e : nil, "\(e) is missing", line: line)
    }

    /// First launch, then a friend's code on the map. The friend is only a script.
    @MainActor private func meet() async throws -> (app: XCUIApplication, kate: String, point: [String: Any]) {
        continueAfterFailure = false
        let kate = try await call("POST", "/dev/login", ["provider": "google", "account": UUID().uuidString, "name": "Kate"])["access_token"] as! String
        let point: [String: Any] = ["lat": 43.242, "lon": 76.895, "accuracy": 8, "approximate": false, "battery": 37, "charging": false, "captured_at": ISO8601DateFormatter().string(from: .now)]
        _ = try await call("PUT", "/v1/me/location", point, token: kate)
        let code = try await call("POST", "/v1/invites", ["share": true], token: kate)["code"] as! String

        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-noOffers"]
        app.launch()
        for _ in 0..<3 {
            try need(app.buttons["Next"], 10)
            app.buttons["Next"].tap()
            try await Task.sleep(for: .seconds(1)) // the page has slid in
        }
        try need(app.buttons["later"], 10)
        app.buttons["later"].tap()
        try need(app.buttons["Sign in with Apple"], 5)
        app.buttons["Sign in with Apple"].tap()
        try need(app.textFields["name"], 10)
        app.textFields["name"].tap(); app.textFields["name"].typeText("Nick"); app.buttons["Next"].tap()
        try need(app.buttons["Continue"], 10)
        app.buttons["Continue"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        try need(system, 10)
        system.tap()

        try need(app.buttons["I have a friend’s code"], 15)
        app.buttons["I have a friend’s code"].tap()
        try need(app.textFields["code"], 5)
        app.textFields["code"].tap(); app.textFields["code"].typeText(code) // the last letter opens it
        try need(app.buttons["Accept"], 15)
        app.buttons["Accept"].tap()
        try need(app.buttons["manage"], 10)
        return (app, kate, point)
    }

    @MainActor func testMeetFriendAndMove() async throws {
        let (app, kate, point) = try await meet()

        // my point went to the server by itself
        var mine: [String: Any]?
        for _ in 0..<20 where mine == nil {
            let list = try await call("GET", "/v1/friends", token: kate)["friends"] as? [[String: Any]]
            mine = list?.first?["location"] as? [String: Any]
            if mine == nil { try await Task.sleep(for: .seconds(1)) }
        }
        XCTAssertEqual(try XCTUnwrap(mine?["lat"] as? Double), 43.238, accuracy: 0.01)

        let battery = app.descendants(matching: .any).matching(identifier: "battery").firstMatch
        try need(battery, 5)
        XCTAssertEqual(battery.label, "Battery 37%")

        // the friend hides, and the open app learns it over the live channel
        _ = try await call("PATCH", "/v1/me", ["sharing": false], token: kate)
        try need(app.staticTexts["Location unavailable"], 10)
        XCTAssertFalse(battery.exists, "the battery goes away together with the place")
        // and comes back
        _ = try await call("PATCH", "/v1/me", ["sharing": true], token: kate)
        _ = try await call("PUT", "/v1/me/location", point, token: kate)
        try need(app.buttons["Show on map"], 10)
        // asks for my location: a banner appears
        let me = try await call("GET", "/v1/friends", token: kate)["friends"] as! [[String: Any]]
        _ = try await call("POST", "/v1/friends/\(me[0]["id"]!)/ask", token: kate)
        try need(app.staticTexts["Kate asks where you are"], 10)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "real-01-asked"; a.lifetime = .keepAlways; add(a)

        // sign-in survives a restart: it lives in Keychain
        app.terminate(); app.launch()
        try need(app.buttons["friend"], 15)
        app.buttons["visibility"].tap()
        try need(app.buttons["You’re hidden"], 10)
        let after = try await call("GET", "/v1/friends", token: kate)["friends"] as! [[String: Any]]
        XCTAssertTrue(after[0]["location"] is NSNull)
    }

    private var lat = 43.238
    @MainActor private func put(_ metres: Double = 0, speed: Double) {
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(coordinate: .init(latitude: lat + metres / 111_195, longitude: 76.889), altitude: 700, horizontalAccuracy: 8, verticalAccuracy: 8, course: 0, speed: speed, timestamp: .now))
    }
    @MainActor private func seen(by kate: String) async throws -> Double? {
        let list = try await call("GET", "/v1/friends", token: kate)["friends"] as? [[String: Any]]
        return (list?.first?["location"] as? [String: Any])?["lat"] as? Double
    }

    /// A friend, and "Always" is allowed.
    @MainActor private func always() async throws -> (app: XCUIApplication, kate: String) {
        let (app, kate, _) = try await meet()
        app.buttons["close"].tap()
        app.buttons["settings"].tap()
        let access = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Location access'")).firstMatch
        try need(access, 5); access.tap()
        try need(app.alerts.buttons["Continue"], 5); app.alerts.buttons["Continue"].tap()
        let always = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Change to Always Allow"]
        try need(always, 10); always.tap()
        try need(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Location access' AND label CONTAINS 'Always'")).firstMatch, 10)
        app.navigationBars.buttons.firstMatch.tap()
        continueAfterFailure = true // the measurements are wanted in any case
        return (app, kate)
    }

    @MainActor private func journal(_ app: XCUIApplication, _ name: String) throws {
        try need(app.buttons["settings"], 15); app.buttons["settings"].tap()
        let page = app.buttons["Test journal"]
        for _ in 0..<4 where !page.isHittable { app.swipeUp() }
        page.tap()
        try need(app.buttons["Send the journal"], 5)
        for line in app.staticTexts.matching(NSPredicate(format: "label CONTAINS ' · '")).allElementsBoundByIndex.prefix(45) { print("JOURNAL \(name) \(line.label)") }
    }

    /// The friend must see a walk without the app being opened. 240 metres is less than iOS calls a significant move.
    /// An app that is not running at all is started by iOS only after about 300 metres, so that walk is longer.
    /// Small steps, and readings go on after the stop as on a real phone: iOS decides about the circle only after about 20 seconds outside.
    @MainActor private func walk(_ name: String, _ metres: Double, _ app: XCUIApplication, _ kate: String) async throws {
        for i in 0..<10 { put(Double(i % 2), speed: 0); try await Task.sleep(for: .seconds(3)) }
        let from = Date.now
        var behind = Double.infinity, gone = 0.0, wobble = 0.0, worst = 0.0
        while gone < metres || behind > 130, Date.now.timeIntervalSince(from) < 180 {
            if gone < metres { gone += 20 } else { wobble = wobble == 0 ? 2 : 0 }
            put(gone + wobble, speed: gone < metres ? 1.4 : 0)
            try await Task.sleep(for: .seconds(4))
            if let at = try await seen(by: kate) { behind = (lat - at) * 111_195 + gone }
            worst = max(worst, behind)
        }
        print("DRIVE walk, \(name), from \(from.formatted(.iso8601)): went \(Int(gone)) m, at worst \(Int(worst)) m behind, at the end \(Int(behind)) m after \(Int(Date.now.timeIntervalSince(from))) s")
        XCTAssertLessThan(behind, 130, name)
        app.activate()
        try journal(app, name)
    }

    @MainActor func testWalkOnHomeScreen() async throws {
        let (app, kate) = try await always()
        XCUIDevice.shared.press(.home)
        for _ in 0..<30 where app.state == .runningForeground { try await Task.sleep(for: .seconds(1)) } // a slow Mac folds it late
        XCTAssertNotEqual(app.state, .runningForeground)
        try await walk("home screen", 240, app, kate)
    }

    @MainActor func testWalkClosed() async throws {
        let (app, kate) = try await always()
        app.terminate()
        try await walk("closed", 600, app, kate)
    }

    /// A drive: 6 km in steps of 300 metres. With the app open the friend must see it. How iOS wakes a closed app is only measured:
    /// the simulator is not a phone, the answer comes from a real iPhone.
    @MainActor func testDrive() async throws {
        let (app, kate) = try await always()
        /// Returns how far behind the friend's map is after the drive, in metres, and how many different points it showed.
        @MainActor func drive(_ name: String, steps: Int, pause: Double) async throws -> (behind: Double, points: Int) {
            var points: Set<Double> = []
            for _ in 0..<steps {
                lat += 0.0027 // 300 m
                put(speed: 20)
                try await Task.sleep(for: .seconds(pause))
                if let at = try await seen(by: kate) { points.insert(at) }
            }
            let result = (behind: (lat - (points.max() ?? 0)) * 111_195, points: points.count)
            print("DRIVE \(name): \(steps) steps, friend saw \(result.points) points, behind \(Int(result.behind)) m")
            return result
        }

        let open = try await drive("open", steps: 5, pause: 6)
        XCTAssertLessThan(open.behind, 350)
        XCTAssertGreaterThanOrEqual(open.points, 3)
        XCUIDevice.shared.press(.home)
        _ = try await drive("home screen", steps: 8, pause: 5)
        app.terminate()
        _ = try await drive("closed", steps: 8, pause: 5)

        app.launch()
        try journal(app, "drive")
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "real-02-journal"; a.lifetime = .keepAlways; add(a)
    }
}
