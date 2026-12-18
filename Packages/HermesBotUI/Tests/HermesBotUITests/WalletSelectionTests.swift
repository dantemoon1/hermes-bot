import Foundation
import HermesKit
import Testing
@testable import HermesBotUI

struct WalletSelectionTests {
    @Test func selectionIsSeparateFromTheDefaultAndNeverGuesses() {
        let first = WalletItem(id: "home", kind: .address, label: "Home", summary: "Chicago", isDefault: true)
        let other = WalletItem(id: "office", kind: .address, label: "Office", summary: "Evanston", isDefault: false)
        let card = WalletItem(id: "business", kind: .card, label: "Business", summary: "Visa 4242", isDefault: false)
        let review = ["merchant", "book", "Office · Tomorrow", "Visa 4242", "terms", "USD 19.24"]
        #expect(WalletSelection.current(in: [first, other], review: review) == other.id)
        #expect(WalletSelection.current(in: [card], review: review) == card.id)
        #expect(WalletSelection.current(in: [other, other], review: review) == nil)
        #expect(WalletSelection.current(in: [first], review: review) == nil)
    }

    @Test func validationMatchesTheVault() {
        #expect(WalletSelection.validNumber("4242 4242 4242 4242"))
        #expect(!WalletSelection.validNumber("4242424242424243"))
        #expect(!WalletSelection.validNumber("0000000000000000"))
        let january = Date(timeIntervalSince1970: 1735689600)
        #expect(WalletSelection.validExpiry("01/25", now: january))
        #expect(!WalletSelection.validExpiry("12/24", now: january))
        #expect(!WalletSelection.validExpiry("13/25", now: january))
    }

    @Test func optionalContactValidationMatchesTheVault() {
        #expect(WalletAddressValidation.hint(email: "", phone: "") == nil)
        #expect(WalletAddressValidation.hint(email: " a@b.co ", phone: " +1 (555) 010-0100 ") == nil)
        #expect(WalletAddressValidation.hint(email: "a@b", phone: "") == "Check the email address.")
        #expect(WalletAddressValidation.hint(email: "a b@c.co", phone: "") == "Check the email address.")
        #expect(WalletAddressValidation.hint(email: "@b.co", phone: "") == "Check the email address.")
        #expect(WalletAddressValidation.hint(email: "a@@b.co", phone: "") == "Check the email address.")
        #expect(WalletAddressValidation.hint(email: "", phone: "12345") == "Check the phone number.")
        #expect(WalletAddressValidation.hint(email: "", phone: "+1 555 0100 ext 9") == "Check the phone number.")
        #expect(WalletAddressValidation.hint(email: "a@b.co", phone: "12345") == "Check the phone number.")

        let longest = String(repeating: "a", count: 123) + "@b.co"
        #expect(longest.count == 128 && WalletAddressValidation.validEmail(longest))
        #expect(!WalletAddressValidation.validEmail("a" + longest))
        #expect(WalletAddressValidation.validPhone(String(repeating: "5", count: 32)))
        #expect(!WalletAddressValidation.validPhone(String(repeating: "5", count: 33)))
    }

    @Test func securityCodeNeedsThreeOrFourASCIIDigitsAndClearsToDigits() {
        for code in ["000", "123", "1234", "9999"] { #expect(CheckoutCVCValidation.isValid(code)) }
        for code in ["", "1", "12", "12345", "12 3", "123a", "1,23", "١٢٣", "１２３", "123\n"] {
            #expect(!CheckoutCVCValidation.isValid(code))
        }
        #expect(CheckoutCVCValidation.digits("4 2-42a") == "4242")
        #expect(CheckoutCVCValidation.digits("12345") == "1234")
        #expect(CheckoutCVCValidation.digits("12٣4") == "124")
        #expect(CheckoutCVCValidation.digits("   ") == "")
        #expect(CheckoutCVCValidation.digits("000") == "000")
    }

    @Test @MainActor func pinnedItemsDecideFreshnessWhileUnrelatedEditsStayValid() {
        let pin = WalletItemPin(id: "visa", version: "v-card")
        let home = WalletItemPin(id: "home", version: "v-home")
        let access = WalletAccess(recipient: "Mac · default", choosing: true,
                                  expectedRevision: "rev-one",
                                  expectedItemVersions: [.card: pin, .address: home],
                                  request: { _ in WalletSnapshot(revision: "unused", items: []) },
                                  choose: { _, _ in false })
        #expect(access.expectedItemVersions == [.card: pin, .address: home])
        let card = WalletItem(id: "visa", kind: .card, label: "Personal", summary: "Visa 4242",
                              isDefault: true, version: "v-card")
        let address = WalletItem(id: "home", kind: .address, label: "Home", summary: "Chicago",
                                 isDefault: true, version: "v-home")
        let extraCard = WalletItem(id: "trips", kind: .card, label: "Trips", summary: "Mastercard 4444",
                                   isDefault: false, version: "v-trips")
        let extraAddress = WalletItem(id: "office", kind: .address, label: "Office", summary: "Evanston",
                                      isDefault: false, version: "v-office")
        // Adding a card or address, or any whole-wallet revision change, keeps the quote.
        #expect(access.stillMatches(WalletSnapshot(revision: "rev-two",
                                                   items: [card, address, extraCard, extraAddress])))
        #expect(access.stillMatches(WalletSnapshot(revision: "rev-one", items: [card, address])))
        // The pinned card or address changing, disappearing or changing kind stales it.
        let newCard = WalletItem(id: "visa", kind: .card, label: "Personal", summary: "Visa 4242",
                                 isDefault: true, version: "v-card-2")
        #expect(!access.stillMatches(WalletSnapshot(revision: "rev-two", items: [newCard, address])))
        #expect(!access.stillMatches(WalletSnapshot(revision: "rev-two",
                                                    items: [card, extraCard, extraAddress])))
        #expect(!access.stillMatches(WalletSnapshot(revision: "rev-two", items: [address, extraCard])))
        let swapped = WalletItem(id: "visa", kind: .address, label: "Home", summary: "Chicago",
                                 isDefault: true, version: "v-card")
        #expect(!access.stillMatches(WalletSnapshot(revision: "rev-two", items: [swapped, address])))

        // Without pins, an older gateway still compares the whole-wallet revision.
        let legacy = WalletAccess(recipient: "Mac · default", choosing: true, expectedRevision: "rev-one",
                                  request: { _ in WalletSnapshot(revision: "unused", items: []) },
                                  choose: { _, _ in false })
        #expect(legacy.expectedItemVersions.isEmpty)
        #expect(legacy.stillMatches(WalletSnapshot(revision: "rev-one", items: [])))
        #expect(!legacy.stillMatches(WalletSnapshot(revision: "rev-two", items: [])))

        // Neither pin nor revision: the tap is already authorized as it stands.
        let open = WalletAccess(recipient: "Mac · default", choosing: true,
                                request: { _ in WalletSnapshot(revision: "unused", items: []) },
                                choose: { _, _ in false })
        #expect(open.stillMatches(WalletSnapshot(revision: "rev-nine", items: [])))
    }

    @Test @MainActor func addressDetailIsOptInAndItemsCarryAnUnknownVersionByDefault() async throws {
        let item = WalletItem(id: "home", kind: .address, label: "Home", summary: "Chicago", isDefault: true)
        #expect(item.version.isEmpty)
        #expect(item != WalletItem(id: "home", kind: .address, label: "Home", summary: "Chicago",
                                   isDefault: true, version: "0123456789abcdef"))
        let detail = WalletAddressDetail(id: "home", kind: .address, label: "Home",
                                         version: "0123456789abcdef",
                                         fields: ["recipient": "Alex Sample", "line1": "12 Fictional Lane",
                                                  "city": "Chicago", "region": "IL", "postal": "60601",
                                                  "country": "US"])
        let basic = WalletAccess(recipient: "Mac · default", choosing: false,
                                 request: { _ in WalletSnapshot(revision: "one", items: []) },
                                 choose: { _, _ in false })
        #expect(basic.addressDetail == nil)
        let wired = WalletAccess(recipient: "Mac · default", choosing: false,
                                 request: { _ in WalletSnapshot(revision: "one", items: []) },
                                 choose: { _, _ in false },
                                 addressDetail: { _ in detail })
        #expect(wired.addressDetail != nil)
        #expect(try await wired.addressDetail?("home") == detail)
    }

    @Test func sheetChromeSeparatesCheckoutChoosingFromSettingsManagement() {
        // Checkout picker mode (choosing == true)
        let shipTo = WalletSheetChrome(choosing: true, kind: .address)
        #expect(shipTo.title == "Ship to")
        #expect(shipTo.dismissTitle == "Cancel")
        #expect(shipTo.isCancellation)
        #expect(shipTo.showsOrderOnlyFooter)

        let payWith = WalletSheetChrome(choosing: true, kind: .card)
        #expect(payWith.title == "Pay with")
        #expect(payWith.dismissTitle == "Cancel")
        #expect(payWith.isCancellation)
        #expect(payWith.showsOrderOnlyFooter)

        let chooseBoth = WalletSheetChrome(choosing: true, kind: nil)
        #expect(chooseBoth.title == "Cards and shipping")
        #expect(chooseBoth.dismissTitle == "Cancel")
        #expect(chooseBoth.isCancellation)
        #expect(chooseBoth.showsOrderOnlyFooter)

        // Settings management mode (choosing == false)
        let settingsCards = WalletSheetChrome(choosing: false, kind: .card)
        #expect(settingsCards.title == "Cards")
        #expect(settingsCards.dismissTitle == "Done")
        #expect(!settingsCards.isCancellation)
        #expect(!settingsCards.showsOrderOnlyFooter)

        let settingsAddresses = WalletSheetChrome(choosing: false, kind: .address)
        #expect(settingsAddresses.title == "Shipping addresses")
        #expect(settingsAddresses.dismissTitle == "Done")
        #expect(!settingsAddresses.isCancellation)
        #expect(!settingsAddresses.showsOrderOnlyFooter)

        let settingsBoth = WalletSheetChrome(choosing: false, kind: nil)
        #expect(settingsBoth.title == "Cards and shipping")
        #expect(settingsBoth.dismissTitle == "Done")
        #expect(!settingsBoth.isCancellation)
        #expect(!settingsBoth.showsOrderOnlyFooter)
    }

    @Test func savedAddressOpensDirectlyOnTapOnlyWhenNotChoosing() {
        #expect(WalletSheetChrome.opensAddressOnTap(choosing: false, section: .address, hasAddressDetail: true))
        #expect(!WalletSheetChrome.opensAddressOnTap(choosing: false, section: .address, hasAddressDetail: false))
        #expect(!WalletSheetChrome.opensAddressOnTap(choosing: false, section: .card, hasAddressDetail: true))
        #expect(!WalletSheetChrome.opensAddressOnTap(choosing: true, section: .address, hasAddressDetail: true))
        #expect(!WalletSheetChrome.opensAddressOnTap(choosing: true, section: .card, hasAddressDetail: true))
    }
}
