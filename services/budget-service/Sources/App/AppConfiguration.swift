import Foundation
import PostgresNIO

struct AppConfiguration: Sendable {
    /// HS256 needs a key at least as long as its 32-byte digest.
    static let minimumJWTSecretLength = 32

    /// The address the HTTP server binds to: `HOST`, loopback by default (there is no TLS and `/metrics` needs no token).
    var hostname: String
    var port: Int
    var jwtSecret: String
    var database: PostgresClient.Configuration
    /// How long `GET /api/v1/summary` may be served from the cache; zero turns the cache off.
    var summaryCacheTTL: TimeInterval = SummaryCache.defaultTTL
    /// Where the income and the essential expenses come from: `PROFILE_SERVICE_URL`.
    var profileServiceURL = AppConfiguration.defaultProfileServiceURL
    /// The release this process runs, `SERVICE_VERSION`; `GET /` reports it, so that an update is visible.
    var serviceVersion = AppConfiguration.defaultServiceVersion

    static let defaultServiceVersion = "dev"

    static let defaultProfileServiceURL = URL(string: "http://localhost:8081")!

    struct InvalidConfiguration: Error, CustomStringConvertible {
        let description: String
    }

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> AppConfiguration {
        let configuration = AppConfiguration(
            hostname: environment["HOST"].flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1",
            port: environment["PORT"].flatMap(Int.init) ?? 8082,
            jwtSecret: environment["JWT_SECRET"] ?? "",
            database: try .fromEnvironment(environment),
            summaryCacheTTL: try summaryCacheTTL(environment["SUMMARY_CACHE_TTL_SECONDS"]),
            profileServiceURL: try profileServiceURL(environment["PROFILE_SERVICE_URL"]),
            serviceVersion: environment["SERVICE_VERSION"].flatMap { $0.isEmpty ? nil : $0 } ?? defaultServiceVersion
        )
        guard !configuration.jwtSecret.isEmpty else {
            throw InvalidConfiguration(
                description: "JWT_SECRET is required: the HS256 key shared with Profile Service, at least \(minimumJWTSecretLength) bytes")
        }
        guard configuration.jwtSecret.utf8.count >= minimumJWTSecretLength else {
            throw InvalidConfiguration(description: "JWT_SECRET must be at least \(minimumJWTSecretLength) bytes long")
        }
        return configuration
    }

    private static func profileServiceURL(_ raw: String?) throws -> URL {
        guard let raw, !raw.isEmpty else { return defaultProfileServiceURL }
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme), url.host?.isEmpty == false else {
            throw InvalidConfiguration(description: "PROFILE_SERVICE_URL must be an http or https URL with a host, got \(raw)")
        }
        return url
    }

    /// A day is far beyond any useful TTL; the bound also keeps the value safely convertible and addable to a date.
    static let maximumSummaryCacheTTL = 86_400

    /// `SUMMARY_CACHE_TTL_SECONDS`: a whole number of seconds, `0` to disable, at most a day; default 60.
    private static func summaryCacheTTL(_ raw: String?) throws -> TimeInterval {
        guard let raw, !raw.isEmpty else { return SummaryCache.defaultTTL }
        guard let seconds = Int(raw), (0...maximumSummaryCacheTTL).contains(seconds) else {
            throw InvalidConfiguration(description: "SUMMARY_CACHE_TTL_SECONDS must be a whole number from 0 to \(maximumSummaryCacheTTL), got \(raw)")
        }
        return TimeInterval(seconds)
    }
}
