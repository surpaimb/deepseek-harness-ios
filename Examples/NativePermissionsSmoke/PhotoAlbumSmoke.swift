import DSHRuntime
import Foundation
import Photos
import UIKit

@MainActor
enum PhotoAlbumSmoke {
    enum Phase: String { case photoAlbumsReset, photoAlbumsGranted, photoAlbumsRevoked }

    struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        let error: String?
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor
    private final class Consent {
        var allow = true
        var requests: [DSHPhotoAlbumApproval] = []
        var beforeDecision: (@MainActor (DSHPhotoAlbumApproval) async throws -> Void)?
    }

    static func verify(_ phase: Phase, runID: UUID) async -> Report {
        let photos = NativeCapabilities()
        do {
            if phase == .photoAlbumsGranted {
                let hiddenProtected = try await exercise(photos, runID: runID)
                var checks = ["fullAccess": true, "separateApprovals": true,
                    "regularAlbums": true, "assetMetadata": true, "opaqueIdentifiers": true, "membership": true,
                    "staleSelectionRejected": true, "rename": true, "albumDeletionPreservesAsset": true,
                    "assetApproval": true, "assetChangedDuringApproval": true, "assetFavorite": true, "assetHide": true,
                    "systemDeleteCancellation": true, "exactAssetDeleted": true,
                    "syntheticAssetRemoved": true]
                checks[hiddenProtected ? "hiddenProtectedByPhotos" : "accessibleAssetUnhide"] = true
                return .init(passed: true, checks: checks, error: nil)
            }
            let expected: NativeCapabilityStatus = phase == .photoAlbumsReset ? .requiresAuthorization : .denied
            try require(photos.status(for: .photoAlbums) == expected, "Unexpected album authorization state")
            do {
                _ = try photos.photoAlbums()
                throw Failure(message: "An unauthorized host read its albums")
            } catch NativeCapabilityError.unavailable(.photoAlbums, let state) {
                try require(state == expected, "Album reads lost the authorization state")
            }
            do {
                _ = try await photos.editPhotoAssets([], change: .delete) { _, _ in
                    throw Failure(message: "An unauthorized change reached confirmation")
                }
                throw Failure(message: "An unauthorized host edited its photos")
            } catch NativeCapabilityError.unavailable(.photoAlbums, let state) {
                try require(state == expected, "Asset edits lost the authorization state")
            }
            return .init(passed: true, checks: ["expectedAuthorization": true, "albumReadBlocked": true, "assetEditBlocked": true], error: nil)
        } catch {
            return .init(passed: false, checks: [:], error: error.localizedDescription)
        }
    }

    private static func exercise(_ photos: NativeCapabilities, runID: UUID) async throws -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard let enginePort = environment["DSH_PHOTO_ENGINE_PORT"].flatMap(Int.init),
              let modelPort = environment["DSH_PHOTO_MODEL_PORT"].flatMap(Int.init),
              let url = URL(string: "http://127.0.0.1:\(modelPort)/v1"),
              let token = environment["DSH_PHOTO_ENGINE_TOKEN"], let workspace = environment["DSH_PHOTO_WORKSPACE"] else {
            throw Failure(message: "Missing local Photos tool fixture")
        }
        var status = photos.status(for: .photoAlbums)
        if status == .requiresAuthorization { status = try await photos.requestAuthorization(for: .photoAlbums) }
        try require(status == .available, "Full Photos access was not granted (\(status))")
        let consent = Consent()
        let adapter = DSHPhotoAlbumTools { preview in
            consent.requests.append(preview)
            try await consent.beforeDecision?(preview)
            return consent.allow
        }
        let dispatcher = DSHHostToolDispatcher(tools: adapter.tools)
        let client = try DSHClient(port: enginePort, token: token)
        try await client.initialize(workspace: URL(fileURLWithPath: workspace, isDirectory: true), model: .init(
            provider: "openai-compatible", model: "photo-album-fixture", baseURL: url, apiKey: "local-photo-album-fixture"
        ), tools: dispatcher.tools)

        func call(_ name: String, _ input: [String: DSHValue], decision: DSHApproval = .allowOnce) async throws -> String {
            try await turn(name, input: input, decision: decision, using: client, dispatcher: dispatcher)
        }
        let prefix = "DSH Photo \(runID.uuidString.prefix(8))"
        let sourceName = "\(prefix) Source"
        let destinationName = "\(prefix) Destination"
        func localAlbum(_ name: String) throws -> NativePhotoAlbum {
            guard let album = try photos.photoAlbums(limit: 100).albums.first(where: { $0.title == name }) else {
                throw Failure(message: "Missing expected synthetic album")
            }
            return album
        }

        let create: [String: DSHValue] = ["title": .string(sourceName)]
        _ = try await call("host_photo_album_create", create, decision: .reject)
        try require(consent.requests.isEmpty, "A DSH denial reached native confirmation")
        consent.allow = false
        let denied = try await call("host_photo_album_create", create)
        try require(denied.contains("declined") && (try? localAlbum(sourceName)) == nil, "Native denial created an album")
        consent.allow = true
        let sourceResult = try await call("host_photo_album_create", create)
        let destinationResult = try await call("host_photo_album_create", ["title": .string(destinationName)])
        guard let sourceID = try json(sourceResult)["album"]?["id"]?.string,
              let destinationID = try json(destinationResult)["album"]?["id"]?.string else {
            throw Failure(message: "DSH did not receive synthetic album handles")
        }
        let source = try localAlbum(sourceName)
        let destination = try localAlbum(destinationName)
        try require(sourceID != source.id && destinationID != destination.id, "Tool disclosed a PhotoKit album identifier")
        guard let photoID = try await photos.addPhotoToLibrary(fixtureImage()) else {
            throw Failure(message: "Missing receipt for the synthetic image")
        }
        try await photos.editPhotoAlbum(source, change: .add([photoID]))
        let sourceItems = try await call("host_photo_album_items", ["album_id": .string(sourceID)])
        guard let asset = try json(sourceItems)["assets"]?.array?.first, let assetID = asset["id"]?.string else {
            throw Failure(message: "The selected source album did not return an asset")
        }
        try require(assetID != photoID && asset["kind"]?.string == "image" && asset["width"]?.integer == 12 && asset["height"]?.integer == 8,
                    "The DSH asset metadata or opaque ID was invalid")
        let added = try await call("host_photo_album_edit", ["album_id": .string(destinationID), "action": .string("add"),
                                                            "asset_ids": .array([.string(assetID)])])
        try require(try json(added)["updated"] == .bool(true) && photos.photoAlbumAssets(in: destination).assets.map(\.id) == [photoID],
                    "The approved add did not change the destination")
        let stale = try await call("host_photo_album_edit", ["album_id": .string(destinationID), "action": .string("remove"),
                                                            "asset_ids": .array([.string(assetID)])])
        try require(stale.contains("Select a valid album"), "The previous item snapshot was accepted")
        let destinationItems = try await call("host_photo_album_items", ["album_id": .string(destinationID)])
        guard let removalID = try json(destinationItems)["assets"]?.array?.first?["id"]?.string else {
            throw Failure(message: "The destination did not return its newly added item")
        }
        let removed = try await call("host_photo_album_edit", ["album_id": .string(destinationID), "action": .string("remove"),
                                                              "asset_ids": .array([.string(removalID)])])
        try require(try json(removed)["updated"] == .bool(true) && photos.photoAlbumAssets(in: destination).assets.isEmpty &&
                    photos.photoAlbumAssets(in: source).assets.map(\.id) == [photoID], "Removing the membership affected the original photo")

        let renamed = "\(prefix) Renamed"
        let outsideChange = "\(prefix) Changed"
        let rename: [String: DSHValue] = ["album_id": .string(destinationID), "action": .string("rename"), "title": .string(renamed)]
        consent.beforeDecision = { request in
            if case .editAlbum(_, .rename, _) = request { try await photos.editPhotoAlbum(destination, change: .rename(outsideChange)) }
        }
        let changed = try await call("host_photo_album_edit", rename)
        consent.beforeDecision = nil
        try require(changed.contains("selected album has changed") && (try? localAlbum(renamed)) == nil,
                    "An album changed during approval reused the old confirmation")
        try await photos.editPhotoAlbum(localAlbum(outsideChange), change: .rename(destinationName))
        let updated = try await call("host_photo_album_edit", rename)
        try require(try json(updated)["updated"] == .bool(true) && localAlbum(renamed).id == destination.id,
                    "The approval did not rename the selected album")
        guard let retainedPhotoID = try await photos.addPhotoToLibrary(fixtureImage(width: 16)) else {
            throw Failure(message: "Missing receipt for the synthetic comparison photo")
        }
        try await photos.editPhotoAlbum(source, change: .add([retainedPhotoID]))
        try await exerciseAssetEdits(photos, sourceID: sourceID, photoID: photoID,
                                     retainedPhotoID: retainedPhotoID, consent: consent, call: call)
        let hiddenProtected = try await exerciseAssetHide(photos, source: source, sourceID: sourceID,
                                                           retainedPhotoID: retainedPhotoID, call: call)
        for id in [destinationID, sourceID] {
            let deletion = try await call("host_photo_album_edit", ["album_id": .string(id), "action": .string("delete")])
            try require(try json(deletion)["updated"] == .bool(true), "The synthetic album was not removed")
        }
        let receipt = PHAsset.fetchAssets(withLocalIdentifiers: [retainedPhotoID], options: nil)
        try require(receipt.count == 1 && (try? localAlbum(renamed)) == nil && (try? localAlbum(sourceName)) == nil,
                    "Deleting the album removed an original photo or left the album")
        // Only the exact synthetic asset created by this test is eligible for cleanup.
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(receipt) }
        try require(PHAsset.fetchAssets(withLocalIdentifiers: [retainedPhotoID], options: nil).count == 0,
                    "The synthetic asset remained in the active library")
        return hiddenProtected
    }

    private static func exerciseAssetEdits(
        _ photos: NativeCapabilities, sourceID: String, photoID: String, retainedPhotoID: String,
        consent: Consent, call: (String, [String: DSHValue], DSHApproval) async throws -> String
    ) async throws {
        let tool = "host_photo_assets_edit"
        func itemHandle() async throws -> String {
            let output = try await call("host_photo_album_items", ["album_id": .string(sourceID)], .allowOnce)
            guard let id = try json(output)["assets"]?.array?.first(where: { $0["width"]?.integer == 12 })?["id"]?.string else {
                throw Failure(message: "Missing exact synthetic photo handle")
            }
            return id
        }
        func edit(_ id: String, _ action: String, _ value: Bool? = nil, decision: DSHApproval = .allowOnce) async throws -> String {
            var input: [String: DSHValue] = ["asset_ids": .array([.string(id)]), "action": .string(action)]
            if let value { input["value"] = .bool(value) }
            return try await call(tool, input, decision)
        }
        func libraryAsset(_ id: String) -> PHAsset? {
            let options = PHFetchOptions()
            options.includeHiddenAssets = true
            return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
        }

        let id = try await itemHandle()
        let approvalsBefore = consent.requests.count
        _ = try await edit(id, "delete", decision: .reject)
        let rawID = try await edit(photoID, "delete")
        try require(rawID.contains("Select a valid album") && consent.requests.count == approvalsBefore,
                    "A DSH denial or a raw Photos identifier reached the native confirmation")
        consent.allow = false
        let denied = try await edit(id, "delete")
        consent.allow = true
        guard case .editAssets(.delete, let approvedItems) = consent.requests.last else {
            throw Failure(message: "Missing exact photo deletion proposal")
        }
        try require(denied.contains("declined") && approvedItems.map(\.id) == [photoID] && libraryAsset(photoID) != nil,
                    "Native denial did not preserve the exact chosen photo")

        consent.beforeDecision = { request in
            if case .editAssets(.setFavorite(true), let items) = request {
                guard items.map(\.id) == [photoID] else { throw Failure(message: "Approval selected a different photo") }
                _ = try await photos.editPhotoAssets(items, change: .setFavorite(true)) { _, _ in true }
            }
        }
        let stale = try await edit(id, "favorite", true)
        consent.beforeDecision = nil
        try require(stale.contains("has changed") && libraryAsset(photoID)?.isFavorite == true,
                    "The Photos tool applied the stale approval")

        let refreshedID = try await itemHandle()
        let unfavorite = try await edit(refreshedID, "favorite", false)
        try require(try json(unfavorite)["assets"]?.array?.first?["favorite"] == .bool(false) && libraryAsset(photoID)?.isFavorite == false,
                    "Removing favorite did not change the exact photo")
        let favorite = try await edit(refreshedID, "favorite", true)
        try require(try json(favorite)["assets"]?.array?.first?["favorite"] == .bool(true) && libraryAsset(photoID)?.isFavorite == true,
                    "Favorite did not change the exact photo")
        let cancelled = try await edit(refreshedID, "delete")
        try require((try? json(cancelled)["deleted"]) == nil && libraryAsset(photoID) != nil,
                    "System cancellation deleted the synthetic photo")
        let deleted = try await edit(refreshedID, "delete")
        try require(try json(deleted)["deleted"] == .integer(1) && libraryAsset(photoID) == nil &&
                    libraryAsset(retainedPhotoID)?.isFavorite == false && libraryAsset(retainedPhotoID)?.isHidden == false,
                    "Approved deletion removed a different asset or changed the comparison photo")
        let repeated = try await edit(refreshedID, "delete")
        try require(repeated.contains("Select a valid album"), "A deleted opaque photo selection was reused")
    }

    private static func exerciseAssetHide(
        _ photos: NativeCapabilities, source: NativePhotoAlbum, sourceID: String, retainedPhotoID: String,
        call: (String, [String: DSHValue], DSHApproval) async throws -> String
    ) async throws -> Bool {
        guard let hideID = try await photos.addPhotoToLibrary(fixtureImage(width: 20)) else {
            throw Failure(message: "Missing receipt for the synthetic hide photo")
        }
        try await photos.editPhotoAlbum(source, change: .add([hideID]))
        let items = try await call("host_photo_album_items", ["album_id": .string(sourceID)], .allowOnce)
        guard let handle = try json(items)["assets"]?.array?.first(where: { $0["width"]?.integer == 20 })?["id"]?.string else {
            throw Failure(message: "Missing exact synthetic photo handle for hide")
        }
        func setHidden(_ value: Bool) async throws -> String {
            try await call("host_photo_assets_edit", ["asset_ids": .array([.string(handle)]), "action": .string("hide"),
                                                      "value": .bool(value)], .allowOnce)
        }
        let hidden = try await json(setHidden(true))
        try require(try photos.photoAlbumAssets(in: source).assets.map(\.id) == [retainedPhotoID],
                    "The selected photo remained in the visible album or another item disappeared")
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        let exactHidden = PHAsset.fetchAssets(withLocalIdentifiers: [hideID], options: options)
        if exactHidden.count == 0 {
            try require(hidden["unavailable_asset_ids"]?.array == [.string(handle)] && hidden["assets"]?.array?.isEmpty == true,
                        "A photo protected by the system was returned as readable")
            let refused = try await setHidden(false)
            try require(refused.contains("Select a valid album"), "The protected photo handle was reused")
            return true
        }
        try require(hidden["assets"]?.array?.first?["hidden"] == .bool(true) && exactHidden.firstObject?.isHidden == true,
                    "The exact photo lacked the hidden flag")
        let shown = try await json(setHidden(false))
        let visible = PHAsset.fetchAssets(withLocalIdentifiers: [hideID], options: nil)
        try require(shown["assets"]?.array?.first?["hidden"] == .bool(false) && visible.firstObject?.isHidden == false,
                    "Removing hidden status did not change the exact photo")
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(visible) }
        return false
    }

    private static func turn(_ name: String, input: [String: DSHValue], decision: DSHApproval,
                             using client: DSHClient, dispatcher: DSHHostToolDispatcher) async throws -> String {
        let session = try await client.createSession()
        let stream = try await client.events()
        let payload = try JSONEncoder().encode(DSHValue.object(["name": .string(name), "input": .object(input)]))
        try await client.prompt("Photo fixture \(String(decoding: payload, as: UTF8.self))", sessionID: session)
        var asked = false
        var output = ""
        for try await event in stream where event.sessionID == session {
            switch event.method {
            case "approval/request":
                guard let id = event.id else { throw Failure(message: "Missing Photos approval ID") }
                asked = true
                try await client.approve(requestID: id, decision: decision)
            case "tool/execute":
                try require(asked && decision == .allowOnce && dispatcher.handle(event, client: client), "Photos tool executed without DSH approval")
            case "session.assistant-stream": output += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
            case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                try require(asked, "DSH did not request Photos tool approval")
                return output
            default: break
            }
        }
        throw Failure(message: "Photos tool turn closed early")
    }

    private static func fixtureImage(width: Int = 12) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: 8), format: format).pngData { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: 8))
        }
    }

    private static func json(_ text: String) throws -> DSHValue {
        try JSONDecoder().decode(DSHValue.self, from: Data(text.utf8))
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }
}
