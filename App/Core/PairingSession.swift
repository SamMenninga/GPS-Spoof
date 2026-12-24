import Observation
import UIKit

/// Pairs the iPhone with this app from iOS Settings, without a computer.
@MainActor
@Observable
final class PairingSession {
    static let name = "Elsewhere"

    private(set) var isRunning = false
    private(set) var error: String?

    @ObservationIgnored private let advertiser = PairingAdvertiser()

    func run(with spoofer: Spoofer) async {
        guard !isRunning else { return }
        isRunning = true
        error = nil
        // The user has to leave for Settings while the app keeps answering.
        spoofer.keepAlive.begin()
        let task = UIApplication.shared.beginBackgroundTask(withName: "Pairing")
        defer {
            advertiser.stop()
            spoofer.keepAlive.end()
            UIApplication.shared.endBackgroundTask(task)
            isRunning = false
        }

        // Written next to the working file, which stays in place until pairing succeeds.
        let output = Storage.folder.appending(path: "pairing-new.plist")
        do {
            advertiser.start(try await Core.beginPairing(name: Self.name))
            _ = try await Core.waitForPairing(output: output)
            try? FileManager.default.removeItem(at: Storage.pairingFile)
            try FileManager.default.moveItem(at: output, to: Storage.pairingFile)
            await spoofer.pairingChanged()
        } catch {
            let failure = CoreError.wrap(error)
            if failure.code != "cancelled" { self.error = failure.message }
        }
    }

    func cancel() {
        guard isRunning else { return }
        Core.cancelPairing()
    }
}
