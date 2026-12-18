import DSHWatchSupport
import SwiftUI

@main
struct PhoneApp: App {
    @StateObject private var fixture = PhoneFixture()

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 18) {
                Text("Watch 中继").font(.title2)
                Text(fixture.status).accessibilityAddTraits(.updatesFrequently)
                Text("确认本次示例操作")
                Button(action: fixture.offer) {
                    Label("发送示例审批", systemImage: "applewatch")
                }
                .buttonStyle(.borderedProminent)
                Button(action: fixture.clear) {
                    Image(systemName: "xmark.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("撤销示例审批")
            }
            .padding()
            .task {
                fixture.activate()
                #if DEBUG && targetEnvironment(simulator)
                if let run = WatchSmokeRun() { await fixture.exercise(run) }
                #endif
            }
        }
    }
}

@MainActor
private final class PhoneFixture: ObservableObject {
    @Published private(set) var status = "就绪后可发送示例审批"
    private var relay: DSHWatchPhoneRelay?
    private var pending: DSHWatchApproval?
    #if DEBUG && targetEnvironment(simulator)
    private var smokeStarted = false
    private var smokeDecisions: [DSHWatchDecision] = []
    private var smokeFinalProgress: DSHWatchProgress?
    #endif

    func activate() {
        guard relay == nil else { return }
        do {
            relay = try DSHWatchPhoneRelay { [weak self] approval, choice in
                self?.receive(approval, choice: choice)
            }
            relay?.activate()
        } catch {
            status = "无法启动手表中继"
        }
    }

    func offer() {
        guard let relay, case .paired = relay.availability else {
            status = "请连接并安装配套 Watch App"
            return
        }
        do {
            try offer(for: UUID(), using: relay)
        } catch {
            relay.clear()
            status = "审批发送失败"
        }
    }

    private func offer(for session: UUID, using relay: DSHWatchPhoneRelay) throws {
        relay.clear()
        pending = nil
        try relay.publish(.init(sessionID: session, phase: .waitingForApproval, percentComplete: 40))
        pending = try relay.offerApproval(for: session)
        status = "等待手表审批"
    }

    func clear() {
        pending = nil
        relay?.clear()
        status = "示例审批已撤销"
    }

    private func receive(_ approval: DSHWatchApproval, choice: DSHWatchDecision.Choice) {
        guard pending == approval else { return }
        pending = nil
        let completed = choice == .allowOnce
        status = completed ? "示例操作获准" : "示例操作已拒绝"
        let progress = DSHWatchProgress(sessionID: approval.sessionID, phase: completed ? .completed : .failed,
                                        percentComplete: completed ? 100 : nil)
        #if DEBUG && targetEnvironment(simulator)
        if smokeStarted { smokeDecisions.append(.init(approval: approval, choice: choice)) }
        #endif
        guard let relay else { return }
        do {
            try relay.publish(progress)
            #if DEBUG && targetEnvironment(simulator)
            if smokeStarted { smokeFinalProgress = progress }
            #endif
        } catch { status = "未更新手表进度" }
    }

    #if DEBUG && targetEnvironment(simulator)
    func exercise(_ run: WatchSmokeRun) async {
        guard !smokeStarted else { return }
        smokeStarted = true
        guard let relay else { record(run, ["relayCreated": false]); return }
        if run.mode == .unpaired {
            let unpaired = await run.wait(timeout: 20) { relay.availability == .unpaired }
            let blockedProgress = rejectedAsUnpaired { try relay.publish(.init(sessionID: run.id, phase: .running)) }
            let blockedApproval = rejectedAsUnpaired { _ = try relay.offerApproval(for: run.id) }
            record(run, ["unpaired": unpaired, "blockedProgress": blockedProgress, "blockedApproval": blockedApproval])
            return
        }
        let reachable = await run.wait(timeout: 25) { relay.availability == .paired(reachable: true) }
        guard reachable else { record(run, ["pairedAndReachable": false]); return }
        do { try offer(for: run.id, using: relay) }
        catch { record(run, ["pairedAndReachable": true, "approvalPublished": false]); return }
        guard let offer = pending else { record(run, ["approvalPublished": false]); return }
        let answered = await run.wait(timeout: 25) { !self.smokeDecisions.isEmpty }
        let expectedDecision = run.mode.choice.map { DSHWatchDecision(approval: offer, choice: $0) }
        record(run, [
            "pairedAndReachable": reachable,
            "matchedDecision": answered && smokeDecisions.count == 1 && smokeDecisions.first == expectedDecision,
            "terminalProgressPublished": smokeFinalProgress?.sessionID == run.id && smokeFinalProgress?.phase == run.mode.finalPhase,
        ], approval: offer.id)
    }

    private func rejectedAsUnpaired(_ operation: () throws -> Void) -> Bool {
        do { try operation(); return false }
        catch DSHWatchRelayError.unavailable(.unpaired) { return true }
        catch { return false }
    }

    private func record(_ run: WatchSmokeRun, _ checks: [String: Bool], approval: UUID? = nil) {
        do { try run.record(checks: checks, approval: approval) }
        catch { status = "无法写入测试报告" }
    }
    #endif
}
