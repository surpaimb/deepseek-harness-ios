import Foundation

#if os(iOS)
import HealthKit
#endif

public struct NativeStepCount: Codable, Sendable, Equatable {
    public let start: Date
    public let end: Date
    /// A nil value means HealthKit exposed no matching samples. Read denial and an empty store can look identical.
    public let count: Double?
}

extension NativeCapabilities {
    /// Reports whether a step-count authorization prompt is needed. HealthKit protects the user's read decision.
    public func healthStepAuthorizationStatus() async throws -> NativeCapabilityStatus {
        let current = status(for: .healthSteps)
        #if os(iOS)
        guard current == .authorizationUndisclosed, let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            return current
        }
        let result: HKAuthorizationRequestStatus
        do {
            result = try await healthStore.statusForAuthorizationRequest(toShare: [], read: [type])
        } catch let error as HKError where error.code == .errorHealthDataRestricted {
            return .restricted
        } catch let error as HKError where error.code == .errorHealthDataUnavailable {
            return .unsupported
        } catch let error as HKError where error.code == .errorDatabaseInaccessible {
            return .temporarilyUnavailable
        }
        try Task.checkCancellation()
        switch result {
        case .shouldRequest: return .requiresAuthorization
        case .unnecessary: return .authorizationUndisclosed
        case .unknown: return .temporarilyUnavailable
        @unknown default: return .temporarilyUnavailable
        }
        #else
        return current
        #endif
    }

    /// Invoke from a health or fitness UI after the user chooses to connect step counts.
    /// The host needs the HealthKit capability and NSHealthShareUsageDescription.
    public func requestHealthStepReadAuthorization() async throws -> NativeCapabilityStatus {
        let current = try await healthStepAuthorizationStatus()
        #if os(iOS)
        guard current == .requiresAuthorization, let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            return current
        }
        try Task.checkCancellation()
        try await healthStore.requestAuthorization(toShare: [], read: [type])
        try Task.checkCancellation()
        return try await healthStepAuthorizationStatus()
        #else
        return current
        #endif
    }

    /// Returns the cumulative count of visible step samples contained in a range of at most 31 days.
    /// This local query does not request consent automatically. The host controls use of the result.
    public func healthStepCount(from start: Date, to end: Date) async throws -> NativeStepCount {
        try checkDateRange(from: start, to: end)
        let current = try await healthStepAuthorizationStatus()
        guard current == .authorizationUndisclosed else { throw NativeCapabilityError.unavailable(.healthSteps, current) }
        #if os(iOS)
        guard let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            throw NativeCapabilityError.unavailable(.healthSteps, .unsupported)
        }
        try Task.checkCancellation()
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate, .strictEndDate])
        let (result, completion) = AsyncThrowingStream<NativeStepCount, Error>.makeStream()
        let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum) { _, statistics, error in
            if let error, (error as? HKError)?.code != .errorNoData {
                completion.finish(throwing: error)
            } else {
                let count = statistics?.sumQuantity()?.doubleValue(for: .count())
                completion.yield(NativeStepCount(start: start, end: end, count: count))
                completion.finish()
            }
        }
        healthStore.execute(query)
        defer { healthStore.stop(query) }
        return try await receiveNativeValue(from: result, capability: .healthSteps, timeoutSeconds: 20)
        #else
        throw NativeCapabilityError.unavailable(.healthSteps, .unsupported)
        #endif
    }
}
