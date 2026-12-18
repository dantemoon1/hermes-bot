import CoreLocation

extension CLAuthorizationStatus {
    var allowed: Bool { self == .authorizedWhenInUse || self == .authorizedAlways }
}

/// Created on the main run loop only for an explicit grant or a single fix.
/// Never request Always, launch background updates, or persist a location.
@MainActor
final class OutingLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var reply: CheckedContinuation<CLLocation?, Never>?
    private var timeout: Task<Void, Never>?
    private var asking = false

    func read(authorizeOnly: Bool = false) async -> CLLocation? {
        guard !Task.isCancelled else { return nil }
        asking = authorizeOnly
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                reply = continuation
                manager.delegate = self
                if asking && manager.authorizationStatus == .notDetermined {
                    manager.requestWhenInUseAuthorization()
                } else if !asking && manager.authorizationStatus.allowed {
                    manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                    manager.requestLocation()
                } else {
                    finish(nil)
                    return
                }
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(authorizeOnly ? 90 : 12))
                    guard !Task.isCancelled else { return }
                    self?.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(nil) }
        }
    }

    private func finish(_ location: CLLocation?) {
        manager.delegate = nil
        manager.stopUpdatingLocation()
        timeout?.cancel()
        timeout = nil
        reply?.resume(returning: location)
        reply = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus != .notDetermined && (asking || !manager.authorizationStatus.allowed) { finish(nil) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { finish(nil) }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        finish(manager.authorizationStatus.allowed ? locations.last : nil)
    }

    nonisolated static func usable(_ fix: CLLocation, now: Date = .now, precise: Bool = false) -> Bool {
        CLLocationCoordinate2DIsValid(fix.coordinate) && (0...60).contains(now.timeIntervalSince(fix.timestamp))
            && (0...(precise ? 100 : 3000)).contains(fix.horizontalAccuracy)
    }
}
