import XCTest

/// Walks through the app like a person and leaves a picture of every screen.
final class ScreensTests: XCTestCase {
    @MainActor private func launch(_ lang: String, dark: Bool = false, big: Bool = false, offers: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-seenIntro", "NO", "-appearance", dark ? "dark" : "light", "-AppleLanguages", "(\(lang))", "-AppleLocale", lang == "ru" ? "ru_RU" : "en_US"]
        if dark { app.launchArguments += ["-myPhoto"] }
        if offers { app.launchArguments += ["-offers"] }
        if big { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"] }
        app.launch()
        return app
    }

    @MainActor private func shot(_ name: String) {
        Thread.sleep(forTimeInterval: name.contains("map") ? 5 : 1.5) // animations and map tiles
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    @MainActor private func tap(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: 8), "\(e) is missing", file: file, line: line)
        e.tap()
    }

    @MainActor private func back(_ app: XCUIApplication) { tap(app.navigationBars.buttons.firstMatch) }

    /// The system gesture: a finger from the left edge of the screen.
    @MainActor private func swipeBack(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: .init(dx: 0, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .init(dx: 0.9, dy: 0.5)))
    }

    @MainActor private func drag(_ e: XCUIElement, to x: Double, _ y: Double, in app: XCUIApplication) {
        e.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .init(dx: x, dy: y)))
    }

    @MainActor private func gone(_ e: XCUIElement, line: UInt = #line) { XCTAssertTrue(e.waitForNonExistence(timeout: 5), "\(e) stayed", line: line) }

    /// Everything a finger does without buttons.
    @MainActor func testGestures() {
        let app = launch("en")
        tap(app.buttons["Next"])
        XCTAssertTrue(app.staticTexts["Your friend’s whole day in one line"].waitForExistence(timeout: 5))
        swipeBack(app)
        XCTAssertTrue(app.staticTexts["Find out where your people are"].waitForExistence(timeout: 5)); gone(app.staticTexts["Your friend’s whole day in one line"])
        toMap(app, "Next", "I don’t have a code", "Sign in with Apple", "Continue")

        // two pages deep and back to the map
        tap(app.buttons["settings"]); tap(app.buttons["profile"])
        XCTAssertTrue(app.textFields["name"].waitForExistence(timeout: 5))
        swipeBack(app); gone(app.textFields["name"]); XCTAssertTrue(app.buttons["profile"].isHittable)
        swipeBack(app); gone(app.buttons["profile"]); XCTAssertTrue(app.buttons["settings"].isHittable)

        // the friend's card: open by the pin, close by a swipe down and by a tap on the empty map
        let friend = app.buttons.matching(identifier: "friend").firstMatch
        let pin = app.buttons.matching(NSPredicate(format: "identifier == 'pin' AND label == 'Anna'")).firstMatch
        tap(pin)
        XCTAssertTrue(app.buttons["manage"].waitForExistence(timeout: 5), "a tap on the pin opens the card")
        let battery = app.descendants(matching: .any).matching(identifier: "battery").firstMatch
        XCTAssertEqual(battery.label, "Battery 82%")
        let name = app.staticTexts["8 Garden Street"].firstMatch
        drag(name, to: 0.3, 0.95, in: app)
        gone(app.buttons["manage"]); XCTAssertTrue(friend.waitForExistence(timeout: 5))
        tap(friend); XCTAssertTrue(app.buttons["manage"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1.5)
        app.coordinate(withNormalizedOffset: .init(dx: 0.12, dy: 0.22)).tap()
        gone(app.buttons["manage"])

        // the list folds and unfolds
        let title = app.staticTexts["Friends"].firstMatch
        drag(title, to: 0.2, 0.98, in: app); gone(friend); shot("en-06-map-folded")
        drag(title, to: 0.2, 0.5, in: app); XCTAssertTrue(friend.waitForExistence(timeout: 5))
        tap(app.buttons["invite"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.12)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.95)))
        gone(app.buttons["buy"])

        // the last letter of a code opens the invitation by itself
        tap(app.buttons["Enter a friend’s code"])
        tap(app.textFields["code"]); shot("en-07-code"); app.textFields["code"].typeText("7k2m9qxd")
        XCTAssertTrue(app.buttons["Accept"].waitForExistence(timeout: 5))
    }

    /// First launch with a friend's code, up to the new friend on the map.
    @MainActor func testRussianFirstLaunch() {
        let app = launch("ru")
        shot("ru-01-people"); tap(app.buttons["Дальше"])
        sleep(6); shot("ru-01a-route"); tap(app.buttons["Дальше"])
        sleep(6); shot("ru-01b-features"); tap(app.buttons["Дальше"])
        shot("ru-02-privacy"); tap(app.buttons["Дальше"])
        tap(app.textFields["code"]); app.textFields["code"].typeText("7k2m9qxd")
        XCTAssertEqual(app.textFields["code"].value as? String, "7K2M9QXD")
        shot("ru-03-code"); tap(app.buttons["Применить код"])
        shot("ru-04-signin"); tap(app.buttons["Войти по номеру"])
        tap(app.textFields["phone"]); app.textFields["phone"].typeText("+79000000000")
        shot("ru-05-phone"); tap(app.buttons["Получить код"])
        tap(app.textFields["sms"]); app.textFields["sms"].typeText("123456") // the last digit signs in
        tap(app.textFields["name"]); app.textFields["name"].typeText("Никита")
        shot("ru-06-name"); tap(app.buttons["Дальше"])
        shot("ru-07-permission"); tap(app.buttons["Продолжить"])
        XCTAssertTrue(app.buttons["Принять"].waitForExistence(timeout: 8))
        shot("ru-08-incoming"); tap(app.buttons["Принять"])
        XCTAssertTrue(app.buttons["manage"].waitForExistence(timeout: 8))
        shot("ru-09-new-friend")
    }

    private let L0 = ["Next": "Your friend’s whole day in one line", "Дальше": "Весь день друга одной линией"]
    private let L1 = ["Next": "Unlock every secret", "Дальше": "Откройте все тайны"]
    private let L2 = ["Next": "You decide who sees you", "Дальше": "Вы решаете, кто вас видит"]

    @MainActor private func toMap(_ app: XCUIApplication, _ next: String, _ none: String, _ apple: String, _ go: String) {
        for title in [L0[next]!, L1[next]!, L2[next]!] { tap(app.buttons[next]); XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5)) }
        tap(app.buttons[next]); tap(app.buttons[none]); tap(app.buttons[apple]); tap(app.buttons[go])
        XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 8))
    }

    @MainActor func testRussianMapAndSettings() {
        let app = launch("ru")
        toMap(app, "Дальше", "У меня нет кода", "Войти с Apple", "Продолжить")
        shot("ru-10-map")
        tap(app.buttons["visibility"])
        XCTAssertTrue(app.buttons["Вас не видно"].waitForExistence(timeout: 5))
        shot("ru-11-hidden"); tap(app.buttons["visibility"])
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("ru-12-friend")
        tap(app.buttons["history"]); XCTAssertTrue(app.staticTexts["Не только сейчас"].waitForExistence(timeout: 5)); shot("ru-12b-paywall-history")
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Отмена"]); tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        tap(app.buttons["manage"]); shot("ru-13-manage"); back(app); tap(app.buttons["close"])
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 1)); shot("ru-14-stale"); tap(app.buttons["close"])
        tap(app.buttons["invite"]); shot("ru-15-paywall")
        XCTAssertLessThan(app.buttons["plan-week"].frame.maxY, app.buttons["buy"].frame.minY + 1, "all prices are seen without scrolling")
        tap(app.buttons["plan-week"]); shot("ru-16-paywall-week"); tap(app.buttons["buy"])
        tap(app.alerts.buttons["Включить для проверки"])
        XCTAssertTrue(app.staticTexts["my-code"].waitForExistence(timeout: 8)); shot("ru-17-invite"); back(app)
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); tap(app.buttons["history"])
        XCTAssertTrue(app.buttons["Скрыть"].waitForExistence(timeout: 8)); shot("ru-17b-map-path")
        tap(app.buttons["history"]); XCTAssertTrue(app.buttons["История"].waitForExistence(timeout: 5)); tap(app.buttons["close"])
        tap(app.buttons["settings"]); shot("ru-18-settings"); app.swipeUp(); shot("ru-19-settings-end"); app.swipeDown()
        tap(app.buttons["profile"]); shot("ru-20-profile"); back(app)
        tap(app.buttons["subscription"]); shot("ru-21-premium"); back(app)
        for _ in 0..<3 where !app.buttons["Заблокированные"].isHittable { app.swipeUp() }
        tap(app.buttons["Заблокированные"]); shot("ru-22-blocked")
    }

    /// Number, payment, then the point of a person who allowed search. In the demo only this number is open.
    @MainActor func testPhoneSearch() {
        let app = launch("ru")
        toMap(app, "Дальше", "У меня нет кода", "Войти с Apple", "Продолжить")
        tap(app.buttons["phone-search"])
        let field = app.textFields["search-number"]
        tap(field); XCTAssertEqual(field.value as? String, "+7 ", "the code of the country is already there")
        field.typeText("+77011112233"); XCTAssertEqual(field.value as? String, "+7 701 111 22 33"); shot("ru-30-search")
        tap(app.buttons["search"]); shot("ru-31-search-paywall")
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Включить для проверки"])
        XCTAssertTrue(app.staticTexts["found-name"].waitForExistence(timeout: 8)); shot("ru-32-found-map")
        back(app); tap(app.buttons["clear-number"]); XCTAssertEqual(field.value as? String, "+7 ")
        tap(field); field.typeText("7029998877"); XCTAssertEqual(field.value as? String, "+7 702 999 88 77"); tap(app.buttons["search"])
        XCTAssertTrue(app.staticTexts["Запрос отправлен"].waitForExistence(timeout: 8)); shot("ru-33-requested"); back(app)
        tap(app.buttons["settings"]); tap(app.buttons["my-number"]); shot("ru-34-my-number")
        tap(app.switches.firstMatch); shot("ru-35-consent"); tap(app.alerts.buttons["Разрешить"]); shot("ru-36-allowed")
    }

    /// Large text from the iPhone accessibility settings: nothing may be cut off.
    @MainActor func testRussianLargeText() {
        let app = launch("ru", big: true)
        shot("xl-01-people"); tap(app.buttons["Дальше"]); shot("xl-01a-route"); tap(app.buttons["Дальше"]); shot("xl-01b-features"); tap(app.buttons["Дальше"]); shot("xl-02-privacy"); tap(app.buttons["Дальше"])
        tap(app.buttons["У меня нет кода"]); shot("xl-03-signin"); tap(app.buttons["Войти с Apple"]); tap(app.buttons["Продолжить"])
        shot("xl-04-map")
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("xl-05-friend"); tap(app.buttons["close"])
        tap(app.buttons["invite"]); shot("xl-06-paywall")
    }

    /// The purchase screen comes by itself once, then only when asked for.
    @MainActor func testOfferOpensByItselfOnce() {
        let app = launch("ru", offers: true)
        toMap(app, "Дальше", "У меня нет кода", "Войти с Apple", "Продолжить")
        XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 12)); shot("ru-40-offer")
        tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        tap(app.buttons["settings"]); shot("ru-41-settings-free")
        tap(app.buttons["subscription"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5)); tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        for _ in 0..<3 where !app.buttons["places"].isHittable { app.swipeUp() }
        tap(app.buttons["places"]); XCTAssertTrue(app.staticTexts["Рядом с каждым местом"].waitForExistence(timeout: 5)); shot("ru-42-paywall-places")
        tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        back(app); XCTAssertFalse(app.buttons["buy"].waitForExistence(timeout: 6), "it must not come again")
    }

    /// Every quickly typed letter must stay, with and without the dash.
    @MainActor func testCodeTypedQuickly() {
        let app = launch("en")
        for title in ["Your friend’s whole day in one line", "Unlock every secret", "You decide who sees you", "Were you invited?"] { tap(app.buttons["Next"]); XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5)) }
        let field = app.textFields["code"]
        tap(field)
        for typed in ["8TKQ-G2CU", "7k2m9qxd", "ABCD-EFGH", "wxyz2345", "8TKQ-G2CU", "7K2M9QXD"] {
            field.typeText(typed)
            let plain = typed.uppercased().replacingOccurrences(of: "-", with: "")
            XCTAssertEqual(field.value as? String, plain)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 9))
            XCTAssertEqual(field.value as? String, "7K2M9QXD", "an empty field shows its hint")
        }
    }

    @MainActor func testEnglishDark() {
        let app = launch("en", dark: true)
        shot("en-01-people"); toMap(app, "Next", "I don’t have a code", "Sign in with Apple", "Continue")
        shot("en-02-map")
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("en-03-friend")
        tap(app.buttons["close"]); tap(app.buttons["invite"]); shot("en-04-paywall"); tap(app.buttons["close-offer"])
        tap(app.buttons["settings"]); shot("en-05-settings")
    }
}
