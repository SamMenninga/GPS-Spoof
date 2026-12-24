import CoreLocation
import Foundation
import Observation
import UIKit

/// Owns the connection to the phone and the simulated location.
@MainActor
@Observable
final class Spoofer {
    enum Phase: Equatable {
        case idle
        case working(String)
        case active
        case failed(CoreError)
    }

    static let deviceAddress = "10.7.0.1"

    private(set) var phase = Phase.idle
    /// The place being simulated.
    private(set) var current: Place?
    private(set) var isPaired = Storage.isPaired
    private(set) var saved: [Place] = Storage.load("savedPlaces", default: [])
    let keepAlive = KeepAlive()

    /// Runs every so often while a location is held, when the app would otherwise be asleep.
    @ObservationIgnored var onHeartbeat: (() async -> Void)?
    @ObservationIgnored private var device: Core.Device?
    @ObservationIgnored private var connecting: Task<Core.Device, Error>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    /// Changes with every start and stop, so work for an older request can tell it is outdated.
    @ObservationIgnored private var request = 0

    var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    /// Whether iOS itself now reports the chosen place. Nil until the first reading.
    var isConfirmed: Bool? {
        guard phase == .active, let current, let reported = keepAlive.reported else { return nil }
        let target = CLLocation(latitude: current.latitude, longitude: current.longitude)
        return reported.distance(from: target) < 500
    }

    func start(_ place: Place) async {
        request += 1
        let request = self.request
        monitor?.cancel()
        let wasHolding = current != nil
        phase = .working(wasHolding ? "Moving" : "Connecting")
        do {
            try await apply(place, for: request)
            guard request == self.request else { return }
            if !wasHolding { keepAlive.begin() }
            current = place
            phase = .active
            watch(request)
        } catch {
            guard request == self.request else { return }
            release()
            phase = .failed(.wrap(error))
        }
    }

    func stop() async {
        request += 1
        let request = self.request
        monitor?.cancel()
        phase = .working("Restoring your location")
        do {
            try await Core.clearLocation()
        } catch {
            // Closing the connection ends the simulation as well.
            await disconnect()
        }
        guard request == self.request else { return }
        release()
        phase = .idle
    }

    func dismissError() {
        if case .failed = phase { phase = .idle }
    }

    private func release() {
        if current != nil { keepAlive.end() }
        current = nil
    }

    /// An idle session may have died while the app was asleep, so that one gets a second try.
    private func apply(_ place: Place, for request: Int) async throws {
        let isReused = device != nil
        do {
            try await applyOnce(place, for: request)
        } catch {
            guard isReused, request == self.request else { throw error }
            try await applyOnce(place, for: request)
        }
    }

    private func applyOnce(_ place: Place, for request: Int) async throws {
        let device = try await connect()
        if !device.imageMounted {
            try await loadImage(device, for: request)
        }
        // A newer start or stop owns the location now.
        guard request == self.request else { return }
        do {
            try await Core.setLocation(place.latitude, place.longitude)
        } catch {
            await disconnect()
            throw error
        }
    }

    private func show(_ text: String, for request: Int) {
        if request == self.request, isWorking { phase = .working(text) }
    }

    private func loadImage(_ device: Core.Device, for request: Int) async throws {
        // The phone locking itself would pause the app halfway.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        show("Downloading developer services", for: request)
        let folder = try await DeveloperImage.prepare(kind: device.imageKind) { [weak self] part in
            self?.show("Downloading developer services, \(Int(part * 100))%", for: request)
        }
        show("Loading developer services", for: request)
        do {
            try await Core.mountImage(at: folder)
        } catch {
            DeveloperImage.discard(kind: device.imageKind)
            await disconnect()
            throw error
        }
        show("Setting the location", for: request)
        self.device = Core.Device(
            osVersion: device.osVersion, productType: device.productType,
            imageKind: device.imageKind, imageMounted: true
        )
    }

    /// Reuses the open session. Parallel callers share one attempt.
    @discardableResult
    func connect() async throws -> Core.Device {
        if let device { return device }
        if let connecting { return try await connecting.value }
        guard isPaired else {
            throw CoreError(code: "pairing", message: "Pair this iPhone with the app first.")
        }
        let task = Task {
            let ports = await PortFinder.find()
            return try await Core.openSession(
                pairing: Storage.pairingFile, address: Self.deviceAddress, ports: ports
            )
        }
        connecting = task
        defer { connecting = nil }
        let device = try await task.value
        self.device = device
        return device
    }

    func disconnect() async {
        device = nil
        await Core.closeSession()
    }

    /// Notices a dropped connection and puts the location back, for up to about a minute.
    private func watch(_ request: Int) {
        monitor = Task {
            var beats = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, request == self.request, let place = current else { return }
                beats += 1
                if beats.isMultiple(of: 600) { Task { await onHeartbeat?() } }
                guard let status = try? await Core.locationStatus(), !status.active else { continue }
                await recover(place, for: request)
                guard request == self.request, phase == .active else { return }
            }
        }
    }

    private func recover(_ place: Place, for request: Int) async {
        var failure = CoreError(code: "device", message: "The connection was lost.")
        for attempt in 1...6 {
            guard !Task.isCancelled, request == self.request else { return }
            phase = .working("Reconnecting")
            await disconnect()
            do {
                try await apply(place, for: request)
                guard request == self.request else { return }
                phase = .active
                return
            } catch {
                failure = .wrap(error)
            }
            try? await Task.sleep(for: .seconds(attempt * 2))
        }
        guard !Task.isCancelled, request == self.request else { return }
        release()
        phase = .failed(failure)
        Notifier.post(
            "Your real location is showing", "The connection was lost: \(failure.message)"
        )
    }

    // MARK: Pairing

    func importPairing(from url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let keys = plist as? [String: Any],
              keys["private_key"] is Data, keys["public_key"] is Data else {
            throw CoreError(
                code: "pairing",
                message: "That is not a remote pairing file. It should contain a public and a private key."
            )
        }
        try data.write(to: Storage.pairingFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        await pairingChanged()
    }

    func pairingChanged() async {
        isPaired = Storage.isPaired
        await disconnect()
    }

    // MARK: Saved places

    func isSaved(_ place: Place) -> Bool {
        saved.contains { $0.id == place.id }
    }

    func toggleSaved(_ place: Place) {
        if isSaved(place) {
            saved.removeAll { $0.id == place.id }
        } else {
            saved.insert(place, at: 0)
        }
        Storage.save(saved, as: "savedPlaces")
    }
}
