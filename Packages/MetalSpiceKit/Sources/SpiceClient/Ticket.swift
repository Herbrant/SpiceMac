import Foundation
import Security
import SpiceProtocol

/// The password encrypted with the key the server creates for each connection.
enum Ticket {
    static let maximumPasswordLength = 60
    /// ASN.1 prefix of a 1024-bit RSA SubjectPublicKeyInfo; the PKCS#1 key wanted by Security
    /// follows it.
    static let keyPrefix = Data([
        0x30, 0x81, 0x9F, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01,
        0x05, 0x00, 0x03, 0x81, 0x8D, 0x00,
    ])

    static func encrypt(password: String, publicKey: Data) throws -> Data {
        guard password.utf8.count <= maximumPasswordLength else { throw SessionError.authenticationFailed }
        guard publicKey.starts(with: keyPrefix) else { throw MalformedData("unexpected public key") }
        let attributes = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ] as CFDictionary
        let der = Data(publicKey.dropFirst(keyPrefix.count)) as CFData
        let text = Data(password.utf8 + [0]) as CFData
        guard let key = SecKeyCreateWithData(der, attributes, nil),
              let ticket = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, text, nil) else {
            throw MalformedData("unusable public key")
        }
        return ticket as Data
    }
}
