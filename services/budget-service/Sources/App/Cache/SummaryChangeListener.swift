import Foundation
import Logging
import PostgresNIO
import ServiceLifecycle

/// Keeps this instance's `SummaryCache` in step with writes made through other instances: the triggers of migration 003
/// `NOTIFY` every change, and this service `LISTEN`s on one connection of the pool for as long as the server runs.
/// While the database is unreachable the entries stay and are served; notifications sent meanwhile are lost,
/// so the whole cache is cleared once it listens again.
/// ponytail: a read on another instance in the milliseconds before the notification arrives still sees the old summary;
/// a shared cache or a version check per read if that ever matters.
struct SummaryChangeListener: Service {
    static let channel = "summary_changed"

    private struct Change: Decodable {
        let userId: UUID
        let writer: String
    }

    let client: PostgresClient
    let cache: SummaryCache
    /// The `application_name` of this process's connections: its own writes have invalidated their entries already,
    /// and a late echo would drop an entry stored since.
    let applicationName: String
    let logger: Logger
    var retryDelay = Duration.seconds(1)
    var pingInterval = Duration.seconds(10)

    func run() async throws {
        await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                do {
                    try await listen()
                } catch {
                    if !Task.isCancelled {
                        logger.warning("summary change listener disconnected", metadata: ["reason": "\(String(reflecting: error))"])
                    }
                }
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    /// Returns or throws when the connection is lost.
    private func listen() async throws {
        try await client.withConnection { connection in
            try await connection.listen(on: Self.channel) { notifications in
                await cache.removeAll()
                logger.info("listening for summary changes")
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await notification in notifications {
                            await apply(notification.payload)
                        }
                    }
                    group.addTask { try await ping(connection) }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            }
        }
    }

    /// A connection that only waits would never notice that the server silently went away; the pool does not check leased ones.
    private func ping(_ connection: PostgresConnection) async throws {
        struct PingTimedOut: Error {}

        while true {
            try await Task.sleep(for: pingInterval)
            do {
                try await withTimeout(.seconds(5), throwing: PingTimedOut()) { [logger] in
                    _ = try await connection.query("SELECT 1", logger: logger)
                }
            } catch {
                // Closed here, so the pool does not hand the dead connection out again.
                try? await connection.close()
                throw error
            }
        }
    }

    private func apply(_ payload: String) async {
        guard let change = try? JSONDecoder().decode(Change.self, from: Data(payload.utf8)) else {
            logger.warning("unreadable summary change notification", metadata: ["payload": "\(payload)"])
            return await cache.removeAll()
        }
        guard change.writer != applicationName else { return }
        await cache.invalidate(userID: change.userId, reason: "changed by another instance")
    }
}
