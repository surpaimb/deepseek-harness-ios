import Foundation

#if os(iOS)
import Photos

public struct NativePhotoAlbum: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
}

public struct NativePhotoAlbumAsset: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case image, video }
    public let id: String
    public let kind: Kind
    public let creationDate: Date?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isFavorite: Bool
    public let isHidden: Bool
    let modificationDate: Date?
}

public enum NativePhotoAlbumEdit: Equatable, Sendable {
    case rename(String)
    case add([String])
    case remove([String])
    case delete
}

public enum NativePhotoAssetEdit: Equatable, Sendable {
    case setFavorite(Bool)
    case setHidden(Bool)
    case delete
}

public struct NativePhotoAssetEditResult: Equatable, Sendable {
    public let updatedAssets: [NativePhotoAlbumAsset]
    /// IDs Photos stopped exposing after accepting a hide request. Hidden album protection can prevent re-reading them.
    public let unavailableAssetIDs: [String]
}

public enum NativePhotoAlbumError: Error, LocalizedError, Equatable, Sendable {
    case invalidTitle, invalidSelection, albumChanged, assetUnavailable, unsupportedEdit, invalidResult
    case assetChanged, unsupportedAssetEdit, unverifiedAssetEdit, assetEditCancelled, assetEditFailed

    public var errorDescription: String? {
        switch self {
        case .invalidTitle: "Use a single-line album name of up to 256 UTF-8 bytes."
        case .invalidSelection: "Select a valid album and up to 20 distinct photos or videos."
        case .albumChanged: "The selected album has changed. Select it again."
        case .assetUnavailable: "A selected photo or video is unavailable. Select it again."
        case .unsupportedEdit: "The selected album does not support this change."
        case .invalidResult: "Photos did not return a receipt for the change."
        case .assetChanged: "A selected photo or video has changed. Select it again."
        case .unsupportedAssetEdit: "A selected photo or video does not support this change."
        case .unverifiedAssetEdit: "Photos did not confirm the expected library state. Refresh before trying again."
        case .assetEditCancelled: "The change was cancelled in Photos."
        case .assetEditFailed: "Photos could not apply the selected change."
        }
    }
}

extension NativeCapabilities {
    func photoAlbumStatus() -> NativeCapabilityStatus {
        Self.photoAlbumStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    func requestPhotoAlbumAuthorization() async -> NativeCapabilityStatus {
        Self.photoAlbumStatus(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
    }

    private nonisolated static func photoAlbumStatus(_ status: PHAuthorizationStatus) -> NativeCapabilityStatus {
        switch status {
        case .authorized: .available
        case .limited: .limited
        case .notDetermined: .requiresAuthorization
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .unsupported
        }
    }

    /// Reads regular user albums. Restricted library selections still work with the system photo picker.
    public func photoAlbums(limit: Int = 40) throws -> (albums: [NativePhotoAlbum], truncated: Bool) {
        try requirePhotoAlbumAccess()
        let options = try Self.albumFetchOptions(limit: limit)
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
        return ((0..<min(albums.count, limit)).map { Self.album(albums.object(at: $0)) }, albums.count > limit)
    }

    /// Reads bounded metadata from a regular album selected by the host.
    public func photoAlbumAssets(in album: NativePhotoAlbum, limit: Int = 50) throws -> (assets: [NativePhotoAlbumAsset], truncated: Bool) {
        try requirePhotoAlbumAccess()
        let collection = try Self.selectedAlbum(album)
        let options = try Self.albumFetchOptions(limit: limit)
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "mediaType IN %@", [PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue])
        let assets = PHAsset.fetchAssets(in: collection, options: options)
        let visible = (0..<min(assets.count, limit)).map { Self.albumAsset(assets.object(at: $0)) }
        return (visible, assets.count > limit)
    }

    /// Creates the album after the host confirms its name.
    public func createPhotoAlbum(named title: String) async throws -> NativePhotoAlbum {
        try requirePhotoAlbumAccess()
        let name = try Self.photoAlbumTitle(title)
        guard let id = try await Self.performPhotoChange({
            PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
                .placeholderForCreatedAssetCollection.localIdentifier
        }) else { throw NativePhotoAlbumError.invalidResult }
        return .init(id: id, title: name)
    }

    /// Applies one change to the album and asset identities approved by the host.
    /// Removing an asset from an album or deleting the album preserves the original library assets.
    public func editPhotoAlbum(_ album: NativePhotoAlbum, change: NativePhotoAlbumEdit) async throws {
        try requirePhotoAlbumAccess()
        let action: NativePhotoAlbumEdit
        if case .rename(let title) = change { action = .rename(try Self.photoAlbumTitle(title)) }
        else { action = change }
        _ = try await Self.performPhotoChange {
            try Self.applyAlbumEdit(action, to: Self.selectedAlbum(album))
            return nil
        }
    }

    /// Confirms and applies a library change to the exact photos or videos previously selected by the host.
    /// Returns nil for a declined proposal. A completed deletion has no updated assets.
    public func editPhotoAssets(
        _ assets: [NativePhotoAlbumAsset], change: NativePhotoAssetEdit,
        confirm: @MainActor @Sendable ([NativePhotoAlbumAsset], NativePhotoAssetEdit) async throws -> Bool
    ) async throws -> NativePhotoAssetEditResult? {
        try Task.checkCancellation()
        try requirePhotoAlbumAccess()
        let identifiers = assets.map(\.id)
        guard (1...20).contains(identifiers.count), Set(identifiers).count == identifiers.count else {
            throw NativePhotoAlbumError.invalidSelection
        }
        _ = try Self.checkedPhotoAssets(assets, change: change)
        guard try await confirm(assets, change) else { return nil }
        try Task.checkCancellation()
        try requirePhotoAlbumAccess()
        do {
            _ = try await Self.performPhotoChange {
                let selected = try Self.checkedPhotoAssets(assets, change: change)
                switch change {
                case .setFavorite(let value):
                    for asset in selected where asset.isFavorite != value { PHAssetChangeRequest(for: asset).isFavorite = value }
                case .setHidden(let value):
                    for asset in selected where asset.isHidden != value { PHAssetChangeRequest(for: asset).isHidden = value }
                case .delete:
                    PHAssetChangeRequest.deleteAssets(selected as NSArray)
                }
                return nil
            }
        } catch let error as PHPhotosError {
            try requirePhotoAlbumAccess()
            throw error.code == .userCancelled ? NativePhotoAlbumError.assetEditCancelled : NativePhotoAlbumError.assetEditFailed
        }
        try requirePhotoAlbumAccess()
        let refreshed = Self.photoAssetsByID(identifiers)
        if change == .delete {
            guard refreshed.isEmpty else { throw NativePhotoAlbumError.unverifiedAssetEdit }
            return .init(updatedAssets: [], unavailableAssetIDs: [])
        }
        var updatedAssets: [NativePhotoAlbumAsset] = []
        var unavailableIDs: [String] = []
        for original in assets {
            guard let asset = refreshed[original.id] else {
                guard change == .setHidden(true) else { throw NativePhotoAlbumError.unverifiedAssetEdit }
                unavailableIDs.append(original.id)
                continue
            }
            let updated = Self.albumAsset(asset)
            guard updated.kind == original.kind, updated.creationDate == original.creationDate,
                  updated.pixelWidth == original.pixelWidth, updated.pixelHeight == original.pixelHeight else {
                throw NativePhotoAlbumError.unverifiedAssetEdit
            }
            let matches: Bool
            switch change {
            case .setFavorite(let value): matches = updated.isFavorite == value && updated.isHidden == original.isHidden
            case .setHidden(let value): matches = updated.isHidden == value && updated.isFavorite == original.isFavorite
            case .delete: matches = false
            }
            guard matches else { throw NativePhotoAlbumError.unverifiedAssetEdit }
            updatedAssets.append(updated)
        }
        return .init(updatedAssets: updatedAssets, unavailableAssetIDs: unavailableIDs)
    }

    func requirePhotoAlbumAccess() throws {
        let status = status(for: .photoAlbums)
        guard status == .available else { throw NativeCapabilityError.unavailable(.photoAlbums, status) }
    }

    nonisolated static func photoAlbumTitle(_ title: String) throws -> String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(name.utf8.count), name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: .newlines) == nil else { throw NativePhotoAlbumError.invalidTitle }
        return name
    }

    private nonisolated static func albumFetchOptions(limit: Int) throws -> PHFetchOptions {
        guard (1...100).contains(limit) else { throw NativePhotoAlbumError.invalidSelection }
        let options = PHFetchOptions()
        options.fetchLimit = limit + 1
        return options
    }

    private nonisolated static func album(_ collection: PHAssetCollection) -> NativePhotoAlbum {
        .init(id: collection.localIdentifier, title: collection.localizedTitle ?? "")
    }

    private nonisolated static func albumAsset(_ asset: PHAsset) -> NativePhotoAlbumAsset {
        .init(id: asset.localIdentifier, kind: asset.mediaType == .image ? .image : .video,
              creationDate: asset.creationDate, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
              isFavorite: asset.isFavorite, isHidden: asset.isHidden, modificationDate: asset.modificationDate)
    }

    private nonisolated static func photoAssetsByID(_ identifiers: [String]) -> [String: PHAsset] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: options)
        var assets: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }
        return assets
    }

    private nonisolated static func checkedPhotoAssets(_ expected: [NativePhotoAlbumAsset],
                                                       change: NativePhotoAssetEdit) throws -> [PHAsset] {
        let assets = photoAssetsByID(expected.map(\.id))
        let operation: PHAssetEditOperation = change == .delete ? .delete : .properties
        return try expected.map { original in
            guard let asset = assets[original.id] else { throw NativePhotoAlbumError.assetUnavailable }
            guard albumAsset(asset) == original else { throw NativePhotoAlbumError.assetChanged }
            guard asset.canPerform(operation) else { throw NativePhotoAlbumError.unsupportedAssetEdit }
            return asset
        }
    }

    private nonisolated static func selectedAlbum(_ expected: NativePhotoAlbum) throws -> PHAssetCollection {
        guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [expected.id], options: nil).firstObject,
              collection.assetCollectionType == .album, collection.assetCollectionSubtype == .albumRegular,
              album(collection) == expected else { throw NativePhotoAlbumError.albumChanged }
        return collection
    }

    private nonisolated static func applyAlbumEdit(_ change: NativePhotoAlbumEdit, to collection: PHAssetCollection) throws {
        switch change {
        case .rename(let title):
            guard collection.canPerform(.rename), let request = PHAssetCollectionChangeRequest(for: collection) else {
                throw NativePhotoAlbumError.unsupportedEdit
            }
            request.title = title
        case .add(let ids), .remove(let ids):
            guard (1...20).contains(ids.count), Set(ids).count == ids.count else { throw NativePhotoAlbumError.invalidSelection }
            let adding: Bool
            if case .add = change { adding = true } else { adding = false }
            guard collection.canPerform(adding ? .addContent : .removeContent) else { throw NativePhotoAlbumError.unsupportedEdit }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            guard assets.count == ids.count else { throw NativePhotoAlbumError.assetUnavailable }
            let membership = PHAsset.fetchAssets(in: collection, options: nil)
            if !adding {
                var missing = Set(ids)
                membership.enumerateObjects { asset, _, stop in
                    missing.remove(asset.localIdentifier)
                    if missing.isEmpty { stop.pointee = true }
                }
                guard missing.isEmpty else { throw NativePhotoAlbumError.assetUnavailable }
            }
            guard let request = PHAssetCollectionChangeRequest(for: collection, assets: membership) else {
                throw NativePhotoAlbumError.unsupportedEdit
            }
            if adding { request.addAssets(assets) } else { request.removeAssets(assets) }
        case .delete:
            guard collection.canPerform(.delete) else { throw NativePhotoAlbumError.unsupportedEdit }
            PHAssetCollectionChangeRequest.deleteAssetCollections([collection] as NSArray)
        }
    }

    private static func performPhotoChange(_ action: @escaping @Sendable () throws -> String?) async throws -> String? {
        try Task.checkCancellation()
        let receipt = PhotoAlbumChangeReceipt()
        try await PHPhotoLibrary.shared().performChanges {
            receipt.record(Result {
                let status = Self.photoAlbumStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
                guard status == .available else {
                    throw NativeCapabilityError.unavailable(.photoAlbums, status)
                }
                return try action()
            })
        }
        return try receipt.result()
    }
}

private final class PhotoAlbumChangeReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<String?, Error>?

    func record(_ value: Result<String?, Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }

    func result() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let value else { throw NativePhotoAlbumError.invalidResult }
        return try value.get()
    }
}
#endif
