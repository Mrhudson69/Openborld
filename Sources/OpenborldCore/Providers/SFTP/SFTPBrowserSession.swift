#if os(macOS) || os(Linux)
import Foundation

/// Owns one authenticated session for read-only browsing. SFTPClient serializes
/// the libssh2 calls, including concurrent requests sharing a cold connection.
actor SFTPBrowserSession {
    private struct Session {
        let id = UUID()
        let opening: Task<SFTPClient, Error>
    }

    private var session: Session?
    private var idleExpiration: Task<Void, Never>?
    private var activeRequests = 0

    deinit { idleExpiration?.cancel() }

    func read<T: Sendable>(
        connect: @escaping @Sendable () async throws -> SFTPClient,
        operation: @Sendable (SFTPClient) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        idleExpiration?.cancel()
        idleExpiration = nil
        activeRequests += 1
        defer { finishRequest() }

        let initial = reuseOrOpen(connect)
        let client = try await resolve(initial)
        do {
            return try await run(operation, on: client, session: initial)
        } catch StorageError.network {
            // Only read-only operations go through here. An interrupted
            // listing or stat can safely be retried on a fresh connection.
            try Task.checkCancellation()
            let replacement = reuseOrOpen(connect)
            let client = try await resolve(replacement)
            return try await run(operation, on: client, session: replacement)
        }
    }

    private func reuseOrOpen(_ connect: @escaping @Sendable () async throws -> SFTPClient) -> Session {
        if let session { return session }
        let session = Session(opening: Task { try await connect() })
        self.session = session
        return session
    }

    private func resolve(_ session: Session) async throws -> SFTPClient {
        do {
            return try await session.opening.value
        } catch {
            discard(session)
            throw error
        }
    }

    private func run<T: Sendable>(
        _ operation: @Sendable (SFTPClient) async throws -> T, on client: SFTPClient, session: Session
    ) async throws -> T {
        try Task.checkCancellation()
        do {
            let result = try await operation(client)
            try Task.checkCancellation()
            return result
        } catch let error as StorageError {
            if case .network = error { discard(session) }
            throw error
        }
    }

    private func discard(_ session: Session) {
        if self.session?.id == session.id { self.session = nil }
    }

    private func finishRequest() {
        activeRequests -= 1
        guard activeRequests == 0, session != nil else { return }
        idleExpiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            await self?.expireIfIdle()
        }
    }

    private func expireIfIdle() {
        guard !Task.isCancelled, activeRequests == 0 else { return }
        session = nil
        idleExpiration = nil
    }
}
#endif
