import Foundation
import Network
import Security
import Synchronization

/// Checks the server certificate against the authority and subject of the connection.
final class CertificateVerifier: Sendable {
    private let host: String
    /// Replace the system roots when present.
    private let anchors: [SecCertificate]?
    private let subject: String?
    private let failure = Mutex<String?>(nil)

    init(host: String, authority: String?, subject: String?) throws {
        self.host = host
        self.subject = subject
        anchors = try authority.map(Self.certificates)
    }

    var failureReason: String? { failure.withLock { $0 } }

    func verify(_ trust: SecTrust) -> Bool {
        let reason = check(trust)
        failure.withLock { $0 = reason }
        return reason == nil
    }

    /// Returns why the certificate is refused, or nil.
    private func check(_ trust: SecTrust) -> String? {
        // The expected subject replaces the host name, which is a token behind a Proxmox proxy.
        let policy = subject == nil
            ? SecPolicyCreateSSL(true, host as CFString)
            : SecPolicyCreateBasicX509()
        SecTrustSetPolicies(trust, policy)
        SecTrustSetNetworkFetchAllowed(trust, false)
        if let anchors {
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            return error?.localizedDescription ?? "invalid certificate"
        }
        guard let subject else { return nil }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              let expected = CertificateSubject(parsing: subject), expected == CertificateSubject(of: leaf) else {
            return "the certificate subject is not “\(subject)”"
        }
        return nil
    }

    static func certificates(inPEM text: String) throws -> [SecCertificate] {
        let certificates = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
            block.components(separatedBy: "-----END CERTIFICATE-----").first
                .flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
                .flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        }
        guard !certificates.isEmpty else { throw TransportError.invalidCertificateAuthority }
        return certificates
    }
}

/// Ordered attributes of a certificate subject, compared like the reference client does.
struct CertificateSubject: Equatable {
    struct Attribute: Equatable {
        let oid: String
        let value: String
    }

    private static let oids = [
        "CN": "2.5.4.3", "SN": "2.5.4.4", "SERIALNUMBER": "2.5.4.5", "C": "2.5.4.6", "L": "2.5.4.7",
        "ST": "2.5.4.8", "O": "2.5.4.10", "OU": "2.5.4.11", "DC": "0.9.2342.19200300.100.1.25",
        "EMAILADDRESS": "1.2.840.113549.1.9.1",
    ]

    let attributes: [Attribute]

    /// Parses `OU=PVE Cluster Node,O=Proxmox Virtual Environment,CN=host`, where a backslash
    /// protects the next character.
    init?(parsing text: String) {
        var parts: [String] = [""]
        var escaped = false
        for character in text {
            if escaped {
                parts[parts.count - 1].append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "," {
                parts.append("")
            } else {
                parts[parts.count - 1].append(character)
            }
        }
        var attributes: [Attribute] = []
        for part in parts {
            guard let separator = part.firstIndex(of: "="),
                  let oid = Self.oids[part[..<separator].trimmingCharacters(in: .whitespaces).uppercased()] else {
                return nil
            }
            attributes.append(Attribute(oid: oid, value: String(part[part.index(after: separator)...])))
        }
        self.attributes = attributes
    }

    init?(of certificate: SecCertificate) {
        let key = kSecOIDX509V1SubjectName
        guard let values = SecCertificateCopyValues(certificate, [key] as CFArray, nil) as? [String: Any],
              let entry = values[key as String] as? [String: Any],
              let items = entry[kSecPropertyKeyValue as String] as? [[String: Any]] else {
            return nil
        }
        attributes = items.compactMap { item in
            guard let oid = item[kSecPropertyKeyLabel as String] as? String,
                  let value = item[kSecPropertyKeyValue as String] as? String else { return nil }
            return Attribute(oid: oid, value: value)
        }
        guard attributes.count == items.count else { return nil }
    }
}

public enum CertificateAuthority {
    /// Throws when `text` holds no PEM certificate.
    public static func validate(_ text: String) throws {
        _ = try CertificateVerifier.certificates(inPEM: text)
    }
}
