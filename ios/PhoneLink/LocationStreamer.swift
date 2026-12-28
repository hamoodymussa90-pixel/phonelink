import Foundation
import CoreLocation
import UIKit

/// Streams Core Location updates at about 1 Hz. Always authorization and the
/// location background mode allow updates while locked; they do not guarantee
/// uninterrupted execution of unrelated network or artwork work.
///
/// Liveness fixes:
///  - requests temporary FULL accuracy if the user granted only approximate
///    location (approximate = km-level error, looks like "not live GPS")
///  - re-sends the last known fix every 1.5 s while stationary; this is not a
///    new GPS fix, and `fixTs` remains the original measurement time
///  - exposes a human-readable status so the UI can show WHY GPS is degraded
final class LocationStreamer: NSObject, CLLocationManagerDelegate {

    var onLocation: ((CLLocation) -> Void)?
    var onStatus: ((String) -> Void)?

    private let manager = CLLocationManager()
    private var lastLocation: CLLocation?
    private var lastRestart = Date.distantPast
    private var lastSent: Date = .distantPast
    private var keepAliveTimer: Timer?

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.requestAlwaysAuthorization()
        manager.startUpdatingLocation()

        // Repeat the last fix for display continuity; this is not a new GPS
        // measurement, and the original fix timestamp is preserved.
        keepAliveTimer?.invalidate()
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let fix = self.lastLocation, fix.timestamp.timeIntervalSinceNow < -18,
               Date().timeIntervalSince(self.lastRestart) > 45,
               UIApplication.shared.applicationState == .active {
                self.lastRestart = Date()
                self.manager.stopUpdatingLocation()
                self.manager.startUpdatingLocation()
            }
            guard let location = self.lastLocation,
                  Date().timeIntervalSince(self.lastSent) >= 1.5 else { return }
            self.lastSent = Date()
            self.onLocation?(location)
        }
        publishStatus()
    }

    func stop() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            // These settings permit background location updates; iOS still
            // controls when the app is scheduled.
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            if manager.accuracyAuthorization == .reducedAccuracy {
                // User granted only approximate location — ask for full
                // accuracy for this session (purpose key in Info.plist).
                manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "Navigation")
            }
            manager.startUpdatingLocation()
        default:
            break
        }
        publishStatus()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        lastLocation = location
        // Throttle to 1 Hz.
        guard Date().timeIntervalSince(lastSent) >= 1.0 else { return }
        lastSent = Date()
        onLocation?(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("LocationStreamer: \(error.localizedDescription)")
        publishStatus()
    }

    private func publishStatus() {
        let auth: String
        switch manager.authorizationStatus {
        case .authorizedAlways: auth = "Always"
        case .authorizedWhenInUse: auth = "While Using ⚠️ (set to Always for lock-screen GPS)"
        case .denied: auth = "DENIED — enable in Settings > PhoneLink > Location"
        case .restricted: auth = "Restricted"
        case .notDetermined: auth = "Not requested yet"
        @unknown default: auth = "Unknown"
        }
        let precise = manager.accuracyAuthorization == .fullAccuracy
            ? "precise" : "APPROXIMATE ⚠️ — enable Precise Location in Settings"
        onStatus?("\(auth), \(precise)")
    }

    /// Protocol-v1 gps JSON for a CLLocation.
    static func gpsJSON(for location: CLLocation, destination: [String: Any] = [:], road: [String:Any] = [:]) -> String? {
        var payload: [String: Any] = [
            "type": "gps",
            "destination": destination,
            "ts": Date().timeIntervalSince1970,
            "fixTs": location.timestamp.timeIntervalSince1970,
            "lat": location.coordinate.latitude,
            "lon": location.coordinate.longitude,
            "speedMps": location.speed >= 0 ? location.speed : -1,
            "headingDeg": location.course >= 0 ? location.course : -1,
            "altitudeM": location.altitude,
            "hAccM": location.horizontalAccuracy
        ]
        payload.merge(road) { old,_ in old }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
