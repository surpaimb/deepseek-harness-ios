import Foundation

/// A small shareable projection for system surfaces. Route IDs are opaque host handles.
public struct DSHSessionProgress: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Hashable, Sendable {
        case running
        case awaitingApproval
        case completed
        case interrupted

        public var isTerminal: Bool { self == .completed || self == .interrupted }
    }

    public let routeID: UUID
    public let phase: Phase
    public let updatedAt: Date

    public init(routeID: UUID, phase: Phase, updatedAt: Date = Date()) {
        self.routeID = routeID
        self.phase = phase
        self.updatedAt = updatedAt
    }
}

public enum DSHSessionProgressError: Error, LocalizedError, Sendable {
    case groupUnavailable
    case invalidSnapshot
    case activitiesDisabled
    case terminalActivity

    public var errorDescription: String? {
        switch self {
        case .groupUnavailable: return "The session progress App Group is unavailable."
        case .invalidSnapshot: return "The shared session progress data is invalid."
        case .activitiesDisabled: return "Live Activities are disabled on this device."
        case .terminalActivity: return "A finished session cannot start a Live Activity."
        }
    }
}

/// One current display snapshot per host App Group. The host app is the writer.
public struct DSHSessionProgressStore: Sendable {
    private let file: URL

    public init(appGroup: String) throws {
        guard let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw DSHSessionProgressError.groupUnavailable
        }
        file = directory.appendingPathComponent("dsh-session-progress-v1.json")
    }

    public func read() throws -> DSHSessionProgress? {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 4097) ?? Data()
            guard data.count <= 4096 else { throw DSHSessionProgressError.invalidSnapshot }
            return try JSONDecoder().decode(DSHSessionProgress.self, from: data)
        } catch where Self.isMissing(error) {
            return nil
        }
    }

    public func publish(_ snapshot: DSHSessionProgress) throws {
        let data = try JSONEncoder().encode(snapshot)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    public func clear() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch where Self.isMissing(error) {}
    }

    private static func isMissing(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSCocoaErrorDomain {
            return [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(failure.code)
        }
        return failure.domain == NSPOSIXErrorDomain && failure.code == Int(POSIXErrorCode.ENOENT.rawValue)
    }
}

/// A route handle opens a session after the host resolves it within the current account.
public enum DSHSessionProgressLink {
    public static func make(scheme: String, routeID: UUID) -> URL? {
        guard validScheme(scheme) else { return nil }
        var components = URLComponents()
        components.scheme = scheme.lowercased()
        components.host = "session"
        components.path = "/" + routeID.uuidString.lowercased()
        return components.url
    }

    public static func routeID(in url: URL, scheme: String) -> UUID? {
        guard validScheme(scheme), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme.lowercased(), components.host?.lowercased() == "session",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.utf8.count == 37, components.percentEncodedPath.hasPrefix("/") else {
            return nil
        }
        return UUID(uuidString: String(components.percentEncodedPath.dropFirst()))
    }

    private static func validScheme(_ scheme: String) -> Bool {
        scheme.range(of: "^[A-Za-z][A-Za-z0-9+.-]{0,127}$", options: .regularExpression) != nil
    }
}
