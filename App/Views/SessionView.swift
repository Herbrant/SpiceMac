import SwiftUI

struct SessionView: View {
    let session: SessionModel
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Display(session: session)
            .overlay { status }
            .overlay(alignment: .bottom) { hint }
            .animation(.default, value: session.isPointerCaptured)
            .background(.black)
            .frame(minWidth: 320, minHeight: 240)
            .navigationTitle(session.title)
            .toolbar { toolbar }
            .focusedSceneValue(session)
            .onDisappear { model.close(session.id) }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button("Send Ctrl-Alt-Delete", systemImage: "keyboard") { session.sendControlAltDelete() }
                .help("Send Ctrl-Alt-Delete")
            Button("Actual Size", systemImage: "1.magnifyingglass") { session.display?.showActualSize() }
                .help("Actual Size")
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                session.display?.window?.toggleFullScreen(nil)
            }
            .help("Full Screen")
        }
        .hidden(session.state != .connected)
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Button("Disconnect", systemImage: "xmark") { session.disconnect() }
                .help("Disconnect")
        }
        .hidden(session.state != .connected)
    }

    @ViewBuilder private var status: some View {
        switch session.state {
        case .connected: EmptyView()
        case .connecting:
            ProgressView("Connecting…")
                .padding(24)
                .glassEffect(in: .rect(cornerRadius: 20))
        case .needsPassword(let retry):
            PasswordPrompt(isRetry: retry) {
                session.connect(password: $0)
            } cancel: {
                dismissWindow()
            }
        case .failed(let message, let wasConnected):
            ended(wasConnected ? "Connection Lost" : "Cannot Connect", message)
        case .disconnected: ended("Disconnected", nil)
        }
    }

    private func ended(_ title: LocalizedStringKey, _ message: String?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: message == nil ? "display" : "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            Button("Reconnect") { session.connect() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(maxWidth: 380)
        .glassEffect(in: .rect(cornerRadius: 20))
    }

    @ViewBuilder private var hint: some View {
        if session.isPointerCaptured {
            Text("Press ⌃⌥ to release the pointer")
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect()
                .padding()
                .allowsHitTesting(false)
        } else if session.state == .connected, let feature = session.unsupportedFeatures.first {
            Label("Part of the picture may be missing: \(feature)", systemImage: "exclamationmark.triangle")
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect()
                .padding()
                .allowsHitTesting(false)
        }
    }
}

private struct PasswordPrompt: View {
    let isRetry: Bool
    let connect: (String) -> Void
    let cancel: () -> Void
    @State private var password = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Password Required")
                .font(.headline)
            if isRetry {
                Text("The password is wrong or has expired.")
                    .foregroundStyle(.secondary)
            }
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { connect(password) }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { connect(password) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
        .glassEffect(in: .rect(cornerRadius: 20))
        .onAppear { isFocused = true }
    }
}

private struct Display: NSViewRepresentable {
    let session: SessionModel

    func makeNSView(context: Context) -> DisplayView { DisplayView(session: session) }
    func updateNSView(_ view: DisplayView, context: Context) {}
}
