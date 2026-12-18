import Foundation
import XCTest
@testable import DSHRuntime

final class DSHGitHubPullRequestTests: XCTestCase {
    func testPublicLinkOnlyAcceptsGitHubPRs() throws {
        let reference = try DSHGitHubPullRequestReference(link: XCTUnwrap(URL(string: "https://github.com/acme/mobile/pull/17/files#diff")))
        XCTAssertEqual(reference.owner, "acme")
        XCTAssertEqual(reference.repository, "mobile")
        XCTAssertEqual(reference.number, 17)
        for badLink in [
            "http://github.com/acme/mobile/pull/17", "https://github.com.evil.invalid/acme/mobile/pull/17",
            "https://host@github.com/acme/mobile/pull/17", "https://github.com/acme%2Frepo/mobile/pull/17",
            "https://github.com/acme/../pull/17", "https://github.com/acme/mobile/issue/17"
        ] {
            XCTAssertThrowsError(try DSHGitHubPullRequestReference(link: XCTUnwrap(URL(string: badLink))))
        }
    }

    func testReadsMetadataAndPagesWithoutFollowingServerLinks() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubFixture.self]
        let client = DSHGitHubPullRequestClient(configuration: configuration) { url in
            XCTAssertEqual(url.host, "api.github.com")
            return "Bearer fixture-read-grant"
        }
        let link = try XCTUnwrap(URL(string: "https://github.com/acme/mobile/pull/17"))
        let reference = try DSHGitHubPullRequestReference(link: link)
        let summary = try await client.pullRequest(reference)
        XCTAssertEqual(summary.title, "Workspace file updates")
        XCTAssertEqual(summary.head.sha, "head-commit")
        XCTAssertEqual(summary.changedFiles, 2)
        let first = try await client.files(reference)
        XCTAssertEqual(first.files.first?.previousFilename, "before.txt")
        XCTAssertEqual(first.files.first?.patch, "+after")
        let second = try await client.files(reference, page: XCTUnwrap(first.nextPage))
        XCTAssertEqual(second.files.first?.filename, "asset.png")
        XCTAssertNil(second.files.first?.patch)
        XCTAssertNil(second.nextPage)
    }
}

private final class GitHubFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "api.github.com",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-read-grant",
              request.httpMethod == "GET" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let data: String
        var headers = ["Content-Type": "application/json"]
        switch (url.path, url.query) {
        case ("/repos/acme/mobile/pulls/17", nil):
            data = """
            {"number":17,"title":"Workspace file updates","state":"open","draft":false,"merged":false,
             "changed_files":2,"base":{"ref":"main","sha":"base-commit"},"head":{"ref":"review","sha":"head-commit"}}
            """
        case ("/repos/acme/mobile/pulls/17/files", "per_page=100&page=1"):
            headers["Link"] = "<https://untrusted.invalid/?page=2>; rel=\"next\""
            data = """
            [{"filename":"after.txt","previous_filename":"before.txt","status":"renamed","additions":1,"deletions":0,"patch":"+after"}]
            """
        case ("/repos/acme/mobile/pulls/17/files", "per_page=100&page=2"):
            data = """
            [{"filename":"asset.png","status":"added","additions":0,"deletions":0}]
            """
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
