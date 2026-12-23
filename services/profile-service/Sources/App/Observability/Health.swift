import Logging
import SQLKit
import Vapor

/// Asks the database a trivial question; throws when it cannot answer.
typealias DatabaseProbe = @Sendable () async throws -> Void

/// `GET /`: names the service without touching the database, so a client can tell it reached the right process.
struct ServiceInfo: Content {
    let service: String
    let health: String
    let version: String
}

/// `GET /health`: `200` with `"database": "up"`, or `503` with `"status": "degraded"` and `"database": "down"`.
struct HealthResponse: Content {
    struct Checks: Content, Equatable {
        let database: String
    }

    static let defaultDatabaseTimeout = Duration.seconds(2)

    let status: String
    let service: String
    let checks: Checks

    /// Runs the probe with a hard time limit. The body never contains the failure reason, which is only logged:
    /// the endpoint is public.
    static func check(
        service: String,
        probe: @escaping DatabaseProbe,
        timeout: Duration,
        logger: Logger
    ) async -> (isUp: Bool, body: HealthResponse) {
        struct DatabaseTimedOut: Error, CustomStringConvertible {
            let description = "no answer within the time limit"
        }

        let isUp: Bool
        do {
            try await withTimeout(timeout, throwing: DatabaseTimedOut()) { try await probe() }
            isUp = true
        } catch {
            logger.warning("health check: database is down", metadata: ["reason": "\(String(reflecting: error))"])
            isUp = false
        }
        return (isUp, HealthResponse(status: isUp ? "ok" : "degraded", service: service, checks: Checks(database: isUp ? "up" : "down")))
    }

    /// `SELECT 1` through the application's connection pool.
    static func databaseProbe(for app: Application) -> DatabaseProbe {
        { [app] in
            guard let sql = app.db as? any SQLDatabase else { throw Abort(.internalServerError, reason: "the database is not SQL") }
            try await sql.raw("SELECT 1").run()
        }
    }
}
