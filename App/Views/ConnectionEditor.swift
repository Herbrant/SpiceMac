import SpiceProtocol
import SpiceTransport
import SwiftUI
import UniformTypeIdentifiers

struct ConnectionEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var connection: SavedConnection
    @State private var password = ""
    @State private var isChoosingCertificate = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $connection.name, prompt: Text("Optional"))
                TextField("Address", text: $connection.host, prompt: Text(verbatim: "vm.example.org"))
                    .onChange(of: connection.host) { fillFromURL() }
                TextField("Port", value: $connection.port, format: .number.grouping(.never))
                SecureField("Password", text: $password, prompt: Text("Asked when needed"))
            }
            Section {
                Toggle("Use TLS", isOn: $connection.usesTLS)
                if connection.usesTLS {
                    LabeledContent("CA certificate") {
                        if connection.certificateAuthority == nil {
                            Button("Choose…") { isChoosingCertificate = true }
                        } else {
                            Button("Remove") { connection.certificateAuthority = nil }
                        }
                    }
                    TextField(
                        "Certificate subject", text: Binding { connection.hostSubject ?? "" }
                            set: { connection.hostSubject = $0.isEmpty ? nil : $0 },
                        prompt: Text("Same as the address"))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    connection.host = connection.host.trimmingCharacters(in: .whitespaces)
                    model.store.save(connection, password: password)
                    dismiss()
                }
                .disabled(connection.host.trimmingCharacters(in: .whitespaces).isEmpty || connection.port == 0)
            }
        }
        .onAppear { password = Keychain.password(for: connection.id) ?? "" }
        .fileImporter(isPresented: $isChoosingCertificate, allowedContentTypes: [.x509Certificate, .text, .data]) {
            readCertificate($0)
        }
        .alert("The certificate cannot be used", isPresented: $error.isPresent, presenting: error) { _ in
        } message: { Text($0) }
    }

    /// Lets the user paste a whole `spice://` link as the address.
    private func fillFromURL() {
        guard connection.host.contains("://"), let url = URL(string: connection.host),
              let info = try? ConnectionInfo(url: url) else { return }
        connection.host = info.host
        connection.usesTLS = info.tlsPort != nil
        connection.port = info.tlsPort ?? info.port ?? connection.port
        if let secret = info.password { password = secret }
    }

    private func readCertificate(_ result: Result<URL, any Error>) {
        do {
            let text = try String(contentsOf: result.get(), encoding: .utf8)
            try CertificateAuthority.validate(text)
            connection.certificateAuthority = text
        } catch is TransportError {
            error = String(localized: "The CA certificate is not valid.")
        } catch {
            self.error = error.localizedDescription
        }
    }
}
