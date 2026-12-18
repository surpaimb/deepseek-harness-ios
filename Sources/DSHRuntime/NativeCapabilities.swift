import Foundation

#if os(iOS)
import Contacts
import CoreLocation
import EventKit
import HealthKit
import ImageIO
import Vision
#endif

public enum NativeCapability: String, Codable, Sendable, CaseIterable {
    case calendar
    case reminders
    case calendarWrite
    case remindersWrite
    case contacts
    case textRecognition
    case files
    case photos
    case photosAdd
    case photoAlbums
    case speechTranscription
    case location
    case maps
    case healthSteps
    case alarms
}

public enum NativeCapabilityStatus: Equatable, Sendable {
    case available
    case limited
    case requiresAuthorization
    case authorizationUndisclosed
    case writeOnly
    case denied
    case restricted
    case missingUsageDescription(String)
    case temporarilyUnavailable
    case unsupported
}

public enum NativeCapabilityError: Error, Equatable, Sendable {
    case unavailable(NativeCapability, NativeCapabilityStatus)
    case invalidDateRange
    case invalidSearch
    case invalidImage
    case unsupportedRecognitionLanguages([String])
    case remindersReadFailed
    case invalidPhotoSelection
    case invalidAudioFile
    case locationUnavailable
    case invalidAlarmTitle
    case invalidAlarmSchedule
    case invalidCalendarItem
    case noWritableCalendar(NativeCapability)
    case calendarItemNotFound
    case recurringCalendarEvent
    case timedOut(NativeCapability)
}

public struct NativeCalendarEvent: Codable, Sendable, Equatable {
    public let identifier: String?
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
}

public struct NativeReminder: Codable, Sendable, Equatable {
    public let identifier: String
    public let title: String
    public let due: DateComponents?
}

public struct NativeContact: Codable, Sendable, Equatable {
    public let identifier: String
    public let name: String
    public let phoneNumbers: [String]
    public let emailAddresses: [String]
}

public struct NativeRecognizedText: Codable, Sendable, Equatable {
    public let lines: [String]
    public let truncated: Bool
}

@MainActor
public final class NativeCapabilities {
    #if os(iOS)
    lazy var events = EKEventStore()
    private lazy var contactStore = CNContactStore()
    private lazy var location = CLLocationManager()
    lazy var healthStore = HKHealthStore()
    #endif

    public init() {}

    public func status(for capability: NativeCapability) -> NativeCapabilityStatus {
        #if os(iOS)
        if capability == .calendarWrite, status(for: .calendar) == .available { return .available }
        if let missing = missingUsageDescription(for: capability) { return missing }
        switch capability {
        case .calendar, .calendarWrite:
            return eventStatus(EKEventStore.authorizationStatus(for: .event))
        case .reminders, .remindersWrite:
            return eventStatus(EKEventStore.authorizationStatus(for: .reminder))
        case .contacts:
            let authorization = CNContactStore.authorizationStatus(for: .contacts)
            if #available(iOS 18.0, *), authorization == .limited { return .limited }
            switch authorization {
            case .authorized: return .available
            case .notDetermined: return .requiresAuthorization
            case .restricted: return .restricted
            case .denied: return .denied
            default: return .unsupported
            }
        case .textRecognition, .files, .photos, .maps:
            return .available
        case .photosAdd:
            return photoAdditionStatus()
        case .photoAlbums:
            return photoAlbumStatus()
        case .speechTranscription:
            return speechStatus(locale: .current)
        case .location:
            return NativeLocationRequest.status(of: location)
        case .healthSteps:
            return HKHealthStore.isHealthDataAvailable() ? .authorizationUndisclosed : .unsupported
        case .alarms:
            return alarmAuthorizationStatus()
        }
        #else
        return capability == .files ? .available : .unsupported
        #endif
    }

    /// Invoke only after the user chooses to connect this source in the host UI.
    public func requestAuthorization(for capability: NativeCapability) async throws -> NativeCapabilityStatus {
        if capability == .healthSteps { return try await requestHealthStepReadAuthorization() }
        let current = status(for: capability)
        #if os(iOS)
        guard current == .requiresAuthorization || current == .writeOnly else { return current }
        switch capability {
        case .calendar:
            if #available(iOS 17.0, *) {
                _ = try await events.requestFullAccessToEvents()
            } else {
                _ = try await events.requestAccess(to: .event)
            }
        case .calendarWrite:
            if #available(iOS 17.0, *) {
                if current == .requiresAuthorization { _ = try await events.requestWriteOnlyAccessToEvents() }
            } else {
                _ = try await events.requestAccess(to: .event)
            }
        case .reminders, .remindersWrite:
            if #available(iOS 17.0, *) {
                _ = try await events.requestFullAccessToReminders()
            } else {
                _ = try await events.requestAccess(to: .reminder)
            }
        case .contacts:
            _ = try await contactStore.requestAccess(for: .contacts)
        case .speechTranscription:
            return try await requestSpeechAuthorization()
        case .location:
            return try await NativeLocationRequest().requestAuthorization()
        case .alarms:
            return try await requestAlarmAuthorization()
        case .photosAdd:
            return await requestPhotoAdditionAuthorization()
        case .photoAlbums:
            return await requestPhotoAlbumAuthorization()
        case .textRecognition, .files, .photos, .healthSteps, .maps:
            break
        }
        return status(for: capability)
        #else
        return current
        #endif
    }

    public func calendarEvents(from start: Date, to end: Date) throws -> [NativeCalendarEvent] {
        try requireReadAccess(.calendar)
        try checkDateRange(from: start, to: end)
        #if os(iOS)
        let selected = events.predicateForEvents(withStart: start, end: end, calendars: nil)
        return events.events(matching: selected)
            .sorted {
                ($0.startDate ?? .distantFuture, $0.eventIdentifier ?? "") <
                ($1.startDate ?? .distantFuture, $1.eventIdentifier ?? "")
            }
            .prefix(100)
            .compactMap { entry in
                guard let start = entry.startDate, let end = entry.endDate else { return nil }
                return NativeCalendarEvent(
                    identifier: entry.eventIdentifier, title: entry.title ?? "",
                    start: start, end: end, isAllDay: entry.isAllDay
                )
            }
        #else
        throw NativeCapabilityError.unavailable(.calendar, .unsupported)
        #endif
    }

    public func incompleteReminders(from start: Date, to end: Date) async throws -> [NativeReminder] {
        try requireReadAccess(.reminders)
        try checkDateRange(from: start, to: end)
        #if os(iOS)
        let selected = events.predicateForIncompleteReminders(
            withDueDateStarting: start, ending: end, calendars: nil
        )
        let reminders: [NativeReminder] = try await withCheckedThrowingContinuation { continuation in
            _ = events.fetchReminders(matching: selected) { @Sendable entries in
                guard let entries else {
                    continuation.resume(throwing: NativeCapabilityError.remindersReadFailed)
                    return
                }
                let summaries = entries.sorted {
                    ($0.dueDateComponents?.date ?? .distantFuture, $0.calendarItemIdentifier) <
                    ($1.dueDateComponents?.date ?? .distantFuture, $1.calendarItemIdentifier)
                }.prefix(100).map { entry in
                    NativeReminder(
                        identifier: entry.calendarItemIdentifier,
                        title: entry.title ?? "", due: entry.dueDateComponents
                    )
                }
                continuation.resume(returning: summaries)
            }
        }
        try Task.checkCancellation()
        try requireReadAccess(.reminders)
        return reminders
        #else
        throw NativeCapabilityError.unavailable(.reminders, .unsupported)
        #endif
    }

    public func contacts(matching name: String) throws -> [NativeContact] {
        try requireReadAccess(.contacts)
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 256 else { throw NativeCapabilityError.invalidSearch }
        #if os(iOS)
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ])
        request.predicate = CNContact.predicateForContacts(matchingName: query)
        var matches: [NativeContact] = []
        try contactStore.enumerateContacts(with: request) { contact, stop in
            matches.append(NativeContact(
                identifier: contact.identifier,
                name: CNContactFormatter.string(from: contact, style: .fullName) ?? "",
                phoneNumbers: contact.phoneNumbers.prefix(20).map { $0.value.stringValue },
                emailAddresses: contact.emailAddresses.prefix(20).map { $0.value as String }
            ))
            if matches.count == 25 { stop.pointee = true }
        }
        return matches
        #else
        throw NativeCapabilityError.unavailable(.contacts, .unsupported)
        #endif
    }

    /// The host supplies a single-frame image selected by the user or held in the app sandbox.
    public func recognizeText(
        in image: Data, languages: [String] = ["zh-Hans", "en-US"]
    ) async throws -> NativeRecognizedText {
        try requireReadAccess(.textRecognition)
        #if os(iOS)
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try Self.performTextRecognition(in: image, languages: languages)
        }
        return try await withTaskCancellationHandler {
            let text = try await worker.value
            try Task.checkCancellation()
            return text
        } onCancel: {
            worker.cancel()
        }
        #else
        throw NativeCapabilityError.unavailable(.textRecognition, .unsupported)
        #endif
    }

    func requireReadAccess(_ capability: NativeCapability) throws {
        let current = status(for: capability)
        guard current == .available || current == .limited else {
            throw NativeCapabilityError.unavailable(capability, current)
        }
    }

    func checkDateRange(from start: Date, to end: Date) throws {
        let seconds = end.timeIntervalSince(start)
        guard start.timeIntervalSinceReferenceDate.isFinite,
              end.timeIntervalSinceReferenceDate.isFinite,
              seconds > 0, seconds <= 31 * 24 * 60 * 60 else {
            throw NativeCapabilityError.invalidDateRange
        }
    }

    #if os(iOS)
    func missingUsageDescription(for capability: NativeCapability) -> NativeCapabilityStatus? {
        guard let key = usageDescription(for: capability),
              (Bundle.main.object(forInfoDictionaryKey: key) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return nil }
        return .missingUsageDescription(key)
    }

    private func usageDescription(for capability: NativeCapability) -> String? {
        switch capability {
        case .calendar:
            if #available(iOS 17.0, *) { return "NSCalendarsFullAccessUsageDescription" }
            return "NSCalendarsUsageDescription"
        case .calendarWrite:
            if #available(iOS 17.0, *) { return "NSCalendarsWriteOnlyAccessUsageDescription" }
            return "NSCalendarsUsageDescription"
        case .reminders, .remindersWrite:
            if #available(iOS 17.0, *) { return "NSRemindersFullAccessUsageDescription" }
            return "NSRemindersUsageDescription"
        case .contacts:
            return "NSContactsUsageDescription"
        case .photosAdd:
            return "NSPhotoLibraryAddUsageDescription"
        case .photoAlbums:
            return "NSPhotoLibraryUsageDescription"
        case .speechTranscription:
            return "NSSpeechRecognitionUsageDescription"
        case .location:
            return "NSLocationWhenInUseUsageDescription"
        case .healthSteps:
            return "NSHealthShareUsageDescription"
        case .alarms:
            #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
            if #available(iOS 26.0, *) { return "NSAlarmKitUsageDescription" }
            #endif
            return nil
        case .textRecognition, .files, .photos, .maps:
            return nil
        }
    }

    private func eventStatus(_ status: EKAuthorizationStatus) -> NativeCapabilityStatus {
        if #available(iOS 17.0, *) {
            if status == .fullAccess { return .available }
            if status == .writeOnly { return .writeOnly }
        } else if status == .authorized {
            return .available
        }
        switch status {
        case .notDetermined: return .requiresAuthorization
        case .restricted: return .restricted
        case .denied: return .denied
        default: return .unsupported
        }
    }

    private nonisolated static func performTextRecognition(
        in data: Data, languages: [String]
    ) throws -> NativeRecognizedText {
        let maximumPixels = 16_000_000
        guard data.count <= 8_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= maximumPixels / height else {
            throw NativeCapabilityError.invalidImage
        }
        let orientation = (properties[kCGImagePropertyOrientation as String] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let supported = try request.supportedRecognitionLanguages()
        let unsupported = languages.filter { !supported.contains($0) }
        guard unsupported.isEmpty else {
            throw NativeCapabilityError.unsupportedRecognitionLanguages(unsupported)
        }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(data: data, orientation: orientation).perform([request])
        try Task.checkCancellation()
        let maximumLines = 500
        let maximumLineLength = 2_000
        let recognized = request.results ?? []
        var truncated = recognized.count > maximumLines
        let lines = recognized.prefix(maximumLines).compactMap { observation -> String? in
            guard let line = observation.topCandidates(1).first?.string else { return nil }
            if line.count > maximumLineLength { truncated = true }
            return String(line.prefix(maximumLineLength))
        }
        return NativeRecognizedText(lines: lines, truncated: truncated)
    }
    #endif
}

#if os(iOS)
func receiveNativeValue<Value: Sendable>(
    from stream: AsyncThrowingStream<Value, Error>, capability: NativeCapability, timeoutSeconds: UInt64
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask {
            var values = stream.makeAsyncIterator()
            guard let value = try await values.next() else { throw CancellationError() }
            return value
        }
        group.addTask {
            try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
            throw NativeCapabilityError.timedOut(capability)
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return value
    }
}
#endif
