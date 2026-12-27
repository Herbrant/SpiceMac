import Foundation
import Security
import Testing
@testable import SpiceClient

struct TicketTests {
    /// A 1024-bit key, as SPICE servers use, must be accepted and decrypt to the password.
    @Test func roundTrip() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024] as CFDictionary
        let privateKey = try #require(SecKeyCreateRandomKey(attributes, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let der = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        let ticket = try Ticket.encrypt(password: "secret", publicKey: Ticket.keyPrefix + der)
        #expect(ticket.count == 128)
        let text = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionOAEPSHA1, ticket as CFData, nil)
        #expect(text as Data? == Data("secret\0".utf8))
    }

    @Test func passwordTooLong() {
        #expect(throws: SessionError.authenticationFailed) {
            try Ticket.encrypt(password: String(repeating: "x", count: 61), publicKey: Ticket.keyPrefix)
        }
    }

    @Test func scancodes() {
        #expect(InputSender.wireCode(0x1E, down: true) == 0x1E)
        #expect(InputSender.wireCode(0x1E, down: false) == 0x9E)
        #expect(InputSender.wireCode(0x14B, down: true) == 0x4BE0)
        #expect(InputSender.wireCode(0x14B, down: false) == 0xCBE0)
    }
}
