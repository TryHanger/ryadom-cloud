import Testing
@testable import Core

struct PhoneNumberTests {
    @Test func plusAndSpacesAppearByThemselves() {
        #expect(PhoneNumber("7").text == "+7")
        #expect(PhoneNumber("77011").text == "+7 701 1")
        #expect(PhoneNumber("+77011112233").text == "+7 701 111 22 33")
        #expect(PhoneNumber("+7 701 111 22 339").text == "+7 701 111 22 33") // one digit too many
        #expect(PhoneNumber("+998901234567").text == "+998 90 123 45 67")
        #expect(PhoneNumber("+351912345678").text == "+351912345678") // not in the list, still works
        #expect(PhoneNumber("").text == "+")
    }

    @Test func numbersWrittenTheLocalWay() {
        #expect(PhoneNumber("8 (701) 111-22-33").text == "+7 701 111 22 33")
        #expect(PhoneNumber("8 495 111 22 33").digits == "74951112233")
        #expect(PhoneNumber("701 111 22 33", region: "KZ").digits == "77011112233")
        #expect(PhoneNumber("0044 7911 123456").digits == "447911123456")
        #expect(PhoneNumber("+7 +7 701 111 22 33").digits == "77011112233")
    }

    @Test func knowsWhenItIsWhole() {
        #expect(!PhoneNumber("+7701111223").isComplete && PhoneNumber("+77011112233").isComplete)
        #expect(!PhoneNumber("+").isComplete && PhoneNumber("+351912345678").isComplete)
    }

    @Test func flagAndStart() {
        #expect(PhoneNumber("+77").flag == "🇰🇿" && PhoneNumber("+79").flag == "🇷🇺" && PhoneNumber("+7").flag == nil)
        #expect(PhoneNumber("+998").flag == "🇺🇿" && PhoneNumber("+").flag == nil)
    }

    private func typed(_ text: String, region: String = "KZ") -> PhoneEntry {
        var e = PhoneEntry(region: region)
        for c in text { e.type(e.rest + String(c)) }
        return e
    }

    @Test func countryApartFromTheRest() {
        let e = typed("7011112233")
        #expect(e.country?.region == "KZ" && e.rest == "701 111 22 33" && e.number == "+77011112233" && e.isComplete)
        #expect(typed("70111122334").rest == "701 111 22 33") // one digit too many
        #expect(typed("87011112233").number == "+77011112233") // the local way
        #expect(typed("").number == "" && !typed("701").isComplete)
        #expect(PhoneEntry(region: "").country?.region == "KZ" && PhoneEntry(region: "US").country?.code == "1")
        #expect(typed("15112345678", region: "DE").number == "+4915112345678") // eleven digits are not an American number
    }

    @Test func typedFromThePlus() {
        #expect(typed("+79161112233").rest == "916 111 22 33")
        #expect(typed("+998901234567").country?.region == "UZ" && typed("+998901234567").rest == "90 123 45 67")
        #expect(typed("+351912345678").country == nil && typed("+351912345678").number == "+351912345678")
        #expect(typed("+77011112233", region: "RU").number == "+77011112233")
    }

    @Test func pastedWhole() {
        var e = PhoneEntry(region: "KZ")
        e.type("+998 90 123-45-67", pasted: true); #expect(e.country?.region == "UZ" && e.rest == "90 123 45 67")
        e.type("8 (916) 111-22-33", pasted: true); #expect(e.number.hasPrefix("+"))
        e = PhoneEntry(region: "KZ")
        e.type("8 (916) 111-22-33", pasted: true); #expect(e.number == "+79161112233" && e.country?.region == "RU")
        e.type("701 111 22 33", pasted: true); #expect(e.number == "+77011112233")
        e = PhoneEntry(region: "KZ")
        e.type("998901234567", pasted: true); #expect(e.number == "+998901234567")
        e.choose(PhoneCountry.home(region: "US")); #expect(e.number == "" && e.rest == "")
        e.type("2025550143"); #expect(e.rest == "202 555 0143" && e.isComplete)
        e.choose(nil); #expect(e.rest == "+")
    }
}
