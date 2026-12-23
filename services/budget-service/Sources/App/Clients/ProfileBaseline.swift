import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The user's monthly money before subscriptions, debts and goals, as Profile Service reports it.
struct Baseline: Codable, Equatable, Sendable {
    /// Regular sources only.
    let incomeGuaranteed: Decimal
    /// Regular and irregular sources together.
    let incomeExpected: Decimal
    let essentialExpenses: Decimal
}

/// Reads the baseline of the user who owns `token`; throws when Profile Service cannot tell.
typealias BaselineLoader = @Sendable (_ token: String) async throws -> Baseline

struct ProfileServiceError: Error, CustomStringConvertible {
    let description: String
}

enum ProfileService {
    static let defaultTimeout = Duration.seconds(2)

    /// Calls `GET /api/v1/users/me/baseline` with the caller's own token, so there is no service secret
    /// and nobody can read another user's money.
    static func baselineLoader(baseURL: URL, timeout: Duration = defaultTimeout) -> BaselineLoader {
        let url = baseURL.appendingPathComponent("api/v1/users/me/baseline")
        let configuration = URLSessionConfiguration.ephemeral
        // ponytail: Linux ignores this and libcurl honours `http_proxy`; set `no_proxy` there if a proxy is configured.
        configuration.connectionProxyDictionary = [:]
        // One user's answer must never be served to another from a URL cache.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = TimeInterval(timeout.components.seconds) + 1
        let session = URLSession(configuration: configuration)

        return { token in
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let requestID = RequestLogContext.requestID {
                request.setValue(requestID, forHTTPHeaderField: "X-Request-ID")
            }
            // `withTimeout` bounds the whole call; URLSession's own timeout only restarts with every byte.
            return try await withTimeout(timeout, throwing: ProfileServiceError(description: "no answer within \(timeout)")) { [request] in
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { throw ProfileServiceError(description: "answered HTTP \(status)") }
                return try JSONDecoder().decode(Baseline.self, from: data)
            }
        }
    }
}
