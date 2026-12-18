import AuthenticationServices
import Foundation

/// Presents a system authorization session using the host's presentation anchor.
@MainActor
public final class DSHOAuthWebAuthentication {
    private struct Browser {
        let id: UUID
        let presentation: ASWebAuthenticationPresentationContextProviding
        let session: ASWebAuthenticationSession
        let continuation: CheckedContinuation<URL, Error>
    }

    private var browser: Browser?

    public init() {}

    @discardableResult
    public func authorize(
        _ connector: DSHOAuthConnector,
        presentation: ASWebAuthenticationPresentationContextProviding,
        prefersEphemeralSession: Bool = true
    ) async throws -> DSHOAuthGrant {
        guard browser == nil else { throw DSHOAuthError.authorizationInProgress }
        let authorization = try await connector.beginAuthorization()
        do {
            let redirect = connector.configuration.redirectURI
            let callback = try await withTaskCancellationHandler {
                try await open(authorization, redirect: redirect, presentation: presentation, ephemeral: prefersEphemeralSession)
            } onCancel: {
                Task { @MainActor in self.cancel(authorization.id) }
            }
            try Task.checkCancellation()
            return try await connector.completeAuthorization(authorization.id, callback: callback)
        } catch {
            await connector.cancelAuthorization(authorization.id)
            throw error
        }
    }

    public func cancel() {
        if let browser { cancel(browser.id) }
    }

    private func open(
        _ authorization: DSHOAuthAuthorization, redirect: URL,
        presentation: ASWebAuthenticationPresentationContextProviding, ephemeral: Bool
    ) async throws -> URL {
        try Task.checkCancellation()
        guard browser == nil, let scheme = redirect.scheme else { throw DSHOAuthError.browserUnavailable }
        if scheme == "https" {
            guard #available(iOS 17.4, macOS 14.4, *) else { throw DSHOAuthError.browserUnavailable }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let completion: @Sendable (URL?, Error?) -> Void = { [weak self] url, error in
                let result: Result<URL, Error>
                if let url, error == nil {
                    result = .success(url)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    result = .failure(CancellationError())
                } else {
                    result = .failure(DSHOAuthError.browserUnavailable)
                }
                Task { @MainActor in self?.finish(authorization.id, with: result) }
            }

            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, macOS 14.4, *) {
                let callback: ASWebAuthenticationSession.Callback
                if scheme == "https", let host = redirect.host {
                    callback = .https(host: host, path: redirect.path)
                } else {
                    callback = .customScheme(scheme)
                }
                session = ASWebAuthenticationSession(url: authorization.url, callback: callback, completionHandler: completion)
            } else {
                session = ASWebAuthenticationSession(url: authorization.url, callbackURLScheme: scheme, completionHandler: completion)
            }
            session.presentationContextProvider = presentation
            session.prefersEphemeralWebBrowserSession = ephemeral
            browser = Browser(id: authorization.id, presentation: presentation, session: session, continuation: continuation)
            if !session.start() { finish(authorization.id, with: .failure(DSHOAuthError.browserUnavailable)) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let current = browser, current.id == id else { return }
        finish(id, with: .failure(CancellationError()))
        current.session.cancel()
    }

    private func finish(_ id: UUID, with result: Result<URL, Error>) {
        guard let current = browser, current.id == id else { return }
        browser = nil
        current.continuation.resume(with: result)
    }
}
