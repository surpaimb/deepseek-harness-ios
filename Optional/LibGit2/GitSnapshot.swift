import Darwin
import DSHRuntime
import Foundation

struct GitSnapshot {
    struct Head: Equatable {
        let reference: String?
        let commit: String?
    }

    let workspace: DSHWorkspace
    let metadataPath: String
    let directory: URL
    private let fileLimit = 64 * 1024 * 1024
    private var remainingBytes: Int
    private var remainingFiles: Int
    private(set) var shallowRoots = Set<String>()

    init(workspace: DSHWorkspace, repositoryPath: String, directory: URL,
         byteLimit: Int = 128 * 1024 * 1024, entryLimit: Int = 20_000) {
        self.workspace = workspace
        metadataPath = repositoryPath.isEmpty ? ".git" : repositoryPath + "/.git"
        self.directory = directory
        remainingBytes = byteLimit
        remainingFiles = entryLimit
    }

    mutating func copy() async throws -> Int {
        try await copyHead()
        try await copyShallowBoundary()
        try write(Data("[core]\n\trepositoryformatversion = 0\n\tbare = true\n".utf8), to: "config")
        try makeDirectory("refs")
        try makeDirectory("objects")
        let entries = try await workspace.list(metadataPath + "/objects")
        var packs = 0
        for entry in entries {
            try Task.checkCancellation()
            if entry.name == "pack" {
                guard entry.kind == .directory else { throw DSHNativeGit.Failure.invalidRepository }
                packs = try await copyPacks()
            } else if isLowercaseHex(entry.name, count: 2) {
                guard entry.kind == .directory else { throw DSHNativeGit.Failure.invalidRepository }
                let name = "objects/" + entry.name
                try makeDirectory(name)
                for object in try await workspace.list(metadataPath + "/" + name)
                    where isLowercaseHex(object.name, count: 38) {
                    try await copyObject(object, from: name)
                }
            }
        }
        return packs
    }

    func sourceHead() async throws -> Head {
        let head = try await workspace.read(metadataPath + "/HEAD", maxBytes: 4096)
        guard let line = String(data: head, encoding: .utf8)?.trimmingCharacters(in: .newlines) else {
            throw DSHNativeGit.Failure.invalidRepository
        }
        if isLowercaseHex(line, count: 40) {
            return Head(reference: nil, commit: line)
        }
        let prefix = "ref: refs/heads/"
        guard line.hasPrefix(prefix) else { throw DSHNativeGit.Failure.invalidRepository }
        let branch = line.dropFirst(prefix.count)
        let forbidden: Set<UInt8> = [126, 94, 58, 63, 42, 91, 92]
        guard branch.utf8.count <= 1024,
              !branch.contains(".."), !branch.contains("@{"),
              branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ component in
                  !component.isEmpty && !component.hasPrefix(".") && !component.hasSuffix(".") &&
                  !component.lowercased().hasSuffix(".lock") &&
                  component.utf8.allSatisfy { byte in
                      byte > 32 && byte != 127 && !forbidden.contains(byte)
                  }
              }) else { throw DSHNativeGit.Failure.invalidRepository }
        let ref = "refs/heads/" + branch
        let value = try await readOptional(metadataPath + "/" + ref, maxBytes: 4096)
        if let value {
            guard let oid = String(data: value, encoding: .utf8)?.trimmingCharacters(in: .newlines),
                  isLowercaseHex(oid, count: 40) else { throw DSHNativeGit.Failure.invalidRepository }
            return Head(reference: ref, commit: oid)
        } else if let packed = try await readOptional(metadataPath + "/packed-refs", maxBytes: 1024 * 1024) {
            let matches = String(decoding: packed, as: UTF8.self).split(separator: "\n").filter { $0.hasSuffix(" " + ref) }
            guard matches.count <= 1 else { throw DSHNativeGit.Failure.invalidRepository }
            if let match = matches.first {
                let oid = String(match.dropLast(ref.count + 1))
                guard isLowercaseHex(oid, count: 40) else { throw DSHNativeGit.Failure.invalidRepository }
                return Head(reference: ref, commit: oid)
            }
        }
        return Head(reference: ref, commit: nil)
    }

    private func copyHead() async throws {
        let source = try await sourceHead()
        if let reference = source.reference {
            if let commit = source.commit {
                try write(Data((commit + "\n").utf8), to: reference)
            }
            try write(Data(("ref: " + reference + "\n").utf8), to: "HEAD")
        } else if let commit = source.commit {
            try write(Data((commit + "\n").utf8), to: "HEAD")
        }
    }

    private mutating func copyShallowBoundary() async throws {
        guard let data = try await readOptional(metadataPath + "/shallow", maxBytes: 1024 * 1024) else { return }
        let ids = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard !ids.isEmpty, ids.allSatisfy({ isLowercaseHex(String($0), count: 40) }) else {
            throw DSHNativeGit.Failure.invalidRepository
        }
        shallowRoots = Set(ids.map(String.init))
        try write(Data((ids.joined(separator: "\n") + "\n").utf8), to: "shallow")
    }

    private mutating func copyPacks() async throws -> Int {
        let name = "objects/pack"
        try makeDirectory(name)
        let entries = try await workspace.list(metadataPath + "/" + name)
        var packNames = Set<String>()
        var indexNames = Set<String>()
        for entry in entries where entry.name.hasPrefix("pack-") {
            let stem = String(entry.name.dropFirst(5).prefix(40))
            guard isLowercaseHex(stem, count: 40) else { continue }
            switch String(entry.name.dropFirst(45)) {
            case ".pack": packNames.insert(stem)
            case ".idx": indexNames.insert(stem)
            default: continue
            }
            try await copyObject(entry, from: name)
        }
        guard packNames == indexNames else { throw DSHNativeGit.Failure.invalidRepository }
        return packNames.count
    }

    private mutating func copyObject(_ entry: DSHWorkspaceEntry, from folder: String) async throws {
        guard entry.kind == .file else { throw DSHNativeGit.Failure.invalidRepository }
        guard let size = entry.size, size <= Int64(min(fileLimit, remainingBytes)), remainingFiles > 0 else {
            throw DSHNativeGit.Failure.snapshotLimit
        }
        try Task.checkCancellation()
        let relative = folder + "/" + entry.name
        let bytes = try await workspace.read(metadataPath + "/" + relative, maxBytes: min(fileLimit, remainingBytes))
        remainingBytes -= bytes.count
        remainingFiles -= 1
        try write(bytes, to: relative)
    }

    private func readOptional(_ path: String, maxBytes: Int) async throws -> Data? {
        do { return try await workspace.read(path, maxBytes: maxBytes) }
        catch DSHWorkspaceError.fileSystem(let code) where code == ENOENT { return nil }
    }

    private func makeDirectory(_ relative: String) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(relative, isDirectory: true),
                                                withIntermediateDirectories: true)
    }

    private func write(_ data: Data, to path: String) throws {
        let location = directory.appendingPathComponent(path, isDirectory: false)
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: location)
    }
}

func isLowercaseHex(_ value: String, count: Int) -> Bool {
    value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}
