import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VerificationBrowserSession: ObservableObject {
    struct Request {
        let id: UUID
        let approval: Approval
    }

    enum Approval {
        case browser(DSHBrowserApproval)
        case scroll(URL, NativeBrowserScrollDirection)
        case regionScroll(NativeBrowserRegionScrollPreview)
        case download(NativeBrowserDownloadPreview)
        case form(NativeBrowserFormSubmission)
    }

    @Published var address = ""
    @Published var useBrowserSessionForDownloads = false
    @Published private(set) var browser: NativeBrowser?
    @Published private(set) var request: Request?
    @Published private(set) var uploadOrigin: URL?
    private var reply: CheckedContinuation<Bool, Never>?
    private var upload: (id: UUID, reply: CheckedContinuation<URL?, Never>)?

    func tools(workspace: DSHWorkspace) async throws -> [DSHHostTool] {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            browser = nil
            return []
        }
        guard let url = URL(string: input), var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw NativeBrowserError.invalidOrigins
        }
        origin.percentEncodedPath = ""
        origin.percentEncodedQuery = nil
        origin.percentEncodedFragment = nil
        guard let originURL = origin.url else { throw NativeBrowserError.invalidOrigins }
        let upload = NativeBrowser.UploadAccess(workspace: workspace) { [weak self] page in
            try await self?.chooseUpload(for: page)
        }
        let approveForm: NativeBrowser.ApproveForm?
        if useBrowserSessionForDownloads {
            approveForm = { [weak self] form in
                guard let self else { return false }
                return try await self.confirm(.form(form))
            }
        } else { approveForm = nil }
        let page = try await NativeBrowser.open(allowedOrigins: [originURL], uploadAccess: upload, approveForm: approveForm)
        try page.navigate(to: url)
        browser = page
        let authentication: NativeBrowserDownloadAuthentication = useBrowserSessionForDownloads ? .browserSession : .independent
        let downloads = DSHBrowserTools.Downloads(workspace: workspace, authentication: authentication) { [weak self] preview in
            guard let self else { return false }
            return try await self.confirm(.download(preview))
        }
        return DSHBrowserTools(browser: page, approveScroll: { [weak self] url, direction in
            guard let self else { return false }
            return try await self.confirm(.scroll(url, direction))
        }, approveRegionScroll: { [weak self] preview in
            guard let self else { return false }
            return try await self.confirm(.regionScroll(preview))
        }, downloads: downloads) { [weak self] approval in
            guard let self else { return false }
            return try await self.confirm(.browser(approval))
        }.tools
    }

    func answer(_ id: UUID, allow: Bool) {
        guard request?.id == id else { return }
        let pendingReply = reply
        reply = nil
        request = nil
        pendingReply?.resume(returning: allow)
    }

    private func confirm(_ approval: Approval) async throws -> Bool {
        try Task.checkCancellation()
        guard request == nil, upload == nil else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                reply = continuation
                request = Request(id: id, approval: approval)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.answer(id, allow: false) }
        }
    }

    func finishUpload(_ item: URL?) {
        let pending = upload
        upload = nil
        uploadOrigin = nil
        pending?.reply.resume(returning: item)
    }

    private func chooseUpload(for origin: URL) async throws -> URL? {
        try Task.checkCancellation()
        guard upload == nil, request == nil else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                upload = (id, continuation)
                uploadOrigin = origin
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                if self?.upload?.id == id { self?.finishUpload(nil) }
            }
        }
    }
}

@MainActor
struct VerificationBrowserSection: View {
    @ObservedObject var session: VerificationBrowserSession
    let locked: Bool
    let toolApproval: Harness.Approval?
    let decideTool: (DSHApproval, DSHValue) -> Void
    @State private var selectingUpload = false

    var body: some View {
        Section {
            if let browser = session.browser, locked {
                VerificationBrowserCanvas(browserView: browser.contentView)
                    .frame(height: 340)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                if let toolApproval {
                    Text(toolApproval.name).font(.subheadline)
                    Button("仅允许一次", systemImage: "checkmark.circle") { decideTool(.allowOnce, toolApproval.id) }
                    Button("拒绝", systemImage: "xmark.circle", role: .destructive) { decideTool(.reject, toolApproval.id) }
                }
                if let request = session.request {
                    confirmation(request)
                }
                if let origin = session.uploadOrigin {
                    LabeledContent("网页请求上传文件", value: origin.host ?? "")
                    Button("选择文件", systemImage: "folder") { selectingUpload = true }
                    Button("取消上传", systemImage: "xmark.circle", role: .cancel) { session.finishUpload(nil) }
                }
            } else {
                TextField("网页地址（可选）", text: $session.address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(locked)
                if !session.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Toggle("下载使用网页登录状态", isOn: $session.useBrowserSessionForDownloads)
                        .disabled(locked)
                }
            }
        } header: {
            Label("网页", systemImage: "safari")
        }
        .fileImporter(isPresented: $selectingUpload, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            session.finishUpload((try? result.get())?.first)
        } onCancellation: {
            session.finishUpload(nil)
        }
        .onDisappear {
            if !selectingUpload { session.finishUpload(nil) }
        }
    }

    @ViewBuilder
    private func confirmation(_ request: VerificationBrowserSession.Request) -> some View {
        switch request.approval {
        case .browser(.read(let page)):
            Label("向当前模型发送可见网页内容", systemImage: "doc.text.magnifyingglass")
            Text(page.host ?? "").font(.footnote)
        case .browser(.interaction(let preview)):
            switch preview.interaction {
            case .pressButton:
                Label(preview.label, systemImage: "cursorarrow.click")
            case .fillText(let text):
                Label(preview.label, systemImage: "keyboard")
                Text(text).textSelection(.enabled)
            case .selectOption(let option):
                Label(preview.label, systemImage: "list.bullet.rectangle")
                LabeledContent("网页第 \(option.id + 1) 项") {
                    Text(verbatim: option.label).textSelection(.enabled)
                }.font(.footnote)
            }
            Text(preview.pageURL.host ?? "").font(.footnote)
        case .scroll(let page, let direction):
            Label(direction.approvalTitle, systemImage: "arrow.\(direction.rawValue)")
            Text(page.host ?? "").font(.footnote)
        case .regionScroll(let preview):
            Label(preview.direction.approvalTitle, systemImage: "arrow.\(preview.direction.rawValue)")
            LabeledContent("网页区域") { Text(verbatim: preview.label) }.font(.footnote)
            Text(preview.pageURL.host ?? "").font(.footnote)
        case .download(let preview):
            Label(preview.filename, systemImage: "arrow.down.to.line")
            Text((preview.resourceURL.host ?? "") + " → 工作区").font(.footnote)
            if preview.authentication == .browserSession { Text("使用此网页的登录状态").font(.footnote) }
        case .form(let form):
            Label("提交网页表单", systemImage: "checkmark.shield")
            Text(form.actionURL.host ?? "").font(.footnote)
        }
        Button("确认网页操作", systemImage: "checkmark.circle") { session.answer(request.id, allow: true) }
        Button("拒绝", systemImage: "xmark.circle", role: .destructive) { session.answer(request.id, allow: false) }
    }
}

private extension NativeBrowserScrollDirection {
    var approvalTitle: String {
        switch self {
        case .up: "向上滚动"
        case .down: "向下滚动"
        case .left: "向左滚动"
        case .right: "向右滚动"
        }
    }
}
