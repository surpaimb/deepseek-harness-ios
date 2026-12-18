import Foundation

public enum DSHGitHubPullRequestError: Error, LocalizedError, Equatable, Sendable {
    case invalidLink, invalidPage, invalidResponse, responseTooLarge, httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidLink: return "Choose an HTTPS GitHub pull request link."
        case .invalidPage: return "GitHub pull request file pages range from 1 to 30."
        case .invalidResponse: return "GitHub returned an unexpected pull request response."
        case .responseTooLarge: return "The GitHub response exceeded the size limit."
        case .httpStatus(let status): return "GitHub returned HTTP \(status)."
        }
    }
}

public struct DSHGitHubPullRequestReference: Equatable, Sendable {
    public let owner: String
    public let repository: String
    public let number: Int

    public init(link: URL) throws {
        guard let url = URLComponents(url: link, resolvingAgainstBaseURL: false),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else {
            throw DSHGitHubPullRequestError.invalidLink
        }
        let parts = url.percentEncodedPath.split(separator: "/")
        guard parts.count == 4 || (parts.count == 5 && parts[4] == "files"),
              parts[0].range(of: "^[A-Za-z0-9-]{1,39}$", options: .regularExpression) != nil,
              parts[1].range(of: "^[A-Za-z0-9_.-]{1,100}$", options: .regularExpression) != nil,
              parts[1] != ".", parts[1] != "..", parts[2] == "pull",
              parts[3].range(of: "^[1-9][0-9]{0,18}$", options: .regularExpression) != nil,
              let number = Int(parts[3]) else {
            throw DSHGitHubPullRequestError.invalidLink
        }
        self.owner = String(parts[0])
        self.repository = String(parts[1])
        self.number = number
    }
}

public struct DSHGitHubPullRequest: Decodable, Equatable, Sendable {
    public struct Commit: Decodable, Equatable, Sendable {
        public let ref: String
        public let sha: String
    }

    public let number: Int
    public let title: String
    public let state: String
    public let body: String?
    public let draft: Bool
    public let merged: Bool
    public let changedFiles: Int
    public let base: Commit
    public let head: Commit
}

public struct DSHGitHubPullRequestFile: Decodable, Equatable, Sendable, Identifiable {
    public let filename: String
    public let previousFilename: String?
    public let status: String
    public let additions: Int
    public let deletions: Int
    public let patch: String?

    public var id: String { filename }
}

public struct DSHGitHubPullRequestFilesPage: Equatable, Sendable {
    public let files: [DSHGitHubPullRequestFile]
    public let nextPage: Int?
    public let serviceLimitReached: Bool
}

/// Foreground GitHub PR inspection for a link selected by the host. Treat PR text and file patches as untrusted input.
public final class DSHGitHubPullRequestClient: Sendable {
    public typealias Authorization = @Sendable (URL) async throws -> String?
    private let authorization: Authorization
    private let session: URLSession

    /// Supply a host-owned read grant for private repositories. Public repositories can be requested anonymously.
    public convenience init(authorization: @escaping Authorization = { _ in nil }) {
        self.init(configuration: .ephemeral, authorization: authorization)
    }

    init(configuration: URLSessionConfiguration, authorization: @escaping Authorization) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        self.authorization = authorization
    }

    deinit { session.invalidateAndCancel() }

    public func pullRequest(_ reference: DSHGitHubPullRequestReference) async throws -> DSHGitHubPullRequest {
        let (data, _) = try await get(reference, page: nil)
        let request = try Self.decode(DSHGitHubPullRequest.self, data: data)
        guard request.number == reference.number else { throw DSHGitHubPullRequestError.invalidResponse }
        return request
    }

    public func files(
        _ reference: DSHGitHubPullRequestReference, page: Int = 1
    ) async throws -> DSHGitHubPullRequestFilesPage {
        guard (1...30).contains(page) else { throw DSHGitHubPullRequestError.invalidPage }
        let (data, response) = try await get(reference, page: page)
        let files = try Self.decode([DSHGitHubPullRequestFile].self, data: data)
        // Use only the relation indicator and construct the next URL from the original PR reference.
        let hasNext = response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") == true
        return DSHGitHubPullRequestFilesPage(
            files: files, nextPage: hasNext && page < 30 ? page + 1 : nil,
            serviceLimitReached: page == 30 && (hasNext || files.count == 100)
        )
    }

    private func get(
        _ reference: DSHGitHubPullRequestReference, page: Int?
    ) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(reference.owner)/\(reference.repository)/pulls/\(reference.number)"
        if let page {
            components.path += "/files"
            components.queryItems = [.init(name: "per_page", value: "100"), .init(name: "page", value: String(page))]
        }
        guard let url = components.url else { throw DSHGitHubPullRequestError.invalidLink }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(try await authorization(url), forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw DSHGitHubPullRequestError.invalidResponse }
        guard response.statusCode == 200 else { throw DSHGitHubPullRequestError.httpStatus(response.statusCode) }
        let limit = 8 * 1024 * 1024
        guard response.expectedContentLength <= limit else { throw DSHGitHubPullRequestError.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            if data.count == limit { throw DSHGitHubPullRequestError.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    private static func decode<T: Decodable>(_ type: T.Type, data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
