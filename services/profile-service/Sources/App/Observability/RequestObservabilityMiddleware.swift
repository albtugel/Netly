import Foundation
import Logging
import Vapor

/// Outermost middleware. Gives every request an id (the client's `X-Request-ID` when it is sane, else a fresh one),
/// echoes it in the response, writes one `request completed` log line and records the request in the metrics.
struct RequestObservabilityMiddleware: AsyncMiddleware {
    static let requestIDHeader = "X-Request-ID"

    let metrics: MetricsRegistry

    /// A client-supplied id is used only when it is 1 to 64 printable ASCII characters, so it is safe to log and echo.
    static func acceptableRequestID(_ raw: String?) -> String? {
        guard let raw, (1...64).contains(raw.utf8.count), raw.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return raw
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        // Vapor itself adopts any `X-Request-Id`; this keeps the sane ones and replaces the rest.
        let requestID = Self.acceptableRequestID(request.headers.first(name: Self.requestIDHeader)) ?? UUID().uuidString
        request.logger[metadataKey: "request-id"] = .string(requestID)

        let start = ContinuousClock.now
        do {
            let response = try await RequestLogContext.$requestID.withValue(requestID) { try await next.respond(to: request) }
            response.headers.replaceOrAdd(name: Self.requestIDHeader, value: requestID)
            finish(request, status: response.status, since: start)
            return response
        } catch {
            // APIErrorMiddleware turns every error into a response, so this is only a safety net.
            finish(request, status: (error as? any AbortError)?.status ?? .internalServerError, since: start)
            throw error
        }
    }

    private func finish(_ request: Request, status: HTTPResponseStatus, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        // The route template, not the raw path, so ids in the path do not create a series each.
        let route = request.route.map { "/" + $0.path.map(\.description).joined(separator: "/") } ?? "unmatched"
        metrics.recordRequest(method: request.method.rawValue, route: route, status: Int(status.code), seconds: seconds)
        request.logger.log(
            level: status.code >= 500 ? .error : .info,
            "request completed",
            metadata: [
                "method": "\(request.method.rawValue)",
                "path": "\(route)",
                "status": "\(status.code)",
                "durationMs": "\(String(format: "%.3f", seconds * 1000))",
            ]
        )
    }
}
