import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Testing

@testable import App

/// Counts the requests an upstream has received and keeps the headers of the last one.
actor Journal {
    var hits = 0
    var headers = HTTPFields()

    func record(_ request: Request) {
        hits += 1
        headers = request.headers
    }
}

struct FakeUpstream: HTTPResponder {
    typealias Context = BasicRequestContext

    let journal: Journal
    let ready: Bool
    let delay: Duration

    func respond(to request: Request, context: Context) async throws -> Response {
        let path = request.uri.path
        if path == "/health" { return Response(status: ready ? .ok : .serviceUnavailable) }
        if path == "/" { return Response(status: .ok) }
        await journal.record(request)
        try await Task.sleep(for: delay)
        var request = request
        let body = try await request.collectBody(upTo: 4 * 1024 * 1024)
        return Response(
            status: .created,
            headers: [.init("X-Path")!: request.head.path ?? "", .init("Keep-Alive")!: "timeout=5"],
            body: .init(byteBuffer: body))
    }
}

/// Runs `body` with a real upstream server on a free port.
func withUpstream<Value: Sendable>(
    ready: Bool = true, delay: Duration = .zero, _ body: (Int, Journal) async throws -> Value
) async throws -> Value {
    let journal = Journal()
    let (ports, started) = AsyncStream.makeStream(of: Int.self)
    let app = Application(
        responder: FakeUpstream(journal: journal, ready: ready, delay: delay),
        configuration: .init(address: .hostname("127.0.0.1", port: 0)),
        onServerRunning: { channel in started.yield(channel.localAddress!.port!) },
        logger: Logger(label: "upstream") { _ in SwiftLogNoOpLogHandler() }
    )
    let server = Task { try await app.run() }
    var iterator = ports.makeAsyncIterator()
    let port = await iterator.next()!
    defer { server.cancel() }
    return try await body(port, journal)
}

/// A port nobody listens on: connections to it are refused.
let deadPort = 1

/// The gateway with the given ports in its upstreams file, health already probed.
func withGateway(
    _ ports: [Int], timeout: TimeAmount = .seconds(5), _ body: @Sendable (Gateway, any TestClientProtocol) async throws -> Void
) async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("upstreams-\(UUID().uuidString)")
    try ports.map(String.init).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    let client = makeUpstreamClient()
    var gateway = Gateway(pool: UpstreamPool(), upstreamsFile: file.path, client: client, version: "test")
    gateway.upstreamTimeout = timeout
    gateway.logger = Logger(label: "gateway") { _ in SwiftLogNoOpLogHandler() }
    do {
        await gateway.refresh()
        let app = Application(responder: gateway, logger: gateway.logger)
        try await app.test(.router) { [gateway] in try await body(gateway, $0) }
    } catch {
        try await client.shutdown()
        throw error
    }
    try await client.shutdown()
}

let servedBy = HTTPField.Name("X-Served-By")!

@Suite struct GatewayTests {
    @Test func balancesRoundRobinAndKeepsPathQueryBodyAndRequestID() async throws {
        try await withUpstream { first, firstJournal in
            try await withUpstream { second, secondJournal in
                try await withGateway([first, second]) { _, client in
                    var served: [String: Int] = [:]
                    for _ in 1...4 {
                        let response = try await client.execute(
                            uri: "/api/v1/goals?limit=2", method: .post,
                            headers: [.init("X-Request-ID")!: "abc"], body: ByteBuffer(string: "hello"))
                        #expect(response.status == .created)
                        #expect(response.headers[.init("X-Path")!] == "/api/v1/goals?limit=2")
                        #expect(response.headers[.init("X-Request-ID")!] == "abc")
                        #expect(String(buffer: response.body) == "hello")
                        served[response.headers[servedBy] ?? "", default: 0] += 1
                    }
                    #expect(served == [String(first): 2, String(second): 2])
                    #expect(await firstJournal.hits == 2)
                    #expect(await secondJournal.headers[.init("X-Request-ID")!] == "abc")
                }
            }
        }
    }

    @Test func dropsHopByHopHeadersAndGeneratesARequestID() async throws {
        try await withUpstream { port, journal in
            try await withGateway([port]) { _, client in
                let response = try await client.execute(
                    uri: "/x", method: .get,
                    headers: [.connection: "x-private", .init("X-Private")!: "1", .init("TE")!: "trailers", .authorization: "Bearer t"])
                let received = await journal.headers
                #expect(received[.init("X-Private")!] == nil)
                #expect(received[.init("TE")!] == nil)
                #expect(received[.authorization] == "Bearer t")
                #expect(response.headers[.init("Keep-Alive")!] == nil)
                let requestID = try #require(response.headers[.init("X-Request-ID")!])
                #expect(received[.init("X-Request-ID")!] == requestID)
            }
        }
    }

    @Test func skipsAnUnreadyUpstream() async throws {
        try await withUpstream(ready: false) { unready, unreadyJournal in
            try await withUpstream { ready, _ in
                try await withGateway([unready, ready]) { _, client in
                    for _ in 1...3 {
                        let response = try await client.execute(uri: "/x", method: .get)
                        #expect(response.headers[servedBy] == String(ready))
                    }
                    #expect(await unreadyJournal.hits == 0)
                }
            }
        }
    }

    @Test func fallsBackToAliveUpstreamsWhenNoneIsReady() async throws {
        try await withUpstream(ready: false) { port, _ in
            try await withGateway([port]) { _, client in
                let response = try await client.execute(uri: "/x", method: .get)
                #expect(response.status == .created)
            }
        }
    }

    @Test func retriesARefusedConnectionAlsoForPOST() async throws {
        try await withUpstream { port, journal in
            try await withGateway([port]) { gateway, client in
                // Both look ready, as right after a replica was killed.
                await gateway.pool.setPorts([deadPort, port])
                await gateway.pool.setHealth(port: deadPort, ready: true, alive: true)
                for _ in 1...4 {
                    let response = try await client.execute(uri: "/x", method: .post, body: ByteBuffer(string: "1"))
                    #expect(response.status == .created)
                }
                #expect(await journal.hits == 4)
            }
        }
    }

    @Test(arguments: [(HTTPRequest.Method.post, 1), (.delete, 1), (.get, 2)])
    func repeatsARequestThatWasSentOnlyForGET(method: HTTPRequest.Method, expectedHits: Int) async throws {
        try await withUpstream(delay: .seconds(2)) { first, firstJournal in
            try await withUpstream(delay: .seconds(2)) { second, secondJournal in
                try await withGateway([first, second], timeout: .milliseconds(200)) { _, client in
                    let response = try await client.execute(uri: "/x", method: method)
                    #expect(response.status == .badGateway)
                    #expect([String(first), String(second)].contains(response.headers[servedBy]))
                    let hits = await firstJournal.hits + secondJournal.hits
                    #expect(hits == expectedHits)
                }
            }
        }
    }

    @Test func answers503WhenNothingIsAlive() async throws {
        try await withGateway([deadPort]) { _, client in
            let response = try await client.execute(uri: "/x", method: .get)
            #expect(response.status == .serviceUnavailable)
            #expect(String(buffer: response.body).contains(#""code":"service_unavailable""#))
        }
    }

    @Test func answers400ToAPathThatWouldChangeTheUpstreamHost() async throws {
        try await withUpstream { port, journal in
            try await withGateway([port]) { _, client in
                let response = try await client.execute(uri: "*@example.com/", method: .post, body: ByteBuffer(string: "1"))
                #expect(response.status == .badRequest)
                #expect(String(buffer: response.body).contains(#""code":"http_error""#))
                #expect(await journal.hits == 0)
            }
        }
    }

    @Test func answers413AboveTheBodyLimit() async throws {
        try await withUpstream { port, journal in
            try await withGateway([port]) { _, client in
                let response = try await client.execute(
                    uri: "/x", method: .post, body: ByteBuffer(repeating: 0, count: Gateway.maximumRequestBody + 1))
                #expect(response.status == .contentTooLarge)
                #expect(await journal.hits == 0)
            }
        }
    }

    @Test func rereadsTheFileAndKeepsADrainingUpstreamUntilItIsIdle() async throws {
        try await withUpstream { port, _ in
            try await withGateway([port]) { gateway, client in
                #expect(await gateway.pool.acquire() == port)
                try "".write(toFile: gateway.upstreamsFile, atomically: true, encoding: .utf8)
                await gateway.refresh()
                #expect(await gateway.pool.acquire() == nil)
                let busy = try await client.execute(uri: "/gateway/status", method: .get)
                #expect(String(buffer: busy.body).contains(#""inFlight":1"#))

                await gateway.pool.release(port)
                await gateway.refresh()
                #expect(await gateway.pool.upstreams.isEmpty)

                try "\(port)\n".write(toFile: gateway.upstreamsFile, atomically: true, encoding: .utf8)
                await gateway.refresh()
                #expect(await gateway.pool.upstreams == [Upstream(port: port, ready: true, alive: true)])
            }
        }
    }
}
