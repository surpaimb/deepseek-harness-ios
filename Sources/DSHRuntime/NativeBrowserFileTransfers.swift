#if os(iOS)
import Foundation

/// A visible download link captured from a loaded page. HTTP addresses stay inside the host.
public struct NativeBrowserDownloadLink: Encodable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let filename: String
    let address: URL

    private enum CodingKeys: String, CodingKey { case id, title, filename }
}

public struct NativeBrowserDownloadPreview: Equatable, Sendable {
    public let pageURL: URL
    public let resourceURL: URL
    public let title: String
    public let filename: String
    public let authentication: NativeBrowserDownloadAuthentication
}

public enum NativeBrowserDownloadAuthentication: Equatable, Sendable {
    /// A standalone HTTP request without browser cookies or account credentials.
    case independent
    /// Use the opened web view's nonpersistent session for the approved same-origin resource.
    case browserSession
}

public struct NativeBrowserDownloadedFile: Encodable, Equatable, Sendable {
    public let path: String
    public let byteCount: Int
}

enum NativeBrowserFileTransfer {
    static let byteLimit = 16 * 1024 * 1024

    static func filename(_ proposed: String, fallback: String) -> String {
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), trimmed.utf8.count <= 128,
              trimmed.unicodeScalars.allSatisfy({ scalar in
                  scalar != "/" && scalar != "\\" && scalar != ":" &&
                      !CharacterSet.controlCharacters.contains(scalar) &&
                      !CharacterSet.illegalCharacters.contains(scalar)
              }) else { return fallback }
        return trimmed
    }

    static func download(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: DownloadDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
            throw NativeBrowserError.fileTransferFailed
        }
        guard http.expectedContentLength <= byteLimit else { throw NativeBrowserError.fileTransferTooLarge }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in stream {
            guard data.count < byteLimit else { throw NativeBrowserError.fileTransferTooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private final class DownloadDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let method = challenge.protectionSpace.authenticationMethod
            completionHandler(method == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }
    }
}
#endif
