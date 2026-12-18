import Foundation

#if os(iOS)
import CoreLocation
import MapKit
import UIKit
#endif

public enum NativeMapInputError: Error, Equatable, Sendable {
    case invalidCoordinate
    case invalidSearchQuery
    case invalidSearchRadius
    case invalidSearchLimit
    case identicalRouteEndpoints
}

public struct NativeMapCoordinate: Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) throws {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw NativeMapInputError.invalidCoordinate
        }
        self.latitude = latitude
        self.longitude = longitude
    }
}

public struct NativeMapSearch: Equatable, Sendable {
    public let query: String
    public let center: NativeMapCoordinate
    public let radiusMeters: Double
    public let limit: Int

    public init(query: String, center: NativeMapCoordinate, radiusMeters: Double, limit: Int = 5) throws {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 256,
              query.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NativeMapInputError.invalidSearchQuery
        }
        guard (100...50_000).contains(radiusMeters) else { throw NativeMapInputError.invalidSearchRadius }
        guard (1...10).contains(limit) else { throw NativeMapInputError.invalidSearchLimit }
        self.query = query
        self.center = center
        self.radiusMeters = radiusMeters
        self.limit = limit
    }
}

public struct NativeMapPlace: Equatable, Sendable {
    public let name: String?
    public let address: String?
    public let coordinate: NativeMapCoordinate
}

public struct NativeMapRoute: Equatable, Sendable {
    public enum TravelMode: String, Sendable, CaseIterable {
        case walking, driving, cycling, transit
    }

    public let origin: NativeMapCoordinate
    public let destination: NativeMapCoordinate
    public let travelMode: TravelMode

    public init(origin: NativeMapCoordinate, destination: NativeMapCoordinate, travelMode: TravelMode) throws {
        let sameLatitude = origin.latitude == destination.latitude
        let sameLongitude = origin.longitude == destination.longitude ||
            abs(origin.longitude - destination.longitude) == 360
        let atPole = abs(origin.latitude) == 90
        guard !(sameLatitude && (sameLongitude || atPole)) else {
            throw NativeMapInputError.identicalRouteEndpoints
        }
        self.origin = origin
        self.destination = destination
        self.travelMode = travelMode
    }
}

extension NativeCapabilities {
    /// Sends the user-approved query and search region to Apple Maps for use in the host's Apple map UI.
    public func searchMaps(_ search: NativeMapSearch) async throws -> [NativeMapPlace] {
        #if os(iOS)
        try Task.checkCancellation()
        let lookup = MKLocalSearch(request: search.mapKitRequest)
        let response = AsyncThrowingStream<[NativeMapPlace], Error> { continuation in
            lookup.start { result, error in
                if let error, (error as? MKError)?.code != .placemarkNotFound {
                    continuation.finish(throwing: error)
                    return
                }
                continuation.yield(search.places(from: result?.mapItems ?? []))
                continuation.finish()
            }
        }
        defer { if lookup.isSearching { lookup.cancel() } }
        return try await receiveNativeValue(from: response, capability: .maps, timeoutSeconds: 12)
        #else
        throw NativeCapabilityError.unavailable(.maps, .unsupported)
        #endif
    }

    #if os(iOS)
    /// Opens the two reviewed route endpoints in Apple Maps from an explicit host gesture.
    public func openMapsRoute(_ route: NativeMapRoute, from scene: UIScene? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let response = AsyncThrowingStream<Bool, Error> { continuation in
            MKMapItem.openMaps(with: route.mapItems, launchOptions: route.launchOptions, from: scene) { opened in
                continuation.yield(opened)
                continuation.finish()
            }
        }
        return try await receiveNativeValue(from: response, capability: .maps, timeoutSeconds: 8)
    }
    #endif
}

#if os(iOS)
extension NativeMapSearch {
    var mapKitRequest: MKLocalSearch.Request {
        let span = 2 * radiusMeters
        let region = MKCoordinateRegion(center: center.location.coordinate,
                                        latitudinalMeters: span, longitudinalMeters: span)
        let request = MKLocalSearch.Request(naturalLanguageQuery: query, region: region)
        request.resultTypes = [.address, .pointOfInterest]
        if #available(iOS 18.0, *) { request.regionPriority = .required }
        return request
    }

    func places(from mapItems: [MKMapItem]) -> [NativeMapPlace] {
        let center = self.center.location
        let places = mapItems.lazy.compactMap { item -> NativeMapPlace? in
            let location: CLLocation?
            let address: String?
            if #available(iOS 26.0, *) {
                location = item.location
                address = item.address?.fullAddress
            } else {
                location = item.placemark.location
                address = item.placemark.title
            }
            guard let location, location.distance(from: center) <= radiusMeters,
                  let coordinate = try? NativeMapCoordinate(latitude: location.coordinate.latitude,
                                                            longitude: location.coordinate.longitude)
            else { return nil }
            return NativeMapPlace(name: item.name, address: address, coordinate: coordinate)
        }
        return Array(places.prefix(limit))
    }
}

extension NativeMapRoute {
    var mapItems: [MKMapItem] { [origin.mapItem, destination.mapItem] }

    var launchOptions: [String: String] {
        let mode: String
        switch travelMode {
        case .walking: mode = MKLaunchOptionsDirectionsModeWalking
        case .driving: mode = MKLaunchOptionsDirectionsModeDriving
        case .cycling: mode = MKLaunchOptionsDirectionsModeCycling
        case .transit: mode = MKLaunchOptionsDirectionsModeTransit
        }
        return [MKLaunchOptionsDirectionsModeKey: mode]
    }
}

private extension NativeMapCoordinate {
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }

    var mapItem: MKMapItem {
        if #available(iOS 26.0, *) { return MKMapItem(location: location, address: nil) }
        return MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
    }
}
#endif
