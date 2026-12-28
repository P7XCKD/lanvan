import Foundation
import Combine
import CoreLocation

/// Optional low-power location keep-alive so iOS does not suspend the embedded server
/// while running in the background (primarily for sideloaded / LiveContainer usage).
/// Starts location updates only when enabled AND the server is running, and stops immediately on shutdown.
public final class BackgroundKeepAliveManager: NSObject, ObservableObject, CLLocationManagerDelegate, @unchecked Sendable {
    public static let shared = BackgroundKeepAliveManager()

    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()
    private var wantsActive = false

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
    }

    public func start() {
        DispatchQueue.main.async {
            self.wantsActive = true
            let status = self.manager.authorizationStatus
            self.authorizationStatus = status

            switch status {
            case .notDetermined:
                self.manager.requestAlwaysAuthorization()
            case .authorizedAlways:
                self.beginLocationUpdates()
            #if os(iOS)
            case .authorizedWhenInUse:
                self.beginLocationUpdates()
            #endif
            default:
                self.isActive = false
            }
        }
    }

    public func stop() {
        DispatchQueue.main.async {
            self.wantsActive = false
            self.manager.stopUpdatingLocation()
            #if os(iOS)
            self.manager.allowsBackgroundLocationUpdates = false
            #endif
            self.isActive = false
        }
    }

    private func beginLocationUpdates() {
        #if os(iOS)
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        #endif
        manager.startUpdatingLocation()
        isActive = true
        DiagnosticLogger.shared.log("KEEPALIVE", "Started background location keep-alive (auth=\(manager.authorizationStatus.rawValue))")
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async {
            self.authorizationStatus = manager.authorizationStatus
            #if os(iOS)
            let isAuthorized = manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse
            #else
            let isAuthorized = manager.authorizationStatus == .authorizedAlways
            #endif
            if self.wantsActive && isAuthorized {
                self.beginLocationUpdates()
            } else if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
                self.isActive = false
            }
        }
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Keep running; transient location errors should not crash the server
    }
}
