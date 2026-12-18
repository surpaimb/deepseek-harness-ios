import ActivityKit
import DSHRuntime
import SwiftUI
import WidgetKit

@main
struct ProgressSmokeApp: App {
    @StateObject private var controlRouter = ProgressControlRouter.shared
    @State private var route = UUID()
    @State private var snapshot: DSHSessionProgress?
    @State private var opened = false
    @State private var feedback: String?
    @State private var testing = false
    @State private var results: [String: Bool] = [:]
    @State private var reportURL: URL?

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    ProgressSurface(phase: snapshot?.phase)
                    Button { Task { await start() } } label: { Label("Start session", systemImage: "play.circle") }
                        .disabled(snapshot?.phase.isTerminal == false)
                    if let snapshot, !snapshot.phase.isTerminal {
                        Button { Task { await publish(.awaitingApproval) } } label: {
                            Label("Request review", systemImage: "exclamationmark.bubble")
                        }
                        Button { Task { await publish(.completed) } } label: {
                            Label("Complete", systemImage: "checkmark.circle")
                        }
                    }
                    if opened { Label("Session opened", systemImage: "arrow.up.right.square") }
                    if testing, results["fixtureFinished"] == true {
                        Text("Progress checks finished").accessibilityIdentifier("progress-fixture-finished")
                    }
                    if let feedback { Text(feedback).font(.footnote) }
                }
                .navigationTitle("Session")
                .task { await runFixtureIfRequested() }
                .onOpenURL(perform: openSession)
                .onReceive(controlRouter.$requestedRoute.compactMap { $0 }) { handle in
                    Task { @MainActor in
                        guard controlRouter.consume(handle) else { return }
                        _ = resolveSession(handle)
                    }
                }
            }
        }
    }

    private func start() async {
        await DSHSessionLiveActivities.dismissAll()
        route = UUID()
        opened = false
        feedback = nil
        let value = await publish(.running)
        do { try DSHSessionLiveActivities.start(value) }
        catch { feedback = error.localizedDescription }
    }

    @discardableResult
    private func publish(_ phase: DSHSessionProgress.Phase) async -> DSHSessionProgress {
        let value = DSHSessionProgress(routeID: route, phase: phase)
        snapshot = value
        do {
            try DSHSessionProgressStore(appGroup: ProgressDemo.appGroup).publish(value)
            WidgetCenter.shared.reloadTimelines(ofKind: ProgressDemo.widgetKind)
        } catch {
            feedback = error.localizedDescription
        }
        await DSHSessionLiveActivities.publish(value)
        return value
    }

    private func openSession(_ url: URL) {
        guard let handle = DSHSessionProgressLink.routeID(in: url, scheme: ProgressDemo.scheme),
              let cold = resolveSession(handle) else { return }
        if cold, let testReport = fixtureReportURL(id: handle), let data = try? Data(contentsOf: testReport),
           let previous = try? JSONDecoder().decode([String: Bool].self, from: data) {
            results = previous
            reportURL = testReport
        }
        results[cold ? "coldSystemRoute" : "systemRoute"] = true
        writeReport()
    }

    private func resolveSession(_ handle: UUID) -> Bool? {
        // The example re-reads its App Group. A product also resolves the handle under the current account.
        guard let current = readProgress(), current.routeID == handle else { return nil }
        let cold = snapshot == nil
        snapshot = current
        route = handle
        opened = true
        return cold
    }

    private func runFixtureIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard !testing, let index = args.firstIndex(of: "--dsh-progress-smoke"),
              args.indices.contains(index + 1), let testID = UUID(uuidString: args[index + 1]),
              let destination = fixtureReportURL(id: testID) else { return }
        testing = true
        route = testID
        reportURL = destination
        if #available(iOS 18.0, *) {
            results["controlSupported"] = true
        }
        try? await Task.sleep(for: .milliseconds(400))
        let url = DSHSessionProgressLink.make(scheme: ProgressDemo.scheme, routeID: testID)
        results["validRoute"] = url.flatMap { DSHSessionProgressLink.routeID(in: $0, scheme: ProgressDemo.scheme) } == testID
        let malformed = url?.appending(queryItems: [URLQueryItem(name: "approve", value: "true")])
        results["rejectExtraURLArguments"] = malformed.flatMap {
            DSHSessionProgressLink.routeID(in: $0, scheme: ProgressDemo.scheme)
        } == nil

        let running = await publish(.running)
        let live = try? DSHSessionLiveActivities.start(running)
        results["activitiesEnabled"] = DSHSessionLiveActivities.areEnabled
        results["activityStarted"] = live?.content.state.phase == .running
        results["storedRunning"] = readProgress() == running

        let awaitingReview = await publish(.awaitingApproval)
        results["storedReview"] = readProgress() == awaitingReview
        if let live { results["activityReview"] = await observe(live, phase: .awaitingApproval) }

        let completed = await publish(.completed)
        results["storedCompleted"] = readProgress() == completed
        if let live { results["activityEnd"] = await observeEnded(live) }
        do {
            let store = try DSHSessionProgressStore(appGroup: ProgressDemo.appGroup)
            let interrupted = DSHSessionProgress(routeID: testID, phase: .interrupted)
            try store.publish(interrupted)
            results["storedInterrupted"] = try store.read() == interrupted
            try store.clear()
            try store.clear()
            results["clearedSnapshot"] = try store.read() == nil
            if #available(iOS 18.0, *) {
                _ = try await OpenProgressSessionIntent(target: .currentSession).perform()
                results["controlNoSession"] = controlRouter.requestedRoute == nil && !opened
            }
            try store.publish(completed)
            if #available(iOS 18.0, *) {
                _ = try await OpenProgressSessionIntent(target: .currentSession).perform()
                for _ in 0..<10 {
                    if opened { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                results["controlIntentRoute"] = opened && route == testID
                opened = false
            }
        } catch {
            results["clearedSnapshot"] = false
        }
        results["fixtureFinished"] = true
        writeReport()
    }

    private func readProgress() -> DSHSessionProgress? {
        try? DSHSessionProgressStore(appGroup: ProgressDemo.appGroup).read()
    }

    private func observe(
        _ activity: Activity<DSHSessionActivityAttributes>,
        phase: DSHSessionProgress.Phase
    ) async -> Bool {
        for _ in 0..<20 {
            if activity.content.state.phase == phase { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func observeEnded(_ activity: Activity<DSHSessionActivityAttributes>) async -> Bool {
        for _ in 0..<20 {
            if activity.activityState == .ended || activity.activityState == .dismissed { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private func fixtureReportURL(id: UUID) -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("DSHProgress-\(id.uuidString).json")
    }

    private func writeReport() {
        guard let reportURL, let data = try? JSONEncoder().encode(results) else { return }
        try? data.write(to: reportURL, options: .atomic)
    }
}
