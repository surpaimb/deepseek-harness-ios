import DSHRuntime
import MapKit
import SwiftUI

@main
@MainActor
struct NativeMapsSmokeApp: App {
    private enum Phase: String { case validate, search, searchBeijing, route }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        let error: String?
    }

    private let capabilities = NativeCapabilities()
    private let ferryBuilding = CLLocationCoordinate2D(latitude: 37.79545, longitude: -122.39364)
    private let pier15 = CLLocationCoordinate2D(latitude: 37.80138, longitude: -122.39818)
    @State private var places: [NativeMapPlace] = []
    @State private var placeCenter: CLLocationCoordinate2D?
    @State private var status = "MapKit smoke test"

    var body: some Scene {
        WindowGroup {
            VStack {
                if !places.isEmpty {
                    Map(initialPosition: .region(MKCoordinateRegion(center: placeCenter ?? ferryBuilding,
                                                                     latitudinalMeters: 2_000,
                                                                     longitudinalMeters: 2_000))) {
                        ForEach(places.indices, id: \.self) { index in
                            let place = places[index]
                            Marker(place.name ?? place.address ?? "Place",
                                   coordinate: CLLocationCoordinate2D(latitude: place.coordinate.latitude,
                                                                      longitude: place.coordinate.longitude))
                        }
                    }
                }
                HStack {
                    Button { Task { await show(.search) } } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Find Ferry Building in Apple Maps")
                    Button { Task { await show(.route) } } label: { Image(systemName: "arrow.triangle.turn.up.right.diamond") }
                        .accessibilityLabel("Open walking route in Apple Maps")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Text(status)
            }
            .padding()
            .task {
                let arguments = ProcessInfo.processInfo.arguments
                guard arguments.count == 3, let phase = Phase(rawValue: arguments[1]),
                      let id = UUID(uuidString: arguments[2]) else { return }
                await show(phase, reportID: id)
            }
        }
    }

    private func show(_ phase: Phase, reportID: UUID? = nil) async {
        var checks = ["mapsAvailable": capabilities.status(for: .maps) == .available]
        var failure: String?
        let locationManager = CLLocationManager()
        let before = locationManager.authorizationStatus
        do {
            let origin = try NativeMapCoordinate(latitude: ferryBuilding.latitude, longitude: ferryBuilding.longitude)
            let destination = try NativeMapCoordinate(latitude: pier15.latitude, longitude: pier15.longitude)
            let search = try NativeMapSearch(query: "San Francisco Ferry Building", center: origin,
                                             radiusMeters: 1_000, limit: 3)
            switch phase {
            case .validate:
                checks.merge(try await validate(origin: origin, search: search)) { _, updated in updated }
            case .search, .searchBeijing:
                let selected: NativeMapSearch
                if phase == .searchBeijing {
                    let center = try NativeMapCoordinate(latitude: 39.90549, longitude: 116.39767)
                    selected = try NativeMapSearch(query: "天安门广场", center: center, radiusMeters: 1_000, limit: 3)
                } else {
                    selected = search
                }
                places = try await capabilities.searchMaps(selected)
                placeCenter = CLLocationCoordinate2D(latitude: selected.center.latitude, longitude: selected.center.longitude)
                checks["nonemptyResponse"] = !places.isEmpty
                checks["resultLimit"] = places.count <= selected.limit
                let center = CLLocation(latitude: selected.center.latitude, longitude: selected.center.longitude)
                checks["responseWithinRadius"] = places.allSatisfy {
                    CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                        .distance(from: center) <= selected.radiusMeters
                }
            case .route:
                let route = try NativeMapRoute(origin: origin, destination: destination, travelMode: .walking)
                let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive }
                checks["appleMapsAcceptedExplicitEndpoints"] = try await capabilities.openMapsRoute(route, from: scene)
            }
        } catch {
            failure = String(describing: error)
        }
        checks["hostLocationAuthorizationUnchanged"] = locationManager.authorizationStatus == before
        let report = Report(passed: failure == nil && checks.values.allSatisfy { $0 }, checks: checks, error: failure)
        status = report.passed ? "Passed" : "Failed"
        if let reportID {
            let url = URL.documentsDirectory.appendingPathComponent("\(reportID.uuidString)-\(phase.rawValue).json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(report).write(to: url, options: .atomic)
        }
    }

    private func validate(origin: NativeMapCoordinate, search: NativeMapSearch) async throws -> [String: Bool] {
        let west = try NativeMapCoordinate(latitude: 22, longitude: -180)
        let east = try NativeMapCoordinate(latitude: 22, longitude: 180)
        let bounded = try NativeMapSearch(query: "  public landmark  ", center: origin, radiusMeters: 100, limit: 10)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await capabilities.searchMaps(search)
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        return [
            "boundsAndTrimming": bounded.query == "public landmark" && bounded.center == origin && bounded.limit == 10,
            "nonfiniteCoordinateRejected": rejects(.invalidCoordinate) {
                _ = try NativeMapCoordinate(latitude: .nan, longitude: 0)
            } && rejects(.invalidCoordinate) {
                _ = try NativeMapCoordinate(latitude: 0, longitude: .infinity)
            },
            "outOfRangeCoordinateRejected": rejects(.invalidCoordinate) {
                _ = try NativeMapCoordinate(latitude: 90.0001, longitude: 12)
            } && rejects(.invalidCoordinate) {
                _ = try NativeMapCoordinate(latitude: -22, longitude: 180.0001)
            },
            "identicalRouteRejected": rejects(.identicalRouteEndpoints) {
                _ = try NativeMapRoute(origin: origin, destination: origin, travelMode: .walking)
            } && rejects(.identicalRouteEndpoints) {
                _ = try NativeMapRoute(origin: west, destination: east, travelMode: .driving)
            },
            "invalidQueryRejected": rejects(.invalidSearchQuery) {
                _ = try NativeMapSearch(query: "A\nB", center: origin, radiusMeters: 300)
            } && rejects(.invalidSearchQuery) {
                _ = try NativeMapSearch(query: String(repeating: "地", count: 100), center: origin, radiusMeters: 300)
            },
            "invalidRadiusRejected": rejects(.invalidSearchRadius) {
                _ = try NativeMapSearch(query: "Public park", center: origin, radiusMeters: 50_001)
            },
            "invalidLimitRejected": rejects(.invalidSearchLimit) {
                _ = try NativeMapSearch(query: "Public park", center: origin, radiusMeters: 300, limit: 11)
            },
            "cancelledSearchDidNotStart": await cancelled.value,
        ]
    }

    private func rejects(_ failure: NativeMapInputError, _ operation: () throws -> Void) -> Bool {
        do { try operation(); return false }
        catch let error as NativeMapInputError { return error == failure }
        catch { return false }
    }
}
