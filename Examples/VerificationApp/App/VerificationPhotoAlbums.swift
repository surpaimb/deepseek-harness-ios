import DSHRuntime
import Photos
import SwiftUI

@MainActor
final class VerificationPhotoAlbumSession: ObservableObject {
    struct Request {
        let id: UUID
        let approval: DSHPhotoAlbumApproval
    }

    @Published private(set) var authorization: NativeCapabilityStatus
    @Published private(set) var enabled: Bool
    @Published private(set) var request: Request?
    private let photos = NativeCapabilities()
    private var adapter: DSHPhotoAlbumTools?
    private var reply: CheckedContinuation<Bool, Never>?

    init(enabled: Bool) {
        let status = photos.status(for: .photoAlbums)
        authorization = status
        self.enabled = enabled && status == .available
    }

    func authorize() async throws -> Bool {
        authorization = try await photos.requestAuthorization(for: .photoAlbums)
        return authorization == .available
    }

    /// Returns whether a previously connected library lost its system authorization.
    func refreshAuthorization() -> Bool {
        authorization = photos.status(for: .photoAlbums)
        guard enabled && authorization != .available else { return false }
        setEnabled(false)
        return true
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled {
            cancelRequest()
            adapter = nil
        }
    }

    func registrations(enabled: Bool) -> [DSHHostTool] {
        guard enabled else { return [] }
        if let adapter { return adapter.tools }
        let adapter = DSHPhotoAlbumTools { [weak self] approval in
            guard let self else { return false }
            return try await self.confirm(approval)
        }
        self.adapter = adapter
        return adapter.tools
    }

    func answer(_ id: UUID, allow: Bool) {
        guard request?.id == id else { return }
        let pending = reply
        reply = nil
        request = nil
        pending?.resume(returning: allow && enabled && photos.status(for: .photoAlbums) == .available)
    }

    func cancelRequest() {
        if let request { answer(request.id, allow: false) }
    }

    private func confirm(_ approval: DSHPhotoAlbumApproval) async throws -> Bool {
        try Task.checkCancellation()
        guard enabled, photos.status(for: .photoAlbums) == .available, request == nil else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                reply = continuation
                request = Request(id: id, approval: approval)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.answer(id, allow: false) }
        }
    }
}

@MainActor
struct VerificationPhotoAlbumSection: View {
    static let scrollTarget = "verification-photo-album"

    @ObservedObject var session: VerificationPhotoAlbumSession
    let connecting: Bool
    let running: Bool
    let modelService: String
    let configure: (Bool) -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            if session.enabled {
                Button("断开相簿", systemImage: "link.badge.minus") { configure(false) }
                    .disabled(connecting)
                    .accessibilityIdentifier("photo-albums-disconnect")
            } else if session.authorization == .available || session.authorization == .requiresAuthorization {
                Button("连接相簿", systemImage: "link.badge.plus") { configure(true) }
                    .disabled(connecting || running)
                    .accessibilityIdentifier("photo-albums-connect")
            } else if session.authorization == .denied || session.authorization == .limited {
                Button("打开照片权限设置", systemImage: "gear") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } else {
                Label("相簿不可用", systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let request = session.request {
                requestRows(request.approval)
                Button("确认相簿操作", systemImage: "checkmark.circle",
                       role: isDestructive(request.approval) ? .destructive : nil) {
                    session.answer(request.id, allow: true)
                }
                .accessibilityIdentifier("photo-albums-approve")
                Button("拒绝相簿操作", systemImage: "xmark.circle") { session.answer(request.id, allow: false) }
                    .accessibilityIdentifier("photo-albums-deny")
            }
        } header: {
            Label("系统相簿", systemImage: "photo.on.rectangle")
        }
        .id(Self.scrollTarget)
    }

    @ViewBuilder
    private func requestRows(_ approval: DSHPhotoAlbumApproval) -> some View {
        switch approval {
        case .listAlbums:
            Label("读取相簿名", systemImage: "list.bullet")
            LabeledContent("发送给模型", value: modelService)
        case .readAlbum(let album):
            Label("读取相簿项目", systemImage: "photo.on.rectangle")
            LabeledContent("相簿") { Text(verbatim: album.title) }
            LabeledContent("发送给模型", value: modelService)
        case .createAlbum(let title):
            Label("新建相簿", systemImage: "plus.rectangle.on.rectangle")
            LabeledContent("相簿名") { Text(verbatim: title) }
        case .editAlbum(let album, let change, let assets):
            switch change {
            case .rename(let name):
                Label("重命名相簿", systemImage: "pencil")
                LabeledContent("新名称") { Text(verbatim: name) }
            case .add: Label("添加到相簿", systemImage: "plus.circle")
            case .remove: Label("从相簿移出", systemImage: "minus.circle")
            case .delete: Label("删除相簿", systemImage: "trash")
            }
            LabeledContent("相簿") { Text(verbatim: album.title) }
            ForEach(assets) { VerificationPhotoAssetRow(asset: $0) }
        case .editAssets(let change, let assets):
            switch change {
            case .setFavorite(let favorite):
                Label(favorite ? "收藏项目" : "取消收藏", systemImage: favorite ? "heart.fill" : "heart.slash")
            case .setHidden(let hidden):
                Label(hidden ? "隐藏项目" : "取消隐藏", systemImage: hidden ? "eye.slash" : "eye")
            case .delete: Label("从照片库删除项目", systemImage: "trash")
            }
            ForEach(assets) { VerificationPhotoAssetRow(asset: $0) }
        }
    }

    private func isDestructive(_ approval: DSHPhotoAlbumApproval) -> Bool {
        switch approval {
        case .editAlbum(_, .delete, _), .editAssets(.delete, _): true
        default: false
        }
    }
}

@MainActor
private struct VerificationPhotoAssetRow: View {
    let asset: NativePhotoAlbumAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        HStack {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: asset.kind == .image ? "photo" : "film").foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44).clipped().clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading) {
                Label("\(asset.pixelWidth) × \(asset.pixelHeight)", systemImage: asset.kind == .image ? "photo" : "film")
                if let date = asset.creationDate { Text(date, format: .dateTime.year().month().day()) }
            }.font(.caption)
        }
        .onAppear {
            let fetch = PHFetchOptions()
            fetch.includeHiddenAssets = true
            guard let item = PHAsset.fetchAssets(withLocalIdentifiers: [asset.id], options: fetch).firstObject else { return }
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = false
            requestID = PHImageManager.default().requestImage(for: item, targetSize: CGSize(width: 112, height: 112),
                                                               contentMode: .aspectFill, options: options) { image, _ in
                Task { @MainActor in if requestID != nil { self.image = image } }
            }
        }
        .onDisappear {
            if let requestID { PHImageManager.default().cancelImageRequest(requestID) }
            requestID = nil
        }
    }
}
