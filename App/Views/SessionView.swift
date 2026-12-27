import SwiftUI

struct SessionView: View {
    let session: SessionModel
    /// The monitor of the guest in this window.
    let number: Int
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Display(session: session, number: number)
            .overlay { status }
            .overlay(alignment: .bottom) { hint }
            .animation(.default, value: session.isPointerCaptured)
            .background(.black)
            .frame(minWidth: 320, minHeight: 240)
            .navigationTitle(number == 0 ? session.title : String(localized: "\(session.title), Display \(number + 1)"))
            .toolbar { toolbar }
            .focusedSceneValue(session)
            .alert("Cannot Connect the USB Device", isPresented: hasUSBError, presenting: session.usbError) { _ in
            } message: {
                Text($0)
            }
            .onChange(of: session.usbPorts > 0, initial: true) { _, hasPorts in
                if hasPorts { model.usb.watch() }
            }
            .onChange(of: session.openScreens) { _, open in
                if !open.contains(number) { dismiss() }
            }
            .onDisappear {
                if number == 0 { model.close(session.id) } else { session.closeScreen(number) }
            }
    }

    private var hasUSBError: Binding<Bool> {
        Binding { number == 0 && session.usbError != nil } set: { if !$0 { session.usbError = nil } }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button("Send Ctrl-Alt-Delete", systemImage: "keyboard") { session.sendControlAltDelete() }
                .help("Send Ctrl-Alt-Delete")
            Button("Actual Size", systemImage: "1.magnifyingglass") { session.keyView?.showActualSize() }
                .help("Actual Size")
            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                session.keyView?.window?.toggleFullScreen(nil)
            }
            .help("Full Screen")
        }
        .hidden(session.state != .connected)
        ToolbarItem {
            Menu("USB Devices", systemImage: "cable.connector") { USBMenu(session: session, usb: model.usb) }
                .help("USB Devices")
        }
        .hidden(session.state != .connected || session.usbPorts == 0)
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Button("Disconnect", systemImage: "xmark") { session.disconnect() }
                .help("Disconnect")
        }
        .hidden(session.state != .connected)
    }

    @ViewBuilder private var status: some View {
        switch session.state {
        case _ where number > 0: waiting
        case .connected: EmptyView()
        case .connecting:
            ProgressView("Connecting…")
                .padding(24)
                .glassEffect(in: .rect(cornerRadius: 20))
        case .needsPassword(let retry):
            PasswordPrompt(isRetry: retry) {
                session.connect(password: $0)
            } cancel: {
                dismiss()
            }
        case .failed(let message, let wasConnected):
            ended(wasConnected ? "Connection Lost" : "Cannot Connect", message)
        case .disconnected: ended("Disconnected", nil)
        }
    }

    /// The state of the session is in the main window; here only that of this display.
    @ViewBuilder private var waiting: some View {
        if session.screens[number] == nil {
            VStack(spacing: 12) {
                Image(systemName: "display.2")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Waiting for the virtual machine to turn on this display…")
                Text("It must have more than one display among its virtual hardware.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: 380)
            .glassEffect(in: .rect(cornerRadius: 20))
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
        if session.capturingScreen == number {
            Text("Press ⌃⌥ to release the pointer")
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect()
                .padding()
                .allowsHitTesting(false)
        } else if number == 0, session.state == .connected, let feature = session.unsupportedFeatures.first {
            Label("Part of the picture may be missing: \(feature)", systemImage: "exclamationmark.triangle")
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect()
                .padding()
                .allowsHitTesting(false)
        }
    }
}

/// A window left without its virtual machine.
struct ClosedSessionView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear.onAppear { dismiss() }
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
    let number: Int

    func makeNSView(context: Context) -> DisplayView { DisplayView(session: session, number: number) }
    func updateNSView(_ view: DisplayView, context: Context) {}
}
