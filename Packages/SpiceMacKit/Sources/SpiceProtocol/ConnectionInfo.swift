import Foundation

/// Everything needed to open a session, whatever it comes from.
public struct ConnectionInfo: Sendable, Equatable {
    public struct Proxy: Sendable, Equatable {
        public var host: String
        public var port: UInt16
        public var user: String?
        public var password: String?

        public init(host: String, port: UInt16, user: String? = nil, password: String? = nil) {
            self.host = host
            self.port = port
            self.user = user
            self.password = password
        }
    }

    public enum ParseError: Error, Equatable {
        case notAConnectionFile
        case unsupportedType(String)
        case missingHost
        case missingPort
        case invalidValue(String)
    }

    public var title: String?
    /// Not always a DNS name: Proxmox puts an access token here.
    public var host: String
    public var port: UInt16?
    public var tlsPort: UInt16?
    public var password: String?
    public var proxy: Proxy?
    /// Goes through this SSH server, `user@host` or a name in the user's configuration. The address
    /// is then the one that the SSH server sees.
    public var sshServer: String?
    /// More arguments for `ssh`, which win over the others. For the tests.
    package var sshOptions: [String] = []
    /// Local sockets that lead to the ports of the server, once the tunnel is open.
    package var tunnel: [UInt16: String] = [:]
    /// PEM certificates that replace the system roots.
    public var certificateAuthority: String?
    /// Expected certificate subject, checked instead of the host name.
    public var hostSubject: String?
    /// Channels that must use TLS even when a plain port is available.
    public var secureChannels: Set<ChannelType> = []
    public var fullScreen = false
    /// The file asks to be deleted once read.
    public var deleteFile = false

    public init(host: String, port: UInt16? = nil, tlsPort: UInt16? = nil) {
        self.host = host
        self.port = port
        self.tlsPort = tlsPort
    }
}

extension ConnectionInfo {
    /// Parses a virt-viewer file, as downloaded from Proxmox VE or oVirt.
    public init(virtViewerFile text: String) throws {
        var values: [String: String] = [:]
        var section: Substring?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast()
            } else if section == "virt-viewer", let separator = line.firstIndex(of: "=") {
                let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                values[key] = Self.unescape(value)
            }
        }
        guard !values.isEmpty else { throw ParseError.notAConnectionFile }
        let type = values["type"] ?? ""
        guard type.lowercased() == "spice" else { throw ParseError.unsupportedType(type) }
        let host = try Self.host(values["host"])

        self.init(
            host: host, port: try Self.port("port", values["port"]),
            tlsPort: try Self.port("tls-port", values["tls-port"]))
        guard port != nil || tlsPort != nil else { throw ParseError.missingPort }
        title = values["title"].flatMap { $0.isEmpty ? nil : $0 }
        password = values["password"]
        proxy = try values["proxy"].flatMap { $0.isEmpty ? nil : try Self.proxy($0) }
        certificateAuthority = values["ca"].flatMap { $0.isEmpty ? nil : $0 }
        hostSubject = values["host-subject"].flatMap { $0.isEmpty ? nil : $0 }
        secureChannels = Self.channels(values["secure-channels"] ?? "")
        fullScreen = values["fullscreen"] == "1"
        deleteFile = values["delete-this-file"] == "1"
    }

    /// Parses `spice://host:port`, `spice://host?port=…&tls-port=…&password=…` and
    /// `spice+tls://host:port`.
    public init(url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "spice" || scheme == "spice+tls" else {
            throw ParseError.unsupportedType(url.scheme ?? "")
        }
        var host = try Self.host(components.host)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }

        self.init(host: host)
        let authorityPort = try components.port.map { number in
            guard let port = UInt16(exactly: number), port > 0 else { throw ParseError.invalidValue("port") }
            return port
        }
        if scheme == "spice" { port = authorityPort } else { tlsPort = authorityPort }
        for item in components.queryItems ?? [] {
            switch item.name {
            case "port": port = try Self.port(item.name, item.value)
            case "tls-port": tlsPort = try Self.port(item.name, item.value)
            case "password": password = item.value
            default: break
            }
        }
        password = password ?? components.password
        guard port != nil || tlsPort != nil else { throw ParseError.missingPort }
    }

    /// GLib key file escapes. A certificate is one line with `\n` between the PEM lines.
    private static func unescape(_ value: String) -> String {
        guard value.contains("\\") else { return value }
        var result = ""
        var iterator = value.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else {
                result.append(character)
                continue
            }
            switch iterator.next() {
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "s": result.append(" ")
            case "\\": result.append("\\")
            case let other?: result.append("\\"); result.append(other)
            case nil: result.append("\\")
            }
        }
        return result
    }

    /// A proxy gets it in the lines of an HTTP request: another line would be another header.
    private static func host(_ value: String?) throws -> String {
        guard let value, !value.isEmpty else { throw ParseError.missingHost }
        guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw ParseError.invalidValue("host")
        }
        return value
    }

    /// Unused ports are written as an empty value, 0 or -1.
    private static func port(_ key: String, _ value: String?) throws -> UInt16? {
        guard let value, !value.isEmpty, value != "0", value != "-1" else { return nil }
        guard let port = UInt16(value) else { throw ParseError.invalidValue(key) }
        return port
    }

    private static func proxy(_ value: String) throws -> Proxy {
        let text = value.contains("://") ? value : "http://\(value)"
        guard let components = URLComponents(string: text), components.scheme == "http",
              let host = components.host, !host.isEmpty,
              let port = UInt16(exactly: components.port ?? 3128) else {
            throw ParseError.invalidValue("proxy")
        }
        return Proxy(host: host, port: port, user: components.user, password: components.password)
    }

    private static func channels(_ value: String) -> Set<ChannelType> {
        let names: [String: ChannelType] = [
            "main": .main, "display": .display, "inputs": .inputs, "cursor": .cursor,
            "playback": .playback, "record": .record, "smartcard": .smartcard, "usbredir": .usbredir,
        ]
        let items = value.split { ";, ".contains($0) }.map(String.init)
        if items.contains("all") { return Set(names.values) }
        return Set(items.compactMap { names[$0] })
    }
}
