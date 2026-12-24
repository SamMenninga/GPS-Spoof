import Foundation
import Observation
import UIKit
import UserNotifications

/// Renews the seven-day profile of this app from inside the app.
@MainActor
@Observable
final class Refresher {
    enum Phase: Equatable {
        case idle
        case working(String)
        case done
        case failed(CoreError)
    }

    static let defaultAnisette = "https://ani.iloader.app"
    private static let dueWithin: TimeInterval = 3 * 24 * 60 * 60
    private static let retryAfter: TimeInterval = 6 * 60 * 60

    private(set) var phase = Phase.idle
    private(set) var expiry: Date?
    private(set) var credentials = Credentials.load()
    var twoFactor: Core.TwoFactorRequest?

    var isAutomatic: Bool = UserDefaults.standard.object(forKey: "autoRefresh") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isAutomatic, forKey: "autoRefresh") }
    }

    var anisette: String = UserDefaults.standard.string(forKey: "anisette") ?? Refresher.defaultAnisette {
        didSet { UserDefaults.standard.set(anisette, forKey: "anisette") }
    }

    @ObservationIgnored private weak var spoofer: Spoofer?
    @ObservationIgnored private var lastAttempt = Date.distantPast

    private let profilePath = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision")
    private let executablePath = Bundle.main.executablePath ?? ""

    var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    /// Full days left, rounded down. Nil when the app is not signed with a profile.
    var daysLeft: Int? {
        expiry.map { max(0, Int($0.timeIntervalSinceNow / 86_400)) }
    }

    func attach(to spoofer: Spoofer) {
        self.spoofer = spoofer
        spoofer.onHeartbeat = { [weak self] in await self?.refreshIfDue() }
    }

    /// The bundled profile is outdated after a refresh, so the last known date counts if it is later.
    func loadExpiry() async {
        guard let profilePath, let bundled = try? await Core.profileInfo(profile: profilePath) else {
            return
        }
        let known = UserDefaults.standard.object(forKey: "expiry") as? Date
        expiry = max(bundled.expiryDate, known ?? .distantPast)
    }

    func signIn(_ credentials: Credentials) async {
        do {
            try credentials.save()
        } catch {
            phase = .failed(.wrap(error))
            return
        }
        self.credentials = credentials
        await refresh()
    }

    func signOut() {
        Credentials.delete()
        try? FileManager.default.removeItem(at: Storage.signInState)
        credentials = nil
        phase = .idle
    }

    func refreshIfDue() async {
        await loadExpiry()
        guard isAutomatic, credentials != nil, spoofer?.isPaired == true, let expiry,
              expiry.timeIntervalSinceNow < Self.dueWithin,
              -lastAttempt.timeIntervalSinceNow > Self.retryAfter else { return }
        await refresh()
    }

    func refresh() async {
        guard !isWorking, let credentials, let spoofer else { return }
        guard let profilePath else {
            phase = .failed(CoreError(code: "unsigned", message: "This copy is not signed with a profile."))
            return
        }
        lastAttempt = .now
        phase = .working("Connecting to this iPhone")
        spoofer.keepAlive.begin()
        defer {
            spoofer.keepAlive.end()
            twoFactor = nil
        }

        let request = Core.RefreshRequest(
            appleId: credentials.appleId, password: credentials.password, anisetteUrl: anisette,
            stateDirectory: Storage.signInState.path, profilePath: profilePath,
            executablePath: executablePath
        )
        do {
            try await connect(spoofer, profile: profilePath)
            let profile = try await Core.refreshProfile(request) { [weak self] event in
                Task { @MainActor [weak self] in self?.handle(event) }
            }
            remember(profile.expiryDate)
            phase = .done
        } catch {
            phase = .failed(.wrap(error))
            if UIApplication.shared.applicationState != .active {
                Notifier.post("Refresh failed", error.localizedDescription)
            }
        }
    }

    /// A session left over from before the VPN dropped still looks open, so test it first.
    private func connect(_ spoofer: Spoofer, profile: String) async throws {
        try await spoofer.connect()
        do {
            _ = try await Core.installedProfile(profile: profile, executable: executablePath)
        } catch where spoofer.current == nil {
            await spoofer.disconnect()
            try await spoofer.connect()
        }
    }

    private func handle(_ event: Core.Event) {
        guard isWorking else { return }
        switch event {
        case .stage(let text):
            phase = .working(text)
        case .twoFactor(let request):
            phase = .working("Waiting for your code")
            twoFactor = request
            if UIApplication.shared.applicationState != .active {
                Notifier.post("Code needed", "Open Elsewhere to finish the refresh.")
            }
        }
    }

    func answer(_ answer: TwoFactorAnswer) async {
        twoFactor = nil
        phase = .working(answer.action == "submit" ? "Checking the code" : "Contacting Apple")
        try? await Core.answerTwoFactor(answer)
    }

    private func remember(_ date: Date) {
        expiry = date
        UserDefaults.standard.set(date, forKey: "expiry")
        Notifier.scheduleExpiry(date)
    }
}

enum Notifier {
    static func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    static func post(_ title: String, _ body: String) {
        add(UUID().uuidString, title, body, trigger: nil)
    }

    static func scheduleExpiry(_ date: Date) {
        let delay = date.timeIntervalSinceNow - 2 * 86_400
        guard delay > 0 else { return }
        add(
            "expiry", "Elsewhere expires in two days", "Turn on the VPN and open the app to refresh it.",
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        )
    }

    private static func add(_ id: String, _ title: String, _ body: String, trigger: UNNotificationTrigger?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        )
    }
}
