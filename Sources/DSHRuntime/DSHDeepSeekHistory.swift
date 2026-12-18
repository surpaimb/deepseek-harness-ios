import Foundation

public struct DSHDeepSeekHistoryBranchSelection: Codable, Hashable, Sendable {
    public let conversationID: String
    public let endMessageID: Int

    public init(conversationID: String, endMessageID: Int) {
        self.conversationID = conversationID
        self.endMessageID = endMessageID
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversationId"
        case endMessageID = "endMessageId"
    }
}

public struct DSHDeepSeekHistoryBranchPreview: Decodable, Sendable {
    public struct Conversation: Decodable, Identifiable, Sendable {
        public let conversationID: String
        public let title: String
        public let currentMessageID: Int
        public let branches: [Branch]
        public var id: String { conversationID }

        private enum CodingKeys: String, CodingKey {
            case conversationID = "conversationId"
            case currentMessageID = "currentMessageId"
            case title, branches
        }
    }

    public struct Branch: Decodable, Identifiable, Sendable {
        public let endMessageID: Int
        public let updatedAt: Int64
        public let excerpt: String
        public var id: Int { endMessageID }

        private enum CodingKeys: String, CodingKey {
            case endMessageID = "endMessageId"
            case updatedAt, excerpt
        }
    }

    public let sourceDigest: String
    public let conversations: [Conversation]
}

public struct DSHDeepSeekHistoryImportResult: Decodable, Sendable, Equatable {
    public enum Format: String, Decodable, Sendable {
        case v3
        case legacy
    }

    public struct Session: Decodable, Sendable, Equatable {
        public enum Status: String, Decodable, Sendable {
            case imported
            case alreadyImported
        }

        public let sessionID: String
        public let title: String
        public let fileReferences: Int
        public let storedImages: Int
        public let omittedFragments: Int
        public let status: Status
        public let branch: DSHDeepSeekHistoryBranchSelection?

        private enum CodingKeys: String, CodingKey {
            case sessionID = "sessionId"
            case title, fileReferences, storedImages, omittedFragments, status, branch
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            sessionID = try values.decode(String.self, forKey: .sessionID)
            title = try values.decode(String.self, forKey: .title)
            fileReferences = try values.decode(Int.self, forKey: .fileReferences)
            storedImages = try values.decodeIfPresent(Int.self, forKey: .storedImages) ?? 0
            omittedFragments = try values.decode(Int.self, forKey: .omittedFragments)
            status = try values.decode(Status.self, forKey: .status)
            branch = try values.decodeIfPresent(DSHDeepSeekHistoryBranchSelection.self, forKey: .branch)
        }
    }

    public let format: Format
    public let sessions: [Session]
}

public enum DSHDeepSeekHistoryImportError: Error, LocalizedError, Sendable {
    case emptyExport
    case exportTooLarge

    public var errorDescription: String? {
        switch self {
        case .emptyExport: return "Select a DeepSeek history export."
        case .exportTooLarge: return "The DeepSeek history export exceeds 10 MiB."
        }
    }
}
