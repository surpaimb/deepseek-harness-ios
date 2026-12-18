#if DEBUG && targetEnvironment(simulator)
import DSHWatchSupport
import Foundation

struct WatchSmokeRun {
    enum Mode: String {
        case unpaired, allowOnce, deny

        var choice: DSHWatchDecision.Choice? {
            switch self {
            case .unpaired: nil
            case .allowOnce: .allowOnce
            case .deny: .deny
            }
        }

        var finalPhase: DSHWatchProgress.Phase { self == .allowOnce ? .completed : .failed }
    }

    let id: UUID
    let mode: Mode

    init?(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard let flag = arguments.firstIndex(of: "--dsh-watch-smoke"), arguments.count > flag + 2,
              let id = UUID(uuidString: arguments[flag + 1]), let mode = Mode(rawValue: arguments[flag + 2]) else { return nil }
        self.id = id
        self.mode = mode
    }

    @MainActor
    func wait(timeout: TimeInterval, for condition: () -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }

    func record(checks: [String: Bool], approval: UUID? = nil) throws {
        let report = Report(passed: !checks.isEmpty && checks.values.allSatisfy { $0 }, run: id, mode: mode.rawValue,
                            approval: approval, checks: checks)
        let url = URL.documentsDirectory.appendingPathComponent("DSHWatchSmoke-\(id.uuidString).json")
        try JSONEncoder().encode(report).write(to: url, options: .atomic)
    }

    private struct Report: Encodable {
        let passed: Bool
        let run: UUID
        let mode: String
        let approval: UUID?
        let checks: [String: Bool]
    }
}
#endif
