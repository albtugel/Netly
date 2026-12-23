import Foundation
import HTTPTypes
import Hummingbird
import Logging

/// Outermost middleware. Gives every request an id (the client's `X-Request-ID` when it is sane, else the framework's),
/// echoes it in the response, writes one `request completed` log line and records the request in the metrics.
struct RequestObservabilityMiddleware<Context: RequestContext>: RouterMiddleware {
    static var requestIDHeader: HTTPField.Name { HTTPField.Name("X-Request-ID")! }

    let metrics: MetricsRegistry

    /// A client-supplied id is used only when it is 1 to 64 printable ASCII characters, so it is safe to log and echo.
    static func acceptableRequestID(_ raw: String?) -> String? {
        guard let raw, (1...64).contains(raw.utf8.count), raw.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return raw
    }

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        var context = context
        let requestID = Self.acceptableRequestID(request.headers[Self.requestIDHeader]) ?? context.id
        context.logger[metadataKey: "hb.request.id"] = .string(requestID)

        let start = ContinuousClock.now
        do {
            var response = try await RequestLogContext.$requestID.withValue(requestID) { try await next(request, context) }
            response.headers[Self.requestIDHeader] = requestID
            finish(request, context, status: response.status, since: start)
            return response
        } catch {
            // APIErrorMiddleware turns every error into a response, so this is only a safety net.
            finish(request, context, status: (error as? any HTTPResponseError)?.status ?? .internalServerError, since: start)
            throw error
        }
    }

    private func finish(_ request: Request, _ context: Context, status: HTTPResponse.Status, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        // The route template, not the raw path, so record ids do not create a series each.
        let route = context.endpointPath.flatMap { $0 == "NotFound" ? nil : $0 } ?? "unmatched"
        metrics.recordRequest(method: request.method.rawValue, route: route, status: Int(status.code), seconds: seconds)
        // The gateway probes every replica twice a second; only these two routes, so the header hides nothing else.
        let isProbe = ["/", "/health"].contains(route) && request.headers[.userAgent] == "netly-gateway-probe"
        context.logger.log(
            level: isProbe ? .debug : status.code >= 500 ? .error : .info,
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
