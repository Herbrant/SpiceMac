import Foundation
import Testing
@testable import SpiceProtocol

struct ConnectionInfoTests {
    static let proxmoxFile = """
        [virt-viewer]
        tls-port=61000
        type=spice
        title=VM 100 - debian
        proxy=http://pve.example.org:3128
        toggle-fullscreen=Shift+F11
        delete-this-file=1
        secure-attention=Ctrl+Alt+Ins
        release-cursor=Ctrl+Alt+R
        host=pvespiceproxy:65A1B2C3:100:pve::c2lnbmF0dXJl/+=
        password=0123456789abcdef
        host-subject=OU=PVE Cluster Node,O=Proxmox Virtual Environment,CN=pve.example.org
        ca=-----BEGIN CERTIFICATE-----\\nMIIB\\n-----END CERTIFICATE-----\\n
        """

    @Test func proxmoxFile() throws {
        let info = try ConnectionInfo(virtViewerFile: Self.proxmoxFile)
        #expect(info.host == "pvespiceproxy:65A1B2C3:100:pve::c2lnbmF0dXJl/+=")
        #expect(info.port == nil)
        #expect(info.tlsPort == 61000)
        #expect(info.proxy == .init(host: "pve.example.org", port: 3128))
        #expect(info.title == "VM 100 - debian")
        #expect(info.password == "0123456789abcdef")
        #expect(info.hostSubject == "OU=PVE Cluster Node,O=Proxmox Virtual Environment,CN=pve.example.org")
        #expect(info.certificateAuthority == "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n")
        #expect(info.deleteFile)
    }

    @Test func fileVariants() throws {
        let info = try ConnectionInfo(virtViewerFile: """
            # comment\r
            [virt-viewer]\r
            type = spice\r
            host = 10.0.0.1\r
            port = 5900\r
            tls-port = -1\r
            fullscreen = 1\r
            secure-channels = main;inputs\r
            [ovirt]\r
            host = ignored\r
            """)
        #expect(info.host == "10.0.0.1")
        #expect(info.port == 5900)
        #expect(info.tlsPort == nil)
        #expect(info.fullScreen)
        #expect(!info.deleteFile)
        #expect(info.secureChannels == [.main, .inputs])
    }

    /// Nothing can be added to the request for the proxy.
    @Test func hostsOfOneLine() throws {
        #expect(throws: ConnectionInfo.ParseError.invalidValue("host")) {
            try ConnectionInfo(virtViewerFile: "[virt-viewer]\ntype=spice\nport=1\nhost=a\\r\\nX-Header: 1")
        }
        for host in ["a%0D%0Ab", "a%E2%80%AEb"] {
            let url = try #require(URL(string: "spice://\(host):5900"))
            #expect(throws: ConnectionInfo.ParseError.self) { try ConnectionInfo(url: url) }
        }
    }

    @Test func rejectedFiles() {
        func error(_ text: String) -> ConnectionInfo.ParseError? {
            #expect(throws: ConnectionInfo.ParseError.self) { try ConnectionInfo(virtViewerFile: text) }
        }
        #expect(error("hello") == .notAConnectionFile)
        #expect(error("[virt-viewer]\ntype=vnc\nhost=a\nport=1") == .unsupportedType("vnc"))
        #expect(error("[virt-viewer]\ntype=spice\nport=1") == .missingHost)
        #expect(error("[virt-viewer]\ntype=spice\nhost=a") == .missingPort)
        #expect(error("[virt-viewer]\ntype=spice\nhost=a\nport=70000") == .invalidValue("port"))
        #expect(error("[virt-viewer]\ntype=spice\nhost=a\nport=1\nproxy=ftp://b") == .invalidValue("proxy"))
    }

    @Test func urls() throws {
        func parse(_ text: String) throws -> ConnectionInfo { try ConnectionInfo(url: #require(URL(string: text))) }
        #expect(try parse("spice://vm.local:5900") == ConnectionInfo(host: "vm.local", port: 5900))
        #expect(try parse("spice+tls://vm.local:5901") == ConnectionInfo(host: "vm.local", tlsPort: 5901))
        #expect(try parse("spice://[::1]:5900").host == "::1")
        let info = try parse("spice://vm.local?port=5900&tls-port=5901&password=a%20b")
        #expect(info.port == 5900)
        #expect(info.tlsPort == 5901)
        #expect(info.password == "a b")
        #expect(throws: ConnectionInfo.ParseError.missingPort) { try parse("spice://vm.local") }
        #expect(throws: ConnectionInfo.ParseError.unsupportedType("vnc")) { try parse("vnc://vm.local:5900") }
    }
}
