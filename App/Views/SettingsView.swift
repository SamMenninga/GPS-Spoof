import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(Spoofer.self) private var spoofer
    @Environment(Refresher.self) private var refresher
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    RefreshSection()
                    PairingSection()
                    VPNSection()
                }
                .padding(20)
            }
            .background(Theme.paper)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Icon(.close) }
                        .accessibilityLabel("Close")
                }
            }
        }
        .tint(.primary)
        .task { await refresher.loadExpiry() }
    }
}

private struct Heading: View {
    let glyph: Glyph
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Icon(glyph, size: 16)
                Text(title).font(.title3.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Refresh

private struct RefreshSection: View {
    @Environment(Refresher.self) private var refresher
    @State private var appleId = ""
    @State private var password = ""

    var body: some View {
        @Bindable var refresher = refresher
        VStack(alignment: .leading, spacing: 16) {
            Heading(glyph: .refresh, title: headline, text: subtitle)

            if let credentials = refresher.credentials {
                HStack {
                    Icon(.user, size: 14)
                    Text(credentials.appleId).font(.subheadline).lineLimit(1)
                    Spacer()
                    Button("Sign out") { refresher.signOut() }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.plain)
                        .disabled(refresher.isWorking)
                }
                status
                Button {
                    Task {
                        await Notifier.requestPermission()
                        await refresher.refresh()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Icon(.refresh, size: 15)
                        Text("Refresh now")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(refresher.isWorking)
                Toggle("Refresh automatically in the last three days", isOn: $refresher.isAutomatic)
                    .font(.subheadline)
                    .tint(.gray)
            } else {
                VStack(spacing: 0) {
                    TextField("Apple Account email", text: $appleId)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                    Theme.line.frame(height: 1)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .padding(14)
                }
                .card()
                status
                Button("Sign in and refresh") {
                    let credentials = Credentials(
                        appleId: appleId.trimmingCharacters(in: .whitespaces), password: password
                    )
                    password = ""
                    Task { await refresher.signIn(credentials) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(appleId.isEmpty || password.isEmpty || refresher.isWorking)
            }

            DisclosureGroup("Sign-in helper server") {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Server address", text: $refresher.anisette)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .card()
                    Text("Apple expects sign-ins to carry device data that only a Mac can create. This server "
                        + "supplies it. It never receives your email or password. Change it if sign-in stops working.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 10)
            }
            .font(.subheadline)
        }
        .sheet(item: $refresher.twoFactor) { request in
            TwoFactorView(request: request)
                .presentationDetents([.medium, .large])
                .interactiveDismissDisabled()
        }
    }

    private var headline: String {
        switch refresher.daysLeft {
        case nil: "Refresh"
        case 0?: "Expires today"
        case 1?: "1 day left"
        case let days?: "\(days) days left"
        }
    }

    private var subtitle: String {
        let account = "Use the Apple Account that signed the IPA. The password is kept in this "
            + "iPhone's keychain and only used to sign in to Apple."
        guard let expiry = refresher.expiry else { return account }
        let date = expiry.formatted(date: .abbreviated, time: .shortened)
        return refresher.credentials == nil
            ? "This copy runs until \(date). " + account
            : "This copy runs until \(date). A refresh adds up to seven days and needs the VPN."
    }

    @ViewBuilder
    private var status: some View {
        switch refresher.phase {
        case .idle:
            EmptyView()
        case .working(let text):
            WorkingNote(text: text)
        case .done:
            HStack(spacing: 10) {
                Icon(.check, size: 14)
                Text("Refreshed").font(.subheadline)
            }
        case .failed(let error):
            ErrorNote(message: error.message)
        }
    }
}

private struct TwoFactorView: View {
    let request: Core.TwoFactorRequest

    @Environment(Refresher.self) private var refresher
    @State private var code = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Heading(glyph: .shield, title: "Enter the code", text: instructions)
                if let error = request.lastError {
                    ErrorNote(message: error)
                }
                if !request.unknown {
                    TextField("000000", text: $code)
                        .font(.system(.largeTitle, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($isFocused)
                        .padding(12)
                        .card()
                        .onChange(of: code) { _, value in
                            code = String(value.filter(\.isNumber).prefix(6))
                        }
                    Button("Continue") { send(.submit(code)) }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(code.count != 6)
                    option("Send a new code", .resend)
                }
                if request.unknown || request.sms {
                    option("Send a code to my devices", .devices)
                }
                ForEach(request.numbers) { number in
                    option("Text \(number.numberWithDialCode)", .sms(number.id))
                }
                option("Cancel", .cancel)
            }
            .padding(24)
        }
        .background(Theme.paper)
        .onAppear { isFocused = true }
    }

    private var instructions: String {
        if request.unknown { return "That did not work. Choose another way to get a code." }
        return request.sms
            ? "Apple sent a code by text message."
            : "Apple sent a code to your other devices, or shows it on this one."
    }

    private func option(_ title: String, _ answer: TwoFactorAnswer) -> some View {
        Button(title) { send(answer) }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 36)
    }

    private func send(_ answer: TwoFactorAnswer) {
        Task { await refresher.answer(answer) }
    }
}

// MARK: Pairing

private struct PairingSection: View {
    @Environment(Spoofer.self) private var spoofer
    @State private var pairing = PairingSession()
    @State private var isImporting = false
    @State private var importError: String?

    private var canPairHere: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(
                glyph: .link,
                title: spoofer.isPaired ? "Paired" : "Pair this iPhone",
                text: spoofer.isPaired
                    ? "Pair again only if the connection is rejected, for example after changing your passcode."
                    : "Pairing lets the app reach this iPhone's developer services. "
                        + "Turn on Developer Mode first, under Settings, Privacy & Security."
            )
            if pairing.isRunning {
                WorkingNote(text: "Waiting for this iPhone")
                Text("Leave this open, go to Settings, Privacy & Security, Developer Mode, "
                    + "and tap Pair with \(PairingSession.name).")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Cancel") { pairing.cancel() }
                    .buttonStyle(SecondaryButtonStyle())
            } else {
                if let error = importError ?? pairing.error {
                    ErrorNote(message: error)
                }
                if canPairHere {
                    Button(spoofer.isPaired ? "Pair again" : "Pair now") {
                        importError = nil
                        Task { await pairing.run(with: spoofer) }
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
                Button {
                    importError = nil
                    isImporting = true
                } label: {
                    HStack(spacing: 10) {
                        Icon(.importFile, size: 15)
                        Text("Import a pairing file")
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
                if !canPairHere {
                    Text("Create the file with iloader on your computer: Manage Pairing File, then export.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.item]) { result in
            Task {
                do {
                    try await spoofer.importPairing(from: result.get())
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
        .onDisappear { pairing.cancel() }
    }
}

// MARK: VPN

private struct VPNSection: View {
    private static let store = URL(string: "https://apps.apple.com/app/clash-mi/id6744321968")!
    /// Pinned to one commit, so the profile cannot change after it was reviewed.
    private static let profile = URL(string: "clashmi://install-config?url=https%3A%2F%2Fraw.githubusercontent.com"
        + "%2FStikDebug%2FStikDebug%2Fa70698fb4d720c8dfcbe98b444e28ebfb8fe2b36%2Floopback.yaml&name=loopback.yaml")!
    private static let connect = URL(string: "clashmi://connect")!
    private static let bundled = Bundle.main.url(forResource: "loopback", withExtension: "yaml")

    @Environment(\.openURL) private var openURL
    @State private var hasApp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(
                glyph: .shield,
                title: "Loopback VPN",
                text: "iOS does not let an app connect to its own iPhone directly. The free app Clash Mi "
                    + "loops the traffic back instead. Nothing is sent to a VPN server. "
                    + "It must be on, with Wi-Fi, while a location is set and during a refresh."
            )
            if hasApp {
                Button("Turn on the VPN") { openURL(Self.connect) }
                    .buttonStyle(SecondaryButtonStyle())
                Button("Add the loopback profile") { openURL(Self.profile) }
                    .buttonStyle(SecondaryButtonStyle())
            } else {
                Button {
                    openURL(Self.store)
                } label: {
                    HStack(spacing: 10) {
                        Icon(.external, size: 14)
                        Text("Get Clash Mi")
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            if let bundled = Self.bundled {
                ShareLink(item: bundled) {
                    Text("Export the profile as a file").underline()
                }
                .font(.footnote)
                .buttonStyle(.plain)
            }
        }
        .onAppear(perform: check)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            check()
        }
    }

    private func check() {
        hasApp = UIApplication.shared.canOpenURL(Self.connect)
    }
}
