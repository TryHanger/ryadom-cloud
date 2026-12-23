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
        #expect(PhoneNumber.start(region: "KZ") == "+7 " && PhoneNumber.start(region: "UZ") == "+998 " && PhoneNumber.start(region: "") == "+")
    }
}
