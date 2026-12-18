#if DSH_VERIFICATION_WATCH
import DSHRuntime
import DSHWatchSupport
import SwiftUI

@MainActor
final class VerificationWatchSession: ObservableObject {
    struct Scope: Equatable {
        let accountID: String
        let workspacePath: String
        let sessionID: String
    }

    private struct Offer {
        let approval: DSHWatchApproval
        let scope: Scope
        let requestID: DSHValue
        let submit: @MainActor (DSHApproval, DSHValue) -> Bool
    }

    @Published private(set) var enabled = false
    @Published private(set) var availability: DSHWatchAvailability = .inactive
    @Published private(set) var handedOffRequest: DSHValue?
    @Published private(set) var problem: String?

    private var relay: DSHWatchPhoneRelay?
    private var scope: Scope?
    private var alias = UUID()
    private var phase: DSHWatchProgress.Phase?
    private var lastPublished: DSHWatchProgress?
    private var offer: Offer?
    private var expiration: Task<Void, Never>?

    var canSend: Bool { enabled && availability == .paired(reachable: true) }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        problem = nil
        if enabled, relay == nil {
            do {
                let relay = try DSHWatchPhoneRelay(acceptsBackgroundDecisions: false) { [weak self] approval, choice in
                    self?.receive(approval, choice: choice) ?? false
                }
                relay.onAvailabilityChange = { [weak self] state in self?.connectionChanged(state) }
                self.relay = relay
            } catch {
                problem = "无法启动 Watch 中继"
                return
            }
        }
        self.enabled = enabled
        if enabled, let relay {
            relay.activate()
            connectionChanged(relay.availability)
        } else {
            clearRelay()
        }
    }

    func publish(_ phase: DSHSessionProgress.Phase, scope: Scope) {
        if self.scope != scope {
            clear()
            self.scope = scope
        }
        switch phase {
        case .running: self.phase = .running
        case .awaitingApproval: self.phase = .waitingForApproval
        case .completed: self.phase = .completed
        case .interrupted: self.phase = .failed
        }
        if phase != .awaitingApproval { revokeApproval() }
        syncProgress()
    }

    func handOff(_ requestID: DSHValue, scope: Scope, submit: @escaping @MainActor (DSHApproval, DSHValue) -> Bool) {
        guard canSend, let relay, self.scope == scope, phase == .waitingForApproval, offer == nil else { return }
        do {
            // Refresh the phase in the same context before offering the decision.
            try relay.publish(.init(sessionID: alias, phase: .waitingForApproval))
            let approval = try relay.offerApproval(for: alias)
            offer = Offer(approval: approval, scope: scope, requestID: requestID, submit: submit)
            handedOffRequest = requestID
            problem = nil
            expiration = Task { [weak self] in
                let remaining = max(0, approval.expiresAt.timeIntervalSinceNow)
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
                if self?.offer?.approval.id == approval.id { self?.revokeApproval() }
            }
        } catch {
            problem = "发送审批失败，请在 iPhone 处理"
        }
    }

    func revokeApproval() {
        guard let offer else { return }
        removeOffer()
        relay?.revokeApproval(offer.approval.id)
    }

    func resumeAfterApproval(scope: Scope) {
        guard self.scope == scope, phase == .waitingForApproval else { return }
        publish(.running, scope: scope)
    }

    func clear() {
        clearRelay()
        scope = nil
        phase = nil
    }

    private func clearRelay() {
        removeOffer()
        relay?.clear()
        lastPublished = nil
        alias = UUID()
    }

    private func removeOffer() {
        expiration?.cancel()
        expiration = nil
        offer = nil
        handedOffRequest = nil
    }

    private func receive(_ approval: DSHWatchApproval, choice: DSHWatchDecision.Choice) -> Bool {
        guard enabled, let offer, offer.approval == approval, scope == offer.scope, alias == approval.sessionID else { return false }
        removeOffer()
        return offer.submit(choice == .allowOnce ? .allowOnce : .reject, offer.requestID)
    }

    private func connectionChanged(_ state: DSHWatchAvailability) {
        availability = state
        if state != .paired(reachable: true) { revokeApproval() }
        if case .paired = state {
            syncProgress()
        } else {
            lastPublished = nil
        }
    }

    private func syncProgress() {
        guard enabled, let relay, let phase, case .paired = availability else { return }
        let progress = DSHWatchProgress(sessionID: alias, phase: phase)
        guard lastPublished != progress else { return }
        do {
            try relay.publish(progress)
            lastPublished = progress
        } catch {
            problem = "未同步 Watch 进度"
        }
    }
}

@MainActor
struct VerificationWatchSettings: View {
    @ObservedObject var watch: VerificationWatchSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { watch.enabled }, set: { watch.setEnabled($0) })) {
                        Label("同步会话进度", systemImage: "applewatch")
                    }
                    .accessibilityIdentifier("verification-watch-enabled")
                    if watch.enabled { Label(connectionStatus, systemImage: "iphone") }
                    if let problem = watch.problem { Text(problem).foregroundStyle(.secondary) }
                } footer: {
                    Text("手表仅接收会话阶段。审批须先在 iPhone 核对，再从审批栏单独发送。")
                }
            }
            .navigationTitle("Apple Watch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label("关闭", systemImage: "xmark").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
    }

    private var connectionStatus: String {
        switch watch.availability {
        case .unsupported: "此设备不支持 Watch 中继"
        case .inactive: "正在连接"
        case .unpaired: "请配对 Apple Watch"
        case .watchAppMissing: "请安装配套 Watch App"
        case .paired(reachable: false): "手表当前不可达"
        case .paired(reachable: true): "已连接 Apple Watch"
        }
    }
}

@MainActor
struct VerificationWatchHandoff: View {
    @ObservedObject var watch: VerificationWatchSession
    let requestID: DSHValue
    let submit: () -> Void

    var body: some View {
        if watch.enabled {
            if watch.handedOffRequest == requestID {
                Button("撤回 Watch 审批", systemImage: "xmark.circle", action: watch.revokeApproval)
                    .accessibilityIdentifier("verification-watch-revoke")
            } else {
                Button("转交 Watch 审批", systemImage: "applewatch", action: submit)
                    .disabled(!watch.canSend)
                    .accessibilityHint("请先核对上方工具请求")
                    .accessibilityIdentifier("verification-watch-handoff")
            }
            if let problem = watch.problem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
#endif
