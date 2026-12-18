import Foundation

struct DSHTelegramHTTP: Sendable {
    struct Update: Decodable {
        let update_id: Int64
        let message: Message?
    }

    struct Message: Decodable {
        struct Chat: Decodable {
            let id: Int64
            let type: String
        }
        struct User: Decodable {
            let id: Int64
            let is_bot: Bool
        }
        let message_id: Int64
        let message_thread_id: Int64?
        let chat: Chat
        let from: User?
        let text: String?
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let ok: Bool
        let result: Value?
        let error_code: Int?
    }

    private struct Poll: Encodable {
        let offset: Int64?
        let limit: Int
        let timeout: Int
        let allowed_updates = ["message"]
    }

    private struct Send: Encodable {
        struct Reply: Encodable {
            let message_id: Int64
            let allow_sending_without_reply = false
        }
        struct LinkPreview: Encodable { let is_disabled = true }
        let chat_id: Int64
        let message_thread_id: Int64?
        let text: String
        let reply_parameters: Reply
        let link_preview_options = LinkPreview()
    }

    let botID: Int64
    private let token: String
    private let endpoint: URL
    private let session: URLSession

    init(token: String, fixtureEndpoint: URL?) throws {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int64(parts[0]), id > 0, DSHTelegramBot.validChatID(id), (16...128).contains(parts[1].utf8.count),
              parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                  $0 == 45 || $0 == 95 }) else { throw DSHTelegramBot.Failure.invalidConfiguration }
        if let fixtureEndpoint {
            guard let parts = URLComponents(url: fixtureEndpoint, resolvingAgainstBaseURL: false), parts.scheme == "http",
                  parts.host == "127.0.0.1", parts.port != nil, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil, parts.path.isEmpty else {
                throw DSHTelegramBot.Failure.invalidConfiguration
            }
            endpoint = fixtureEndpoint
        } else {
            endpoint = URL(string: "https://api.telegram.org")!
        }
        botID = id
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 45
        session = URLSession(configuration: configuration, delegate: Delegate(), delegateQueue: nil)
    }

    func poll(offset: Int64?, timeout: Int) async throws -> [Update] {
        try await request("getUpdates", payload: Poll(offset: offset, limit: 16, timeout: timeout), timeout: Double(timeout + 10))
    }

    func send(_ text: String, to message: DSHTelegramBot.Incoming) async throws -> Int64 {
        let result: Message = try await request("sendMessage", payload: Send(chat_id: message.chatID,
            message_thread_id: message.threadID, text: text, reply_parameters: .init(message_id: message.messageID)), timeout: 15)
        guard result.chat.id == message.chatID, result.message_id > 0 else { throw DSHTelegramBot.Failure.invalidResponse }
        return result.message_id
    }

    private func request<Input: Encodable, Output: Decodable>(_ method: String, payload: Input, timeout: TimeInterval) async throws -> Output {
        let url = endpoint.appendingPathComponent("bot" + token).appendingPathComponent(method)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw DSHTelegramBot.Failure.invalidResponse }
            guard (200...299).contains(http.statusCode) else { throw DSHTelegramBot.Failure.rejected(http.statusCode) }
            let limit = 256 * 1024
            guard response.expectedContentLength <= limit else { throw DSHTelegramBot.Failure.responseLimit }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw DSHTelegramBot.Failure.responseLimit }
                data.append(byte)
            }
            guard let envelope = try? JSONDecoder().decode(Envelope<Output>.self, from: data) else {
                throw DSHTelegramBot.Failure.invalidResponse
            }
            guard envelope.ok else { throw DSHTelegramBot.Failure.rejected(envelope.error_code ?? http.statusCode) }
            guard let result = envelope.result else { throw DSHTelegramBot.Failure.invalidResponse }
            return result
        } catch let error as DSHTelegramBot.Failure {
            throw error
        } catch {
            try Task.checkCancellation()
            // URLSession errors may contain the request URL, which includes the token.
            throw DSHTelegramBot.Failure.network
        }
    }

    private final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
