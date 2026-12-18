import Foundation
import Testing
@testable import HermesBotUI

struct ReplyPresentationTests {
    let two = "| Week | Orders |\n| --- | --- |\n| Mon | 12 |\n| Tue | 18 |"
    let three = "Size | Small | Large\n--- | --- | ---\nWidth | 12 cm | 16 cm"

    @Test func everyLayoutHasAReadableFallback() {
        for format in ReplyPresentation.allCases {
            let table = switch format {
            case .compare: three
            case .email: "To | Subject | Message\n--- | --- | ---\nA | Trip | Are you free?"
            case .purchase: "Merchant | Items | Delivery | Payment | Terms | Total\n--- | --- | --- | --- | --- | ---\nfield.example | 1 book | Home tomorrow | Visa 4242 | Tax included | USD 19.33"
            case .schedule: "Event | Start | Minutes\n--- | --- | ---\nReview | 2027-01-12T14:00:00Z | 30"
            case .reservation: "Place | Start | Guests\n--- | --- | ---\nJune | 2027-01-12T19:00:00Z | 4"
            default: two
            }
            let reply = "Useful summary.\n\n::\(format.rawValue){\(format == .purchase ? "id=item" : "")}\n\(table)"
            let blocks = ReplyFormat.blocks(of: reply)
            #expect(blocks.map(\.kind) == [.paragraph, .table])
            #expect(blocks.last?.presentation == format)
            #expect(blocks.last?.text == table)
            #expect(ReplyFormat.blocks(of: table).first?.presentation == nil)
        }
    }

    @Test func scheduleShowsOnlyExactWallTimes() {
        for value in [
            "2028-02-29T14:00:00Z",
            "2027-01-08T19:00:00-06:00",
            "2027-03-08T10:30:00+05:30",
            "2027-01-08T19:00-06:00",
            "2027-01-08T19:00:00",
            "2027-01-08T19:00",
            "2027-01-08 19:00",
        ] {
            let parsed = ReplyPresentation.start(value, localTimeZone: TimeZone(secondsFromGMT: -6 * 3600)!)
            #expect(parsed != nil, "\(value)")
            // Canonical output always includes an explicit colon offset and round-trips through start(_:).
            if let parsed {
                #expect(ReplyPresentation.start(parsed.canonical) != nil, "\(parsed.canonical)")
                #expect(parsed.canonical.contains("Z") || parsed.canonical.contains("+") || parsed.canonical.dropFirst(10).contains("-"))
            }
        }
        for value in ["2027-02-29T14:00:00Z", "2027-01-08T28:00:00-06:00", "2027-01-08T19:00:59Z",
                      "2027-12-01T19:00:00+10:72", "2027-02-30T12:00:00Z", "2027-02-30T12:00"] {
            #expect(ReplyPresentation.start(value) == nil, "\(value)")
        }
    }

    @Test func markerCannotCrossProseOrMultipleBlankLines() {
        for prefix in ["::approve{}", "::map{}", "::trend{a=1}", "::trend{}\n\n", "    ::trend{}",
                       "\u{60}::trend{}\u{60}", "Here ::trend{}", "~~~\n::trend{}\n~~~", "::trend{}\nOther text"] {
            let blocks = ReplyFormat.blocks(of: prefix + "\n" + two)
            #expect(blocks.allSatisfy { $0.presentation == nil })
        }
        let blocks = ReplyFormat.blocks(of: "::trend{}\n\(two)\n\n\(two)\n\n::compare{}\n\(three)")
        #expect(blocks.map(\.presentation) == [.trend, nil, .compare])
        #expect(blocks.map(\.id) == [0, 1, 2])
    }

    @Test func oneMarkdownGapIsAllowedBeforeTable() {
        let table = "| Name | Price | Detail |\n|---|---|---|\n| Crest | $30 | Insulated |"
        for gap in ["", "  ", "\t"] {
            let blocks = ReplyFormat.blocks(of: "::products{}\n\(gap)\n" + table + "\n\n" + two)
            #expect(blocks.map(\.presentation) == [.products, nil])
            #expect(blocks.first?.text == table)
        }
        // One blank line before an action table binds cleanly; two blank lines do not.
        let oneGap = "::email{id=sample}\n\nTo | Subject | Message\n--- | --- | ---\nA | B | C"
        #expect(ReplyFormat.blocks(of: oneGap).map(\.presentation) == [.email])
        let twoGaps = "::email{id=sample}\n\n\nTo | Subject | Message\n--- | --- | ---\nA | B | C"
        #expect(ReplyFormat.blocks(of: twoGaps).allSatisfy { $0.presentation == nil })
    }

    @Test func repeatedColumnNamesAreRedundantOnlyAboveTheMatchingTable() {
        let reply = "::trend{} week, orders\n" + two
        #expect(ReplyFormat.blocks(of: reply).map(\.presentation) == [.trend])
        #expect(ReplyFormat.preview(of: "  " + reply) == "Trend")
        #expect(ReplyFormat.copyText(reply) == two)
        let fenced = "~~~\n" + reply + "\n~~~"
        #expect(ReplyFormat.copyText(fenced) == fenced)
        #expect(ReplyFormat.blocks(of: fenced).map(\.kind) == [.code])
        for prefix in ["::trend{} orders, week", "::trend{} Week, Orders?", "::trend{} Week, Orders improved",
                       "::trend{} week, orders\n", "::trend{} Week", "::trend{foo=bar} Week, Orders",
                       "    ::trend{} Week, Orders", "::trend{} Week, Orders,"] {
            let message = prefix + "\n" + two
            #expect(ReplyFormat.blocks(of: message).allSatisfy { $0.presentation == nil })
            #expect(ReplyFormat.copyText(message) == message)
        }
        let email = "::email{} To, Subject, Message\nTo | Subject | Message\n--- | --- | ---\nA | B | C"
        #expect(ReplyFormat.blocks(of: email).allSatisfy { $0.presentation == nil })
        #expect(ReplyFormat.copyText(email) == email)
    }

    @Test func onlyTheOptionalThirdDataCellMayBeEmpty() throws {
        for format in [ReplyPresentation.timeline, .metrics, .products, .places] {
            let table = "| First | Second | Detail |\n|---|---|---|\n| A | B | |\n| C | D | More |"
            for suffix in ["", " first, second, detail", " first, second, detail?"] {
                let message = "::\(format.rawValue){}\(suffix)\n" + table
                let blocks = ReplyFormat.blocks(of: message)
                #expect(blocks.map(\.presentation) == [format])
                let block = try #require(blocks.first)
                #expect(ReplyFormat.rows(ofTable: block.text)[1] == ["A", "B", ""])
                #expect(ReplyFormat.copyText(message) == table)
            }
            let heading = ["First", "Second", "Detail"]
            for cells in [["", "B", "C"], ["A", "", "C"], ["A", "B"], ["A", "B", String(repeating: "x", count: 513)]] {
                #expect(!format.accepts([heading, cells]))
            }
            #expect(!format.accepts([["A", "B", ""], ["C", "D", "E"]]))
        }
        #expect(!ReplyPresentation.compare.accepts([["Feature", "A", "B"], ["Price", "10", ""]]))
        // Standard Markdown comparison tables often leave the top-left header cell blank.
        #expect(ReplyPresentation.compare.accepts([["", "Option 1", "Option 2"], ["Price", "$10", "$12"]]))
        #expect(!ReplyPresentation.compare.accepts([["Feature", "", "Option 2"], ["Price", "$10", "$12"]]))
        #expect(!ReplyPresentation.metrics.accepts([["", "Value"], ["Total", "42"]]))
        #expect(!ReplyPresentation.email.accepts([["To", "Subject", "Message"], ["A", "B", ""]]))
    }

    @Test func malformedAndOversizedDataStaysATable() {
        for table in [two + "\n| Wed |", two + "\n| Wed | 3 | 4 |", two + "\n| Mon | 40 |",
                      two + "\n| Wed | nan |", two + "\n| Wed | -22 kg |", two + "\n| Wed | 1e100 |",
                      two + "\n| Wed | 1,200 |", two + "\n| Wed | 9999999999999999999 |",
                      two + "\n| " + String(repeating: "x", count: 600) + " | 10 |",
                      two + (1...40).map { "\n| Day \($0) | 4 |" }.joined()] {
            let block = ReplyFormat.blocks(of: "::trend{}\n" + table).first
            #expect(block?.presentation == nil)
            #expect(block?.kind == .table)
        }
        #expect(ReplyFormat.blocks(of: "::email{}\n" + three).first?.presentation == nil)
        #expect(ReplyFormat.blocks(of: "::compare{}\n" + two).first?.presentation == nil)
        #expect(ReplyFormat.blocks(of: "::trend{}\n" + two + "\n| Wed | -2.5 |").first?.presentation == .trend)
    }

    @MainActor @Test func mapIsOnlyAnAppleMapsQuery() throws {
        let address = "5 Market St & Elm #12?x=3&ll=4"
        let url = try #require(ReplyTableCard.mapSearch(address, name: address))
        let place = try #require(ReplyTableCard.mapSearch("Millennium Park, Chicago", name: "Lurie Garden"))
        #expect(URLComponents(url: place, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "Lurie Garden, Millennium Park, Chicago")
        #expect(url.host == "maps.apple.com")
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "q", value: address)])
    }

    @Test func flattenedGatewayPreviewKeepsTheTakeawayOrCardLabel() {
        let flat = "::products{} | name | price | detail | |---|---|---| | Dove | $18/day | 210 g"
        #expect(ReplyFormat.preview(of: flat) == "Products")
        #expect(ReplyFormat.preview(of: "**Try Lark.** " + flat) == "Try Lark.")
        #expect(ReplyFormat.preview(of: "::email{id=booking} | To | Subject | Message |") == "Email")
        #expect(ReplyFormat.preview(of: "Explain ::products{} please") == "Explain ::products{} please")
        #expect(ReplyFormat.preview(of: "::unknown{} | name | price |").contains("::unknown{}"))
        #expect(ReplyFormat.blocks(of: flat).allSatisfy { $0.presentation == nil })
    }

    @Test func copyPreservesTheTableAndCodeExamples() {
        let message = "Tuesday was busier.\n\n::trend{}\n" + two
        #expect(ReplyFormat.copyText(message) == "Tuesday was busier.\n\n" + two)
        #expect(ReplyFormat.preview(of: String(message.prefix(38))) == "Tuesday was busier.")
        #expect(ReplyFormat.preview(of: "::email{}\n| To | Subject") == "Email")
        let sample = "~~~\n" + message + "\n~~~"
        #expect(ReplyFormat.copyText(sample) == sample)
    }

    @Test func verticalDraftRetainsTheExactTextAndCannotSend() {
        let message = "::email{}\n| To | hello@field.example |\n| Subject | Red bag |\n| Message | Do you have red \\| green? |"
        let blocks = ReplyFormat.blocks(of: message)
        #expect(blocks.count == 1)
        #expect(blocks.first?.presentation == .email)
        #expect(ReplyFormat.rows(ofTable: blocks[0].text).last == ["hello@field.example", "Red bag", "Do you have red | green?"])
        #expect(ReplyFormat.blocks(of: message + "\n| CC | Other |").allSatisfy { $0.presentation == nil })
        #expect(ReplyFormat.blocks(of: message.replacingOccurrences(of: "To |", with: "BCC |")).allSatisfy { $0.presentation == nil })
    }

    @Test func emailParagraphsStayPlainText() {
        #expect(ReplyPresentation.draftMessage("Hello,<br><br>Thanks!<br>Alex") == "Hello,\n\nThanks!\nAlex")
        #expect(ReplyPresentation.draftMessage("<b>Text</b>") == "<b>Text</b>")
    }

    @Test func checkoutAcceptsBrandedMerchantsNamedPaymentsAndExactTotals() {
        let head = "::purchase{id=item}\nMerchant | Items | Delivery | Payment | Terms | Total\n--- | --- | --- | --- | --- | ---\n"
        func review(_ merchant: String, _ payment: String, _ total: String) -> String {
            head + "\(merchant) | 1 book | Home | \(payment) | Tax included | \(total)"
        }
        for (merchant, payment, total) in [
            ("field.example", "Visa 4242", "USD 19.24"),
            ("Field Bookshop (field.example)", "Work · Mastercard 4444", "USD 1,250.00"),
            ("Field Bookshop (field.example)", "Mastercard •••• 4444", "$19.24"),
            ("field.example", "Apple Pay", "EUR 19.24"),
            ("field.example", "Store Credit", "JPY 2500"),
            ("field.example", "Visa 4242", "USD 1,250.00")
        ] {
            #expect(ReplyPresentation.purchase.accepts([
                ["Merchant", "Items", "Delivery", "Payment", "Terms", "Total"],
                [merchant, "1 book", "Home", payment, "Tax included", total]
            ]))
            #expect(ReplyFormat.blocks(of: review(merchant, payment, total)).last?.presentation == .purchase)
        }
        // A URL, path relative merchant, raw PAN, zero and vague totals never render a card.
        for (merchant, payment, total) in [
            ("https://field.example", "Visa 4242", "USD 19.24"),
            ("field.example/pay", "Visa 4242", "USD 19.24"),
            ("[Field](https://field.example)", "Visa 4242", "USD 19.24"),
            ("[Field](field.example)", "Visa 4242", "USD 19.24"),
            ("billing field.example", "Visa 4242", "USD 19.24"),
            ("field.example", "Visa 4242424242424242", "USD 19.24"),
            ("field.example", "Visa 4242 4242 4242 4242", "USD 19.24"),
            ("field.example", "Visa 4242", "USD 0.00"),
            ("field.example", "Visa 4242", "$0.00"),
            ("field.example", "Visa 4242", "about $19"),
            ("field.example", "Visa 4242", "USD 19"),
            ("field.example", "Visa 4242", "USD -19.24"),
            ("field.example", "Visa 4242", "USD 19.24 or more"),
            ("field.example", "Visa 4242", "19.24"),
            ("field.example", "Visa 4242", "USD 19.")
        ] {
            #expect(!ReplyPresentation.purchase.accepts([
                ["Merchant", "Items", "Delivery", "Payment", "Terms", "Total"],
                [merchant, "1 book", "Home", payment, "Tax included", total]
            ]))
            #expect(ReplyFormat.blocks(of: review(merchant, payment, total)).last?.presentation == nil)
        }
    }

    @Test func paymentLabelsMaskOnlyAFourDigitSuffix() {
        #expect(ReplyPresentation.merchant("field.example:51100"))
        #expect(ReplyPresentation.merchant("Field Books (field.example:8443)"))
        #expect(!ReplyPresentation.merchant("field.example:0"))
        #expect(!ReplyPresentation.merchant("field.example:99999"))
        #expect(ReplyPresentation.maskedPayment("Visa 4242") == "Visa •••• 4242")
        #expect(ReplyPresentation.maskedPayment("Work · Mastercard 4444") == "Work · Mastercard •••• 4444")
        #expect(ReplyPresentation.maskedPayment("Mastercard •••• 4444") == "Mastercard •••• 4444")
        #expect(ReplyPresentation.maskedPayment("Apple Pay") == "Apple Pay")
        #expect(ReplyPresentation.maskedPayment("Store Credit") == "Store Credit")
        #expect(ReplyPresentation.maskedPayment("Apple Pay 3") == "Apple Pay 3")
        #expect(ReplyPresentation.maskedPayment("4242") == "•••• 4242")
    }

    @Test func checkoutNeedsAnIdentifiedReviewWithExactPaymentAndTotal() {
        let valid = "::purchase{id=book}\nMerchant | Items | Delivery | Payment | Terms | Total\n--- | --- | --- | --- | --- | ---\nfield.example | 1 book | Home | Visa 4242 | Tax included | USD 19.33"
        for (raw, bad) in [("id=book", ""), ("field.example", "https://field.example"),
                           ("Visa 4242", "Visa 4242424242424242"), ("USD 19.33", "USD 0.00"),
                           ("USD 19.33", "about $19"), ("Home", ""), ("1 book", "1\u{202e} book")] {
            #expect(ReplyFormat.blocks(of: valid.replacingOccurrences(of: raw, with: bad)).last?.presentation == nil)
        }
        let response = "Order confirmed.\n::outcome{id=123456abcdef result=page}"
        #expect(ReplyFormat.copyText(response) == "Order confirmed.")
        #expect(ReplyFormat.preview(of: response.replacingOccurrences(of: "\n", with: " ")) == "Order confirmed.")
        #expect(ReplyFormat.preview(of: "Arrives tomorrow. ::purchase{id=") == "Arrives tomorrow.")
        #expect(ReplyFormat.preview(of: "Hermie action 123456abcdef Place this") == "Action requested")
    }
}
