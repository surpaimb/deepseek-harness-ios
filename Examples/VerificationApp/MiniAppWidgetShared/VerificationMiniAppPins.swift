import Foundation

struct VerificationMiniAppPin: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let routeID: String
    let name: String
}

/// The host is the sole writer. The extension reads the same file with no access to Mini App code or data.
struct VerificationMiniAppPins: Sendable {
    static let appGroup = "group.dev.dshruntime.verification.mini-app"
    static let widgetKind = "DSHVerificationMiniAppWidget"
    static let scheme = "dsh-verification-mini-app"
    private static let maximumPins = 32
    private static let maximumBytes = 32768

    private let file: URL

    init() throws {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup) else {
            throw Failure.unavailable
        }
        file = group.appendingPathComponent("mini-app-pins-v1.json")
    }

    func read() throws -> [VerificationMiniAppPin] {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
            guard data.count <= Self.maximumBytes else { throw Failure.invalid }
            let pins = try JSONDecoder().decode([VerificationMiniAppPin].self, from: data)
            guard pins.count <= Self.maximumPins, Set(pins.map(\.id)).count == pins.count,
                  Set(pins.map(\.routeID)).count == pins.count else { throw Failure.invalid }
            return pins
        } catch let error as NSError where Self.isMissing(error) {
            return []
        }
    }

    func setPinned(_ isPinned: Bool, routeID: String, name: String) throws -> [VerificationMiniAppPin] {
        let previous = try read()
        var next = previous.filter { $0.routeID != routeID }
        if isPinned {
            guard next.count < Self.maximumPins else { throw Failure.full }
            let id = previous.first { $0.routeID == routeID }?.id ?? UUID()
            next.append(.init(id: id, routeID: routeID, name: name))
        }
        next.sort { $0.routeID < $1.routeID }
        return try save(next, replacing: previous)
    }

    func synchronize(installed: [String: String]) throws -> [VerificationMiniAppPin] {
        let previous = try read()
        let next = previous.compactMap { pin in
            installed[pin.routeID].map { VerificationMiniAppPin(id: pin.id, routeID: pin.routeID, name: $0) }
        }
        return try save(next, replacing: previous)
    }

    static func link(for id: UUID) -> URL? {
        URL(string: "\(scheme)://open/\(id.uuidString.lowercased())")
    }

    static func pinID(from url: URL) -> UUID? {
        guard let id = UUID(uuidString: url.lastPathComponent), url.absoluteString == link(for: id)?.absoluteString else {
            return nil
        }
        return id
    }

    private func save(_ pins: [VerificationMiniAppPin], replacing previous: [VerificationMiniAppPin]) throws -> [VerificationMiniAppPin] {
        guard pins != previous else { return pins }
        let data = try JSONEncoder().encode(pins)
        guard data.count <= Self.maximumBytes else { throw Failure.invalid }
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return pins
    }

    private static func isMissing(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain {
            return [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(error.code)
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)
    }

    enum Failure: LocalizedError {
        case unavailable, invalid, full, expired

        var errorDescription: String? {
            switch self {
            case .unavailable: return "小组件共享目录不可用。"
            case .invalid: return "小组件快捷入口数据无法读取。"
            case .full: return "已固定 32 个 Mini App。请先取消一个固定项。"
            case .expired: return "此快捷入口已失效。请重新选取 Mini App。"
            }
        }
    }
}
