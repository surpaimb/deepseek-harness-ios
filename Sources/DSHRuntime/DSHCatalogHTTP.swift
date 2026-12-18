import Foundation

/// Bounded, credential-free HTTP for host-configured signed catalogs.
public struct DSHCatalogHTTP: Sendable {
    public enum Failure: Error { case invalidResponse, tooLarge }

    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    public func invalidate() { session.invalidateAndCancel() }

    public func read(_ url: URL, maximumBytes: Int) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (body, response) = try await session.bytes(for: request)
        defer { body.task.cancel() }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == url else { throw Failure.invalidResponse }
        guard response.expectedContentLength <= maximumBytes else { throw Failure.tooLarge }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in body {
            guard data.count < maximumBytes else { throw Failure.tooLarge }
            data.append(byte)
        }
        return data
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
