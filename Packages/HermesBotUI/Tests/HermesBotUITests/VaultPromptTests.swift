import Foundation
import Testing
@testable import HermesBotUI

struct VaultPromptTests {
    @Test func aLoginNeedsATrimmedIdentifierAndAPassword() {
        #expect(VaultLoginValidation.identifier("  me@example.com \n") == "me@example.com")
        #expect(VaultLoginValidation.isValid(identifier: " me@example.com ", password: "hunter2"))
        // A password keeps its own spaces: only its being there matters.
        #expect(VaultLoginValidation.isValid(identifier: "me", password: " with space "))
        #expect(!VaultLoginValidation.isValid(identifier: "   ", password: "hunter2"))
        #expect(!VaultLoginValidation.isValid(identifier: "", password: "hunter2"))
        #expect(!VaultLoginValidation.isValid(identifier: "me@example.com", password: ""))
        #expect(!VaultLoginValidation.isValid(identifier: "", password: ""))
    }

    @Test func aCodeIsOneToSixtyFourPrintableCharacters() {
        #expect(VaultCodeValidation.isValid("482910"))
        #expect(VaultCodeValidation.isValid(" 482910 "))
        #expect(VaultCodeValidation.isValid("ABC-123"))
        #expect(VaultCodeValidation.isValid("482 910"))
        #expect(VaultCodeValidation.isValid(String(repeating: "9", count: 64)))
        #expect(!VaultCodeValidation.isValid(String(repeating: "9", count: 65)))
        #expect(!VaultCodeValidation.isValid(""))
        #expect(!VaultCodeValidation.isValid("   "))
        // Nothing that would act on the card, even in the middle.
        #expect(!VaultCodeValidation.isValid("48\n2910"))
        #expect(!VaultCodeValidation.isValid("4829\t10"))
        #expect(!VaultCodeValidation.isValid("4829\u{7}10"))
    }

    @Test func whatIsTypedIsCleanedAsItComes() {
        #expect(VaultCodeValidation.clean("482910") == "482910")
        #expect(VaultCodeValidation.clean(" 482 910 ") == " 482 910 ")
        #expect(VaultCodeValidation.clean("48\n29\t10") == "482910")
        #expect(VaultCodeValidation.clean("4829\u{7}10") == "482910")
        // No more than a code can be.
        let long = String(repeating: "9", count: 100)
        #expect(VaultCodeValidation.clean(long) == String(repeating: "9", count: 64))
    }
}
