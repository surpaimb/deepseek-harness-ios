import CryptoKit
import Foundation

#if canImport(JavaScriptCore) && (os(iOS) || os(macOS))
import JavaScriptCore

/// A user-selected source archive. The host compiles it before offering a static package for installation.
public struct DSHMiniAppSourcePackage: Codable, Sendable {
    public let formatVersion: Int
    public let manifest: DSHMiniAppManifest
    public let entryModule: String
    public let modules: [String: String]
    public let assets: [String: Data]
    public let stylesheet: String?

    public init(manifest: DSHMiniAppManifest, entryModule: String, modules: [String: String],
                assets: [String: Data] = [:], stylesheet: String? = nil) {
        formatVersion = 1
        self.manifest = manifest
        self.entryModule = entryModule
        self.modules = modules
        self.assets = assets
        self.stylesheet = stylesheet
    }

    public init(archive: Data) throws {
        guard archive.count <= DSHMiniAppPackage.maximumArchiveBytes else { throw DSHMiniAppError.packageTooLarge }
        self = try JSONDecoder().decode(Self.self, from: archive)
    }
}

public enum DSHMiniAppCompilationError: Error, Equatable, LocalizedError, Sendable {
    case assetsUnavailable
    case invalidSourcePackage
    case invalidModule(String)
    case unresolvedImport(module: String, specifier: String)
    case transformFailed(module: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .assetsUnavailable:
            return "The host's pinned React Mini App assets are missing or invalid."
        case .invalidSourcePackage:
            return "The Mini App source archive has an invalid format, entry, or static asset."
        case .invalidModule(let path):
            return "The Mini App module \(path) has an unsupported path or extension."
        case .unresolvedImport(let module, let specifier):
            return "\(module) cannot import \(specifier). Use a packaged local module or a bundled library."
        case .transformFailed(let module, let reason):
            return "Could not transform \(module). \(reason)"
        }
    }
}

/// Transforms source in JavaScriptCore and produces an ordinary offline Mini App.
public actor DSHMiniAppCompiler {
    private let compilerScript: String
    private let runtimeScript: String
    private static let outputPath = "__dsh_react.js"
    private static let libraries: Set<String> = ["react", "react-dom", "react-dom/client", "react/jsx-runtime", "scheduler"]
    private static let extensions: Set<String> = ["js", "jsx", "ts", "tsx"]

    /// Use the host-bundled directory created by build-mini-app-react-assets.sh.
    /// The scripts are verified before any JavaScriptCore evaluation.
    public init(assetsDirectory: URL) throws {
        compilerScript = try Self.load("compiler.js", from: assetsDirectory,
                                       digest: "25dea3d75d5520997527b07db14ef153bc28683511f19b326ce9c3f8de37dd6c")
        runtimeScript = try Self.load("react.js", from: assetsDirectory,
                                      digest: "921095f45561c7cd0fd7899a555ea520b122a2cce123ace2dc4c71cecbd6af66")
    }

    public func compile(_ source: DSHMiniAppSourcePackage) throws -> DSHMiniAppPackage {
        try Self.validate(source)
        try Task.checkCancellation()
        guard let context = JSContext() else { throw DSHMiniAppCompilationError.assetsUnavailable }
        context.evaluateScript(compilerScript)
        guard context.exception == nil,
              let function = context.objectForKeyedSubscript("DSHMiniAppTransform")?.objectForKeyedSubscript("compile"),
              !function.isUndefined else { throw DSHMiniAppCompilationError.assetsUnavailable }

        var transformed = [String: TransformedModule]()
        var imports = [String: [String: String]]()
        var outputBytes = 0
        for (path, text) in source.modules.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let module = try Self.transform(function, context: context, source: text, path: path)
            outputBytes += module.code.utf8.count
            guard outputBytes <= 2 * 1024 * 1024 else { throw DSHMiniAppError.packageTooLarge }
            var resolved = [String: String]()
            for specifier in module.imports {
                guard let target = Self.resolve(specifier, from: path, modules: source.modules) else {
                    throw DSHMiniAppCompilationError.unresolvedImport(module: path, specifier: String(specifier.prefix(240)))
                }
                resolved[specifier] = target
            }
            transformed[path] = module
            imports[path] = resolved
        }

        let script = try bundle(transformed, imports: imports, entry: source.entryModule)
        let stylesheet = source.stylesheet.map { "<link rel=\"stylesheet\" href=\"/\($0)\">" } ?? ""
        let shell = """
            \(stylesheet)<div id="root"></div><script src="/\(Self.outputPath)"></script>
            """
        var assets = source.assets
        assets[source.manifest.entryPoint] = Data(shell.utf8)
        assets[Self.outputPath] = Data(script.utf8)
        let package = DSHMiniAppPackage(manifest: source.manifest, assets: assets)
        try package.validate()
        try Task.checkCancellation()
        return package
    }

    private struct TransformedModule: Decodable {
        let code: String
        let imports: [String]
    }

    private static func load(_ name: String, from directory: URL, digest: String) throws -> String {
        guard directory.isFileURL else { throw DSHMiniAppCompilationError.assetsUnavailable }
        let file = directory.appendingPathComponent(name)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
              (1...(2 * 1024 * 1024)).contains(size), let data = try? Data(contentsOf: file), data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              let script = String(data: data, encoding: .utf8) else { throw DSHMiniAppCompilationError.assetsUnavailable }
        return script
    }

    private static func validate(_ source: DSHMiniAppSourcePackage) throws {
        guard source.formatVersion == 1, !source.modules.isEmpty, source.modules[source.entryModule] != nil,
              DSHMiniAppPackage.isValidAssetPath(source.manifest.entryPoint),
              DSHMiniAppPackage.mimeType(for: source.manifest.entryPoint) == "text/html",
              source.assets[source.manifest.entryPoint] == nil, source.assets[outputPath] == nil else {
            throw DSHMiniAppCompilationError.invalidSourcePackage
        }
        if let stylesheet = source.stylesheet,
           source.assets[stylesheet] == nil || DSHMiniAppPackage.mimeType(for: stylesheet) != "text/css" {
            throw DSHMiniAppCompilationError.invalidSourcePackage
        }
        guard source.modules.count <= 32, source.assets.count <= 126 else { throw DSHMiniAppError.packageTooLarge }
        var remaining = 512 * 1024
        for (path, code) in source.modules {
            guard DSHMiniAppPackage.isValidAssetPath(path),
                  extensions.contains((path as NSString).pathExtension.lowercased()),
                  path != outputPath, source.assets[path] == nil else {
                throw DSHMiniAppCompilationError.invalidModule(path)
            }
            let size = code.utf8.count
            guard size <= min(128 * 1024, remaining) else { throw DSHMiniAppError.packageTooLarge }
            remaining -= size
        }
        var assetBytes = 6 * 1024 * 1024
        for (path, bytes) in source.assets {
            guard DSHMiniAppPackage.isValidAssetPath(path),
                  let type = DSHMiniAppPackage.mimeType(for: path), type != "text/html", type != "text/javascript" else {
                throw DSHMiniAppCompilationError.invalidSourcePackage
            }
            guard bytes.count <= assetBytes else { throw DSHMiniAppError.packageTooLarge }
            assetBytes -= bytes.count
        }
    }

    private static func transform(_ function: JSValue, context: JSContext, source: String, path: String) throws -> TransformedModule {
        let result = function.call(withArguments: [source, path])
        if let error = context.exception {
            throw DSHMiniAppCompilationError.transformFailed(module: path, reason: String((error.toString() ?? "Invalid source").prefix(300)))
        }
        guard let result, result.isString, let json = result.toString() else {
            throw DSHMiniAppCompilationError.assetsUnavailable
        }
        return try JSONDecoder().decode(TransformedModule.self, from: Data(json.utf8))
    }

    private static func resolve(_ specifier: String, from module: String, modules: [String: String]) -> String? {
        if libraries.contains(specifier) { return specifier }
        guard specifier.utf8.count <= 240, specifier.hasPrefix("./") || specifier.hasPrefix("../") else { return nil }
        var parts = module.split(separator: "/").dropLast().map(String.init)
        for part in specifier.split(separator: "/", omittingEmptySubsequences: false) {
            if part == "." { continue }
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else {
                guard DSHMiniAppPackage.isValidAssetPath(String(part)) else { return nil }
                parts.append(String(part))
            }
        }
        let path = parts.joined(separator: "/")
        return modules[path] == nil ? nil : path
    }

    private func bundle(_ modules: [String: TransformedModule], imports: [String: [String: String]], entry: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let moduleFunctions = try modules.sorted(by: { $0.key < $1.key }).map { (path, module) -> String in
            let id = String(decoding: try encoder.encode(path), as: UTF8.self)
            return "[\(id), function(module, exports, require) {\n\(module.code)\n}]"
        }.joined(separator: ",\n")
        let resolution = String(decoding: try encoder.encode(imports), as: UTF8.self)
        let entryID = String(decoding: try encoder.encode(entry), as: UTF8.self)
        return """
            (function () {
            'use strict';
            \(runtimeScript)
            const libraries = DSHMiniAppLibraries.default;
            const sources = new Map([\(moduleFunctions)]);
            const resolutions = \(resolution);
            const loaded = new Map();
            const own = Function.call.bind(Object.prototype.hasOwnProperty);
            function load(path) {
              if (own(libraries, path)) return libraries[path];
              if (loaded.has(path)) return loaded.get(path).exports;
              const module = { exports: {} };
              loaded.set(path, module);
              try {
                const dependencies = resolutions[path];
                sources.get(path)(module, module.exports, specifier => {
                  if (typeof specifier !== 'string' || !own(dependencies, specifier)) {
                    throw new Error('Undeclared Mini App import');
                  }
                  return load(dependencies[specifier]);
                });
                return module.exports;
              } catch (error) {
                loaded.delete(path);
                throw error;
              }
            }
            load(\(entryID));
            })();
            """
    }
}
#endif
