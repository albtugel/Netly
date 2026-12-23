import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import ServiceLifecycle

let serviceName = "netly-gateway"

/// Forwards every request to one replica, except `GET /gateway/status`, which it answers itself.
/// Run as a service, it rereads the upstreams file and probes the replicas every 500 ms.
struct Gateway: HTTPResponder, Service {
    typealias Context = BasicRequestContext

    let pool: UpstreamPool
    let upstreamsFile: String
    let client: HTTPClient
    let version: String
    var upstreamTimeout = TimeAmount.seconds(30)
    var logger = Logger(label: serviceName)

    /// Budget Service logs requests with this User-Agent at debug level: four lines a second per replica would bury the rest.
    static let probeUserAgent = "netly-gateway-probe"
    static let maximumRequestBody = 2 * 1024 * 1024
    static let maximumResponseBody = 16 * 1024 * 1024
    /// Headers that describe one connection, not the message (RFC 9110), and those the next hop sets itself.
    static let droppedHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer",
        "transfer-encoding", "upgrade", "content-length", "date",
    ]

    func run() async throws {
        try? await cancelWhenGracefulShutdown {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                await refresh()
            }
        }
    }

    /// Rereads the file (an unreadable file keeps the previous list), then probes all replicas at once.
    func refresh() async {
        if let text = try? String(contentsOfFile: upstreamsFile, encoding: .utf8) {
            await pool.setPorts(text.split(whereSeparator: \.isWhitespace).compactMap { Int($0) })
        }
        await withTaskGroup(of: Void.self) { group in
            for upstream in await pool.upstreams {
                group.addTask {
                    async let ready = answers(upstream.port, "/health")
                    async let alive = answers(upstream.port, "/")
                    await pool.setHealth(port: upstream.port, ready: ready, alive: alive)
                }
            }
        }
    }

    private func answers(_ port: Int, _ path: String) async -> Bool {
        do {
            var request = HTTPClientRequest(url: "http://127.0.0.1:\(port)\(path)")
            request.headers.add(name: "User-Agent", value: Self.probeUserAgent)
            let response = try await client.execute(request, timeout: .seconds(1))
            _ = try await response.body.collect(upTo: Self.maximumResponseBody)
            return response.status == .ok
        } catch {
            return false
        }
    }

    func respond(to request: Request, context: Context) async throws -> Response {
        let start = ContinuousClock.now
        let clientID = request.headers[.init("X-Request-ID")!]
        // Same rule as in the services: 1 to 64 printable ASCII characters, so it is safe to log and echo.
        let isSane = clientID.map { (1...64).contains($0.utf8.count) && $0.utf8.allSatisfy { (0x20...0x7E).contains($0) } } ?? false
        let requestID = isSane ? clientID! : UUID().uuidString.lowercased()

        var response: Response
        var upstream: Int?
        if request.head.path == "/gateway/status" {
            struct Status: Encodable {
                let service: String
                let version: String
                let upstreams: [Upstream]
            }
            response = json(.ok, Status(service: serviceName, version: version, upstreams: await pool.upstreams))
        } else {
            (response, upstream) = try await forward(request, requestID: requestID)
        }
        response.headers[.init("X-Request-ID")!] = requestID

        // `/gateway/status` is polled by stack.sh, so it is logged at debug level only.
        logger.log(
            level: response.status.code >= 500 ? .error : request.head.path == "/gateway/status" ? .debug : .info,
            "request completed",
            metadata: [
                "hb.request.id": "\(requestID)", "method": "\(request.method.rawValue)", "status": "\(response.status.code)",
                "upstream": "\(upstream.map(String.init) ?? "none")", "duration": "\(start.duration(to: .now))",
            ])
        return response
    }

    /// Sends the request to one replica and, when that is safe, once more to another one.
    private func forward(_ request: Request, requestID: String) async throws -> (Response, Int?) {
        // The path is appended to "http://127.0.0.1:<port>": one like `*@example.com/` would name another host.
        guard request.head.path?.hasPrefix("/") == true else {
            return (failure(.badRequest, "http_error", "The request path must start with /"), nil)
        }

        var body: ByteBuffer
        do {
            var incoming = request
            body = try await incoming.collectBody(upTo: Self.maximumRequestBody)
        } catch {
            return (failure(.contentTooLarge, "http_error", "Request body is larger than 2 MB"), nil)
        }

        var headers = HTTPHeaders()
        let dropped = Self.dropped(connection: request.headers[.connection])
        for field in request.headers where !dropped.contains(field.name.canonicalName) {
            headers.add(name: field.name.rawName, value: field.value)
        }
        headers.replaceOrAdd(name: "X-Request-ID", value: requestID)

        var failed: Int?
        for attempt in 1...2 {
            guard let port = await pool.acquire(excluding: failed) else { break }
            var outgoing = HTTPClientRequest(url: "http://127.0.0.1:\(port)\(request.head.path ?? "/")")
            outgoing.method = HTTPMethod(rawValue: request.method.rawValue)
            outgoing.headers = headers
            if body.readableBytes > 0 { outgoing.body = .bytes(body) }
            do {
                let response = try await send(outgoing, port: port, isHead: request.method == .head)
                await pool.release(port)
                return (response, port)
            } catch {
                await pool.release(port)
                logger.warning(
                    "upstream failed",
                    metadata: ["hb.request.id": "\(requestID)", "upstream": "\(port)", "error": "\(String(reflecting: error))"])
                // Nothing was sent when the connection was not established. Otherwise the replica may have done the
                // work already, so only methods that change nothing are repeated.
                let repeatable = Self.wasNotSent(error) || request.method == .get || request.method == .head
                guard repeatable, attempt == 1 else {
                    var response = failure(.badGateway, "bad_gateway", "The upstream did not answer")
                    response.headers[.init("X-Served-By")!] = String(port)
                    return (response, port)
                }
                failed = port
            }
        }
        return (failure(.serviceUnavailable, "service_unavailable", "No upstream is available"), nil)
    }

    /// Reads the whole answer, so a replica counts as busy until it has sent everything.
    private func send(_ request: HTTPClientRequest, port: Int, isHead: Bool) async throws -> Response {
        let upstream = try await client.execute(request, timeout: upstreamTimeout)
        let body = try await upstream.body.collect(upTo: Self.maximumResponseBody)
        var headers = HTTPFields()
        let dropped = Self.dropped(connection: upstream.headers.first(name: "connection"))
        for (name, value) in upstream.headers where !dropped.contains(name.lowercased()) {
            if let field = HTTPField.Name(name) { headers.append(HTTPField(name: field, value: value)) }
        }
        headers[.init("X-Served-By")!] = String(port)
        var response = Response(
            status: .init(code: Int(upstream.status.code)), headers: headers, body: .init(byteBuffer: body))
        // A HEAD answer has no body, but its Content-Length describes the body a GET would have.
        if isHead { response.headers[.contentLength] = upstream.headers.first(name: "content-length") }
        return response
    }

    private static func dropped(connection: String?) -> Set<String> {
        droppedHeaders.union((connection ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    }

    static func wasNotSent(_ error: any Error) -> Bool {
        if error is NIOConnectionError { return true }
        if let error = error as? IOError { return error.errnoCode == ECONNREFUSED }
        return error as? HTTPClientError == .connectTimeout
    }

    /// The error envelope of the services.
    private func failure(_ status: HTTPResponse.Status, _ code: String, _ message: String) -> Response {
        struct Envelope: Encodable {
            struct Body: Encodable {
                let code: String
                let message: String
                let details: [String]
            }
            let error: Body
        }
        return json(status, Envelope(error: .init(code: code, message: message, details: [])))
    }

    private func json(_ status: HTTPResponse.Status, _ value: some Encodable) -> Response {
        let bytes = (try? JSONEncoder().encode(value)) ?? Data()
        return Response(
            status: status, headers: [.contentType: "application/json; charset=utf-8"], body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
    }
}

/// POSIX sockets on every platform, so a refused connection is the same error on macOS and Linux, and it is reported
/// at once instead of being retried until the timeout. Redirects are the client's business.
func makeUpstreamClient() -> HTTPClient {
    var configuration = HTTPClient.Configuration()
    configuration.redirectConfiguration = .disallow
    configuration.connectionPool.retryConnectionEstablishment = false
    configuration.connectionPool.concurrentHTTP1ConnectionsPerHostSoftLimit = 64
    return HTTPClient(eventLoopGroup: MultiThreadedEventLoopGroup.singleton, configuration: configuration)
}

func buildApplication(gateway: Gateway, hostname: String, port: Int) -> some ApplicationProtocol {
    var app = Application(
        responder: gateway,
        configuration: .init(address: .hostname(hostname, port: port)),
        logger: gateway.logger
    )
    app.addServices(gateway)
    // Know the replicas before the first request arrives.
    app.beforeServerStarts { await gateway.refresh() }
    return app
}
