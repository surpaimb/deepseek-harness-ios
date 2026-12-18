import Foundation

#if os(iOS)
import CoreLocation
#endif

public struct NativeLocation: Codable, Sendable, Equatable {
    public let latitude: Double
    public let longitude: Double
    public let horizontalAccuracy: Double
    public let timestamp: Date
    public let isReducedAccuracy: Bool
}

extension NativeCapabilities {
    /// Requests one foreground location fix after the host obtains permission.
    public func currentLocation() async throws -> NativeLocation {
        try requireReadAccess(.location)
        #if os(iOS)
        let fix = try await NativeLocationRequest().currentLocation()
        try requireReadAccess(.location)
        return fix
        #else
        throw NativeCapabilityError.unavailable(.location, .unsupported)
        #endif
    }
}

#if os(iOS)
@MainActor
final class NativeLocationRequest: NSObject {
    private let manager = CLLocationManager()
    private var authorization: AsyncThrowingStream<NativeCapabilityStatus, Error>.Continuation?
    private var location: AsyncThrowingStream<NativeLocation, Error>.Continuation?

    override init() {
        super.init()
        manager.delegate = self
    }

    static func status(of manager: CLLocationManager) -> NativeCapabilityStatus {
        switch manager.authorizationStatus {
        case .notDetermined: return .requiresAuthorization
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorizedAlways, .authorizedWhenInUse:
            return manager.accuracyAuthorization == .reducedAccuracy ? .limited : .available
        @unknown default: return .unsupported
        }
    }

    func requestAuthorization() async throws -> NativeCapabilityStatus {
        try Task.checkCancellation()
        let current = Self.status(of: manager)
        guard current == .requiresAuthorization else { return current }
        let result = AsyncThrowingStream<NativeCapabilityStatus, Error> { authorization = $0 }
        defer { authorization = nil }
        manager.requestWhenInUseAuthorization()
        return try await receiveNativeValue(from: result, capability: .location, timeoutSeconds: 60)
    }

    func currentLocation() async throws -> NativeLocation {
        try Task.checkCancellation()
        let current = Self.status(of: manager)
        guard current == .available || current == .limited else {
            throw NativeCapabilityError.unavailable(.location, current)
        }
        let result = AsyncThrowingStream<NativeLocation, Error> { location = $0 }
        defer {
            manager.stopUpdatingLocation()
            location = nil
        }
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestLocation()
        return try await receiveNativeValue(from: result, capability: .location, timeoutSeconds: 20)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = Self.status(of: manager)
        if status != .requiresAuthorization {
            authorization?.yield(status)
            authorization?.finish()
        }
        if status != .available && status != .limited {
            location?.finish(throwing: NativeCapabilityError.unavailable(.location, status))
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let status = Self.status(of: manager)
        guard status == .available || status == .limited else {
            location?.finish(throwing: NativeCapabilityError.unavailable(.location, status))
            return
        }
        guard let fix = locations.last, CLLocationCoordinate2DIsValid(fix.coordinate),
              fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0 else {
            location?.finish(throwing: NativeCapabilityError.locationUnavailable)
            return
        }
        location?.yield(NativeLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                                       horizontalAccuracy: fix.horizontalAccuracy,
                                       timestamp: fix.timestamp, isReducedAccuracy: status == .limited))
        location?.finish()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let status = Self.status(of: manager)
        if status != .available && status != .limited {
            location?.finish(throwing: NativeCapabilityError.unavailable(.location, status))
        } else {
            location?.finish(throwing: error)
        }
    }
}

// Core Location delivers delegate calls on the run loop that created the manager.
#if compiler(>=6.0)
extension NativeLocationRequest: @preconcurrency CLLocationManagerDelegate {}
#else
extension NativeLocationRequest: CLLocationManagerDelegate {}
#endif
#endif
