import CoreLocation
import Observation

/// Receiving location updates keeps the app running in the background, and
/// shows what the iPhone actually reports to every app.
@MainActor
@Observable
final class KeepAlive: NSObject {
    private(set) var reported: CLLocation?
    private(set) var isDenied = false

    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private var users = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        isDenied = [.denied, .restricted].contains(manager.authorizationStatus)
    }

    func begin() {
        users += 1
        guard users == 1 else { return }
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.startUpdatingLocation()
    }

    func end() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        manager.stopUpdatingLocation()
        reported = nil
    }
}

extension KeepAlive: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in
            if users > 0 { reported = last }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            isDenied = [.denied, .restricted].contains(status)
            if users > 0, !isDenied { self.manager.startUpdatingLocation() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
