import XCTest

/// Walks through the app like a person and leaves a picture of every screen.
final class ScreensTests: XCTestCase {
    @MainActor private func launch(_ lang: String, dark: Bool = false, big: Bool = false, offers: Bool = false, with extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-seenIntro", "NO", "-appearance", dark ? "dark" : "light", "-AppleLanguages", "(\(lang))", "-AppleLocale", lang == "ru" ? "ru_RU" : "en_US"]
        if dark { app.launchArguments += ["-myPhoto"] }
        if offers { app.launchArguments += ["-offers"] }
        if big { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"] }
        app.launchArguments += extra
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
        XCTAssertTrue(app.staticTexts["Find someone close by phone number"].waitForExistence(timeout: 5)); gone(app.staticTexts["Your friend’s whole day in one line"])
        toMap(app)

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

    /// First launch without paying, by phone; then a friend's code typed on the map, up to the new friend.
    @MainActor func testRussianFirstLaunch() {
        let app = launch("ru")
        shot("ru-01-found"); XCTAssertFalse(app.buttons["У меня есть код приглашения"].exists)
        for _ in 0..<3 { tap(app.buttons["Дальше"]) }
        tap(app.buttons["later"])
        XCTAssertTrue(app.buttons["Войти по номеру"].waitForExistence(timeout: 5)); XCTAssertFalse(app.buttons["buy"].exists)
        shot("ru-04-signin"); tap(app.buttons["Войти по номеру"])
        tap(app.textFields["phone"]); app.textFields["phone"].typeText("9000000000")
        shot("ru-05-phone"); tap(app.buttons["Получить код"])
        shot("ru-05b-sms"); app.textFields["sms"].typeText("123456") // the last digit signs in
        tap(app.textFields["name"]); app.textFields["name"].typeText("Никита")
        shot("ru-06-name"); tap(app.buttons["Дальше"])
        shot("ru-07-permission"); tap(app.buttons["Продолжить"])
        tap(app.buttons["Ввести код друга"]); tap(app.textFields["code"]); shot("ru-02-code"); app.textFields["code"].typeText("7k2m9qxd") // the last letter opens it
        XCTAssertTrue(app.buttons["Принять"].waitForExistence(timeout: 8))
        shot("ru-08-incoming"); tap(app.buttons["Принять"])
        XCTAssertTrue(app.buttons["manage"].waitForExistence(timeout: 8))
        shot("ru-09-new-friend")
    }

    /// From an advertisement: the pages, the number, the payment, the account, and the search goes on by itself.
    @MainActor func testPayBeforeSigningIn() {
        let app = launch("ru")
        tap(app.buttons["Дальше"]); sleep(6); shot("ru-50-route")
        tap(app.buttons["Дальше"]); sleep(4); shot("ru-51-features")
        tap(app.buttons["Дальше"]); shot("ru-52-number-map")
        tap(app.buttons["find"]); XCTAssertTrue(app.staticTexts["Введите номер полностью"].waitForExistence(timeout: 5)); XCTAssertFalse(app.buttons["buy"].exists)
        tap(app.textFields["find-number"]); app.textFields["find-number"].typeText("7011112233"); shot("ru-53-number-typed-map"); tap(app.buttons["find"])
        XCTAssertTrue(app.staticTexts["Найдите человека по номеру"].waitForExistence(timeout: 5)); shot("ru-54-paywall")
        steady(app)
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Показать ошибку оплаты"])
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "payment-failed").firstMatch.waitForExistence(timeout: 5)); shot("ru-55-payment-failed")
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Включить для проверки"])
        XCTAssertTrue(app.staticTexts["Premium оплачен. Войдите, чтобы он сохранился"].waitForExistence(timeout: 8)); shot("ru-56-paid-signin")
        tap(app.buttons["Войти с Apple"]); tap(app.buttons["Продолжить"])
        XCTAssertTrue(app.staticTexts["found-name"].waitForExistence(timeout: 12), "the number typed before paying is searched by itself"); shot("ru-57-found-map")
        tap(app.buttons["На карту"]); XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["premium"].waitForExistence(timeout: 2), "what is paid is not offered")
    }

    /// A number from the contact list of the phone, then the prices are closed: the app opens and does not search.
    @MainActor func testNumberFromContacts() {
        let app = launch("en")
        for _ in 0..<3 { tap(app.buttons["Next"]) }
        tap(app.buttons["contacts"])
        let person = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Anna Haro'")).firstMatch // comes with every simulator, has one number
        tap(person)
        let filled = app.textFields.matching(NSPredicate(format: "identifier == 'find-number' AND value == '555 522 8243'")).firstMatch
        let ok = filled.waitForExistence(timeout: 10); shot("en-08-from-contacts-map")
        XCTAssertTrue(ok, "the number is not in the field; told to enter it: \(app.staticTexts["Enter the full number"].exists)")
        tap(app.buttons["find"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5)); tap(app.buttons["close-offer"])
        tap(app.buttons["Sign in with Apple"]); tap(app.buttons["Continue"])
        XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 8)); XCTAssertFalse(app.textFields["search-number"].exists)
    }

    /// Choosing a plan must not move anything.
    @MainActor private func steady(_ app: XCUIApplication, line: UInt = #line) {
        func places() -> [CGRect] { ["plan-week", "plan-year", "plan-life", "buy", "close-offer"].map { app.buttons[$0].frame } }
        let before = places()
        for plan in ["plan-week", "plan-life", "plan-year"] {
            tap(app.buttons[plan]); Thread.sleep(forTimeInterval: 0.6)
            XCTAssertEqual(places(), before, "\(plan) moved something", line: line)
        }
    }

    /// The pages of an advertisement without a number: "Later" goes on without prices.
    @MainActor private func toMap(_ app: XCUIApplication, shots: String? = nil) {
        let en = app.buttons["Next"].waitForExistence(timeout: 8), next = en ? "Next" : "Дальше"
        func page(_ name: String, _ title: String) { XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5), title); if let shots { shot(shots + name) } }
        page("01-found", en ? "Find someone close by phone number" : "Найдите близкого по номеру телефона"); tap(app.buttons[next])
        page("02-route", en ? "Your friend’s whole day in one line" : "Весь день друга одной линией"); tap(app.buttons[next])
        page("03-features", en ? "Everything that matters on one map" : "Всё важное на одной карте"); tap(app.buttons[next])
        page("04-number-map", en ? "Enter a number to see where they are" : "Введите номер, чтобы узнать местоположение")
        if shots == "se-" {
            tap(app.textFields["find-number"]); shot("se-05-number-typing-map")
            XCTAssertLessThanOrEqual(app.buttons["find"].frame.maxY, app.keyboards.firstMatch.frame.minY, "the button is above the keyboard")
            XCTAssertGreaterThan(app.staticTexts["Введите номер, чтобы узнать местоположение"].frame.minY, 20, "the title is on the screen")
            app.coordinate(withNormalizedOffset: .init(dx: 0.7, dy: 0.12)).tap(); gone(app.keyboards.firstMatch) // a tap on the map puts the keyboard away
        }
        tap(app.buttons["later"]); XCTAssertFalse(app.buttons["buy"].exists)
        page("06-signin", en ? "Sign in so friends know it’s you" : "Войдите, чтобы друзья вас узнали"); tap(app.buttons[en ? "Sign in with Apple" : "Войти с Apple"])
        tap(app.buttons[en ? "Continue" : "Продолжить"])
        XCTAssertTrue(app.buttons["visibility"].waitForExistence(timeout: 8))
    }

    @MainActor func testRussianMapAndSettings() {
        let app = launch("ru")
        toMap(app)
        shot("ru-10-map")
        tap(app.buttons["visibility"])
        XCTAssertTrue(app.buttons["Вас не видно"].waitForExistence(timeout: 5))
        shot("ru-11-hidden"); tap(app.buttons["visibility"])
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("ru-12-friend")
        tap(app.buttons["history"]); XCTAssertTrue(app.staticTexts["Весь день друга одной линией"].waitForExistence(timeout: 5)); shot("ru-12b-paywall-history")
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Отмена"]); tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        tap(app.buttons["manage"]); shot("ru-13-manage"); back(app); tap(app.buttons["close"])
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 1)); shot("ru-14-stale"); tap(app.buttons["close"])
        tap(app.buttons["invite"]); shot("ru-15-paywall"); steady(app)
        XCTAssertLessThan(app.buttons["plan-week"].frame.maxY, app.buttons["buy"].frame.minY + 1, "all prices are seen without scrolling")
        tap(app.buttons["plan-week"]); shot("ru-16-paywall-week"); tap(app.buttons["buy"])
        tap(app.alerts.buttons["Включить для проверки"])
        XCTAssertTrue(app.staticTexts["my-code"].waitForExistence(timeout: 8)); shot("ru-17-invite"); back(app)
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); tap(app.buttons["history"])
        let hide = app.buttons.matching(NSPredicate(format: "identifier == 'history' AND label BEGINSWITH 'Скрыть путь'")).firstMatch
        XCTAssertTrue(hide.waitForExistence(timeout: 8)); shot("ru-17b-map-path")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Здесь уже 4'")).firstMatch.exists, "how long the friend has been there")
        tap(app.buttons["leg-gap"].firstMatch); shot("ru-17c-path-gap"); tap(app.buttons["leg-gap"].firstMatch)
        app.buttons["leg-gap"].firstMatch.swipeDown(); tap(app.buttons.matching(NSPredicate(format: "label CONTAINS 'На машине'")).firstMatch); shot("ru-17d-path-car")
        // a swipe down folds the card, the map can be moved and touched, a swipe up brings the day back
        let fold = app.buttons["fold"], strip = app.buttons["strip"]
        drag(fold, to: 0.5, 0.97, in: app); XCTAssertTrue(strip.waitForExistence(timeout: 5), "folded, not closed"); gone(app.buttons["leg-gap"].firstMatch)
        XCTAssertGreaterThan(fold.frame.minY, app.frame.height * 0.75, "the map is free"); shot("ru-17e-path-folded-map")
        app.coordinate(withNormalizedOffset: .init(dx: 0.7, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .init(dx: 0.3, dy: 0.35)))
        app.coordinate(withNormalizedOffset: .init(dx: 0.12, dy: 0.3)).tap(); Thread.sleep(forTimeInterval: 1.5); XCTAssertTrue(strip.exists, "a tap on the map keeps the path")
        drag(fold, to: 0.5, 0.4, in: app); XCTAssertTrue(hide.waitForExistence(timeout: 5)); gone(strip)
        tap(fold); tap(strip); XCTAssertTrue(hide.waitForExistence(timeout: 5))
        tap(app.buttons["history"]); gone(hide); tap(app.buttons["history"]); XCTAssertTrue(hide.waitForExistence(timeout: 8)); tap(app.buttons["close"]); gone(hide)
        tap(app.buttons["settings"]); shot("ru-18-settings"); app.swipeUp(); shot("ru-19-settings-end"); app.swipeDown()
        tap(app.buttons["profile"]); shot("ru-20-profile"); back(app)
        tap(app.buttons["subscription"]); shot("ru-21-premium"); back(app)
        for _ in 0..<3 where !app.buttons["Заблокированные"].isHittable { app.swipeUp() }
        tap(app.buttons["Заблокированные"]); shot("ru-22-blocked")
    }

    /// Number, payment, then the point of a person who allowed search. In the demo only this number is open.
    @MainActor func testPhoneSearch() {
        let app = launch("ru")
        toMap(app)
        tap(app.buttons["phone-search"])
        let field = app.textFields["search-number"]
        XCTAssertTrue(field.waitForExistence(timeout: 5)); shot("ru-29-search-empty")
        XCTAssertEqual(field.value as? String, "000 000 00 00", "nobody's number is there")
        tap(field); field.typeText("+77011112233"); XCTAssertEqual(field.value as? String, "701 111 22 33"); shot("ru-30-search")
        tap(app.buttons["search"]); shot("ru-31-search-paywall")
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Включить для проверки"])
        XCTAssertTrue(app.staticTexts["found-name"].waitForExistence(timeout: 8)); shot("ru-32-found-map")
        back(app); tap(app.buttons["clear-number"]); XCTAssertEqual(field.value as? String, "000 000 00 00")
        tap(field); field.typeText("7029998877"); XCTAssertEqual(field.value as? String, "702 999 88 77"); tap(app.buttons["search"])
        XCTAssertTrue(app.staticTexts["Запрос отправлен"].waitForExistence(timeout: 8)); shot("ru-33-requested"); tap(app.buttons["На карту"])
        tap(app.buttons["settings"]); tap(app.buttons["my-number"]); shot("ru-34-my-number")
        tap(app.switches.firstMatch); shot("ru-35-consent"); tap(app.alerts.buttons["Разрешить"]); shot("ru-36-allowed")
    }

    /// Large text from the iPhone accessibility settings: nothing may be cut off.
    @MainActor func testRussianLargeText() {
        let app = launch("ru", big: true)
        toMap(app, shots: "xl-")
        shot("xl-07-map")
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("xl-08-friend"); tap(app.buttons["close"])
        tap(app.buttons["invite"]); shot("xl-09-paywall")
        tap(app.buttons["close-offer"]); tap(app.buttons["phone-search"]); shot("xl-10-search")
    }

    /// The offer was seen before signing in, so it must not come again by itself.
    @MainActor func testOfferOpensByItselfOnce() {
        let app = launch("ru", offers: true)
        toMap(app)
        XCTAssertFalse(app.buttons["buy"].waitForExistence(timeout: 9), "it must not come again")
        tap(app.buttons["premium"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5)); tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        tap(app.buttons["settings"]); shot("ru-41-settings-free")
        tap(app.buttons["subscription"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5)); tap(app.buttons["close-offer"]); gone(app.buttons["buy"])
        XCTAssertFalse(app.buttons["places"].exists, "what is not made is not shown")
    }

    /// Nobody added yet, then the network breaks.
    @MainActor func testAloneAndOffline() {
        let app = launch("ru", with: ["-alone"])
        toMap(app); shot("ru-60-map-alone")
        tap(app.buttons["invite"]); XCTAssertTrue(app.staticTexts["my-code"].waitForExistence(timeout: 8)); shot("ru-61-invite"); back(app)
        tap(app.buttons["first-search"]); XCTAssertTrue(app.textFields["search-number"].waitForExistence(timeout: 5))
        app.terminate()
        let second = launch("ru", with: ["-offline"])
        toMap(second)
        XCTAssertTrue(second.staticTexts["Нет интернета"].waitForExistence(timeout: 25)); shot("ru-62-map-offline")
    }

    /// The smallest iPhone: everything about the money is seen without scrolling.
    @MainActor func testSmallPhone() {
        let app = launch("ru")
        toMap(app, shots: "se-"); shot("se-07-map")
        tap(app.buttons["invite"]); XCTAssertTrue(app.buttons["buy"].waitForExistence(timeout: 5))
        XCTAssertLessThan(app.buttons["plan-life"].frame.maxY, app.buttons["buy"].frame.minY + 1, "all prices are seen without scrolling")
        steady(app); shot("se-08-paywall"); tap(app.buttons["close-offer"])
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("se-09-friend"); tap(app.buttons["close"])
        tap(app.buttons["phone-search"]); shot("se-10-search"); tap(app.textFields["search-number"]); shot("se-11-search-typing")
        XCTAssertLessThanOrEqual(app.buttons["search"].frame.maxY, app.keyboards.firstMatch.frame.minY - 20, "the button is above the keyboard")
        back(app); tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); tap(app.buttons["history"])
        tap(app.buttons["buy"]); tap(app.alerts.buttons["Включить для проверки"]); gone(app.buttons["buy"])
        XCTAssertTrue(app.buttons["leg-gap"].firstMatch.waitForExistence(timeout: 8), "what was paid for opens by itself"); XCTAssertTrue(app.links["roads-credit"].exists || app.buttons["roads-credit"].exists); shot("se-12-path")
    }

    /// Every quickly typed letter must stay, with and without the dash.
    @MainActor func testCodeTypedQuickly() {
        let app = launch("en")
        toMap(app); tap(app.buttons["Enter a friend’s code"])
        let field = app.textFields["code"]
        tap(field)
        for typed in ["8TKQ-G2CU", "7k2m9qxd", "ABCD-EFGH", "wxyz2345", "8TKQ-G2CU", "7K2M9QXD"] {
            field.typeText(typed)
            XCTAssertTrue(app.buttons["Accept"].waitForExistence(timeout: 8)) // a whole code opens by itself
            back(app); gone(app.buttons["Accept"])
            XCTAssertEqual(field.value as? String, typed.uppercased().replacingOccurrences(of: "-", with: ""))
            field.coordinate(withNormalizedOffset: .init(dx: 0.93, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 9))
            XCTAssertEqual(field.value as? String, "7K2M9QXD", "an empty field shows its hint")
        }
    }

    @MainActor func testEnglishDark() {
        let app = launch("en", dark: true)
        toMap(app, shots: "en-0-")
        shot("en-02-map")
        tap(app.buttons.matching(identifier: "friend").element(boundBy: 0)); shot("en-03-friend")
        tap(app.buttons["close"]); tap(app.buttons["invite"]); shot("en-04-paywall"); tap(app.buttons["close-offer"])
        tap(app.buttons["settings"]); shot("en-05-settings")
    }
}
