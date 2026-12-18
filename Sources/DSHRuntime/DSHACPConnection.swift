import Foundation

/// A single authenticated connection to official DSH's ACP server.
///
/// Submit JSON-RPC messages with `send` and receive responses, notifications,
/// and server requests in `frames`. The caller owns request IDs and permissions.
public final class DSHACPConnection: Sendable {
    public let frames: AsyncThrowingStream<DSHValue, Error>
    private let write: @Sendable (DSHValue) async throws -> Void
    private let reader: Task<Void, Never>

    init(
        frames: AsyncThrowingStream<DSHValue, Error>,
        reader: Task<Void, Never>,
        write: @escaping @Sendable (DSHValue) async throws -> Void
    ) {
        self.frames = frames
        self.reader = reader
        self.write = write
    }

    deinit { reader.cancel() }

    public func send(_ frame: DSHValue) async throws {
        try await write(frame)
    }

    public func close() {
        reader.cancel()
    }
}
