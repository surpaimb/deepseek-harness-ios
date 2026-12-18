#if os(iOS)
import CoreLocation
import MapKit
import XCTest
@testable import DSHRuntime

final class NativeMapsTests: XCTestCase {
    func testSearchUsesExplicitRegionAndBoundedTypes() throws {
        let center = try NativeMapCoordinate(latitude: 32.125, longitude: 98.543)
        let query = try NativeMapSearch(query: "  Public place  ", center: center, radiusMeters: 1_000)
        let request = query.mapKitRequest
        XCTAssertEqual(request.naturalLanguageQuery, "Public place")
        XCTAssertEqual(request.region.center.latitude, center.latitude, accuracy: 0.000001)
        XCTAssertEqual(request.region.center.longitude, center.longitude, accuracy: 0.000001)
        XCTAssertGreaterThan(request.region.span.latitudeDelta, 0)
        XCTAssertEqual(request.resultTypes, [.address, .pointOfInterest])
        if #available(iOS 18.0, *) { XCTAssertEqual(request.regionPriority, .required) }
    }

    func testSearchFiltersRadiusBeforeApplyingResultLimit() throws {
        let center = try NativeMapCoordinate(latitude: 0, longitude: 0)
        let query = try NativeMapSearch(query: "Test place", center: center, radiusMeters: 200, limit: 2)
        let coordinates = [("Far", 0.035), ("North", 0.001), ("South", -0.001), ("Center", 0.0)]
        let mapItems = try coordinates.map { name, latitude -> MKMapItem in
            let point = try NativeMapCoordinate(latitude: latitude, longitude: 0)
            let route = try NativeMapRoute(origin: point, destination: NativeMapCoordinate(latitude: 1, longitude: 1),
                                           travelMode: .walking)
            let item = try XCTUnwrap(route.mapItems.first)
            item.name = name
            return item
        }
        let places = query.places(from: mapItems)
        XCTAssertEqual(places.map(\.name), ["North", "South"])
        XCTAssertEqual(places.map(\.coordinate.latitude), [0.001, -0.001])
        XCTAssertTrue(query.places(from: []).isEmpty)
    }

    func testRouteUsesNamedTravelModeAndOrderOfExactExplicitEndpoints() throws {
        let origin = try NativeMapCoordinate(latitude: 1.23456789, longitude: -2.34567891)
        let destination = try NativeMapCoordinate(latitude: -3.45678912, longitude: 4.56789123)
        let route = try NativeMapRoute(origin: origin, destination: destination, travelMode: .cycling)
        let items = route.mapItems
        XCTAssertEqual(items.count, 2)
        for (item, coordinate) in zip(items, [origin, destination]) {
            let point: CLLocationCoordinate2D
            if #available(iOS 26.0, *) { point = item.location.coordinate }
            else { point = item.placemark.coordinate }
            XCTAssertFalse(item.isCurrentLocation)
            XCTAssertEqual(point.latitude, coordinate.latitude)
            XCTAssertEqual(point.longitude, coordinate.longitude)
        }
        XCTAssertEqual(route.launchOptions, [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeCycling])
    }
}
#endif
