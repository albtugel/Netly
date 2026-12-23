import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import App

/// Collects the lines a `JSONLogHandler` writes.
final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var lines: [String] { lock.withLock { recorded } }

    func append(_ line: String) {
        lock.withLock { recorded.append(line) }
    }

    /// The lines parsed as JSON objects; fails the test when one is not valid JSON.
    var objects: [[String: String]] {
        lines.compactMap { line in
            let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String]
            #expect(parsed != nil, "not a JSON object of strings: \(line)")
            return parsed
        }
    }

    func logger(level: Logger.Level = .trace) -> Logger {
        let sink = self
        return Logger(label: "test") { _ in JSONLogHandler(service: "netly-test", logLevel: level) { sink.append($0) } }
    }
}

@Suite struct JSONLogHandlerTests {
    @Test func writesOneObjectWithTimeLevelServiceAndMessage() throws {
        let sink = LineSink()
        sink.logger().warning("disk almost full", metadata: ["free": "3"])

        #expect(sink.lines.count == 1)
        let line = try #require(sink.objects.first)
        #expect(line["level"] == "warning")
        #expect(line["service"] == "netly-test")
        #expect(line["message"] == "disk almost full")
        #expect(line["free"] == "3")
        #expect(line["requestId"] == nil)
        #expect(sink.lines[0].hasPrefix(#"{"time":"20"#))
        #expect(try #require(line["time"]).wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z/) != nil)
    }

    @Test func escapesQuotesBackslashesNewlinesAndControlCharacters() throws {
        let sink = LineSink()
        let nasty = "say \"hi\"\\ \n\ttab \u{1} / é 😀"
        sink.logger().info("\(nasty)", metadata: ["quote\"key": "\(nasty)"])

        #expect(sink.lines.count == 1)
        #expect(!sink.lines[0].contains("\n"))
        let line = try #require(sink.objects.first)
        #expect(line["message"] == nasty)
        #expect(line["quote\"key"] == nasty)
    }

    @Test func metadataCannotOverwriteTheFixedFields() throws {
        let sink = LineSink()
        sink.logger().info("real", metadata: ["message": "fake", "level": "fake", "time": "fake"])
        let line = try #require(sink.objects.first)
        #expect(line["message"] == "real")
        #expect(line["level"] == "info")
        #expect(line["time"] != "fake")
    }

    @Test func reportsTheFrameworkRequestIDAsRequestId() throws {
        let sink = LineSink()
        var logger = sink.logger()
        logger[metadataKey: "hb.request.id"] = "abc123"
        logger.info("handling")
        let line = try #require(sink.objects.first)
        #expect(line["requestId"] == "abc123")
        #expect(line["hb.request.id"] == nil)
    }

    @Test func takesTheRequestIDFromTheTaskWhenTheLoggerHasNone() async throws {
        let sink = LineSink()
        RequestLogContext.$requestID.withValue("from-task") { sink.logger().info("inside") }
        sink.logger().info("outside")
        let lines = sink.objects
        #expect(lines[0]["requestId"] == "from-task")
        #expect(lines[1]["requestId"] == nil)
    }

    @Test func respectsTheConfiguredLevel() {
        let sink = LineSink()
        let logger = sink.logger(level: .warning)
        logger.info("quiet")
        logger.error("loud")
        #expect(sink.objects.map { $0["message"] } == ["loud"])
    }

    @Test func logLevelDefaultsToInfoAndAcceptsEveryLevel() throws {
        #expect(try Logger.Level.fromEnvironment([:]) == .info)
        #expect(try Logger.Level.fromEnvironment(["LOG_LEVEL": ""]) == .info)
        for level in Logger.Level.allCases {
            #expect(try Logger.Level.fromEnvironment(["LOG_LEVEL": level.rawValue]) == level)
        }
        #expect(try Logger.Level.fromEnvironment(["LOG_LEVEL": "DEBUG"]) == .debug)
    }

    @Test func invalidLogLevelIsAClearStartupError() {
        do {
            _ = try Logger.Level.fromEnvironment(["LOG_LEVEL": "verbose"])
            Issue.record("an unknown level must be rejected")
        } catch let error as AppConfiguration.InvalidConfiguration {
            #expect(error.description.contains("LOG_LEVEL"))
            #expect(error.description.contains("verbose"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }
}

@Suite struct MetricsRegistryTests {
    @Test func rendersCountersWithLabelsAndTheProcessStartTime() {
        let metrics = MetricsRegistry(startTime: Date(timeIntervalSince1970: 1_790_416_800))
        metrics.increment("jobs_total", help: "Jobs.", labels: ["kind": "a"])
        metrics.increment("jobs_total", help: "Jobs.", labels: ["kind": "a"])
        metrics.increment("jobs_total", help: "Jobs.", labels: ["kind": "b"])

        let text = metrics.render()
        #expect(text.contains("# HELP jobs_total Jobs.\n# TYPE jobs_total counter\n"))
        #expect(text.contains("jobs_total{kind=\"a\"} 2\n"))
        #expect(text.contains("jobs_total{kind=\"b\"} 1\n"))
        #expect(text.contains("# TYPE process_start_time_seconds gauge\nprocess_start_time_seconds 1790416800\n"))
        #expect(text.hasSuffix("\n"))
    }

    @Test func escapesBackslashQuoteAndNewlineInLabelValues() {
        let metrics = MetricsRegistry()
        metrics.increment("odd_total", help: "Odd.", labels: ["path": "a\\b\"c\nd"])
        #expect(metrics.render().contains(#"odd_total{path="a\\b\"c\nd"} 1"#))
    }

    @Test func histogramBucketsAreCumulative() {
        let metrics = MetricsRegistry()
        for seconds in [0.004, 0.02, 0.02, 3.0, 9.0] {
            metrics.recordRequest(method: "GET", route: "/x", status: 200, seconds: seconds)
        }
        let text = metrics.render()
        let name = "http_request_duration_seconds"
        #expect(text.contains("# TYPE \(name) histogram"))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="0.005"} 1"#))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="0.01"} 1"#))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="0.025"} 3"#))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="1"} 3"#))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="5"} 4"#))
        #expect(text.contains(#"\#(name)_bucket{method="GET",route="/x",le="+Inf"} 5"#))
        #expect(text.contains(#"\#(name)_count{method="GET",route="/x"} 5"#))
        #expect(text.contains(#"\#(name)_sum{method="GET",route="/x"} 12.044"#))
        #expect(text.contains(#"http_requests_total{method="GET",route="/x",status="200"} 5"#))
    }

    @Test func countsStatusesSeparately() {
        let metrics = MetricsRegistry()
        metrics.recordRequest(method: "GET", route: "/x", status: 200, seconds: 0.1)
        metrics.recordRequest(method: "GET", route: "/x", status: 404, seconds: 0.1)
        let text = metrics.render()
        #expect(text.contains(#"http_requests_total{method="GET",route="/x",status="200"} 1"#))
        #expect(text.contains(#"http_requests_total{method="GET",route="/x",status="404"} 1"#))
    }

    @Test func concurrentRecordingLosesNothing() async {
        let metrics = MetricsRegistry()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask { metrics.recordRequest(method: "GET", route: "/x", status: 200, seconds: 0.01) }
            }
        }
        #expect(metrics.render().contains(#"http_requests_total{method="GET",route="/x",status="200"} 200"#))
    }
}

@Suite struct RequestObservabilityTests {
    private func application(sink: LineSink = LineSink()) async -> some ApplicationProtocol {
        let router = buildRouter(keys: await TestSupport.keys(), repositories: .inMemory(), logger: sink.logger())
        return Application(router: router, logger: sink.logger())
    }

    @Test func metricsCountRequestsAndUseTheExpositionContentType() async throws {
        try await application().test(.router) { client in
            _ = try await client.execute(uri: "/health", method: .get)
            _ = try await client.execute(uri: "/health", method: .get)
            _ = try await client.execute(uri: "/api/v1/summary", method: .get)
            _ = try await client.execute(uri: "/nowhere/\(UUID())", method: .get)

            try await client.execute(uri: "/metrics", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/plain; version=0.0.4; charset=utf-8")
                let text = String(buffer: response.body)
                #expect(text.contains(#"http_requests_total{method="GET",route="/health",status="200"} 2"#))
                #expect(text.contains(#"http_requests_total{method="GET",route="/api/v1/summary",status="401"} 1"#))
                #expect(text.contains(#"http_requests_total{method="GET",route="unmatched",status="404"} 1"#))
                #expect(text.contains(#"http_request_duration_seconds_count{method="GET",route="/health"} 2"#))
                #expect(text.contains("process_start_time_seconds "))
                #expect(!text.contains("nowhere"))
            }
        }
    }

    @Test func routeTemplateKeepsRecordIdsOutOfTheLabels() async throws {
        let token = try await TestSupport.token()
        try await application().test(.router) { client in
            let api = APIClient(client: client, token: token)
            for _ in 0..<3 {
                _ = try await api.send(.get, "/api/v1/goals/\(UUID())")
            }
            let text = String(buffer: try await client.execute(uri: "/metrics", method: .get).body)
            let routes = text.split(separator: "\n").filter { $0.hasPrefix("http_requests_total") && $0.contains("/api/v1/goals/") }
            #expect(routes.count == 1)
            #expect(routes[0].hasSuffix(" 3"))
        }
    }

    @Test func generatedRequestIDIsEchoedAndLogged() async throws {
        let sink = LineSink()
        try await application(sink: sink).test(.router) { client in
            let response = try await client.execute(uri: "/health", method: .get)
            let id = try #require(response.headers[RequestObservabilityMiddleware<BudgetRequestContext>.requestIDHeader])
            #expect(!id.isEmpty)
            let access = try #require(sink.objects.first { $0["message"] == "request completed" })
            #expect(access["requestId"] == id)
        }
    }

    @Test func clientRequestIDIsKeptAndAppearsInErrorResponsesAndLogs() async throws {
        let sink = LineSink()
        let header = RequestObservabilityMiddleware<BudgetRequestContext>.requestIDHeader
        try await application(sink: sink).test(.router) { client in
            let response = try await client.execute(uri: "/api/v1/subscriptions", method: .get, headers: [header: "trace-42.a_b"])
            #expect(response.status == .unauthorized)
            #expect(response.headers[header] == "trace-42.a_b")

            let access = try #require(sink.objects.first { $0["message"] == "request completed" })
            #expect(access["requestId"] == "trace-42.a_b")
            #expect(access["method"] == "GET")
            #expect(access["path"] == "/api/v1/subscriptions")
            #expect(access["status"] == "401")
            #expect(access["level"] == "info")
            #expect(Double(try #require(access["durationMs"])) != nil)
        }
    }

    @Test(arguments: [("/", "debug"), ("/health", "debug"), ("/api/v1/goals", "info")])
    func onlyTheProbesOfTheGatewayAreLoggedAtDebugLevel(path: String, level: String) async throws {
        let sink = LineSink()
        try await application(sink: sink).test(.router) { client in
            _ = try await client.execute(uri: path, method: .get, headers: [.userAgent: "netly-gateway-probe"])
            let access = try #require(sink.objects.first { $0["message"] == "request completed" })
            #expect(access["level"] == level)
        }
    }

    @Test(arguments: [
        ("trace-42.a_b", true), (String(repeating: "a", count: 64), true), (String(repeating: "a", count: 65), false), ("", false),
        ("has\ttab", false), ("bell\u{7}", false), ("naïve", false), ("with space", true),
    ])
    func acceptsOnlyShortPrintableASCIIRequestIDs(raw: String, isAcceptable: Bool) {
        let accepted = RequestObservabilityMiddleware<BudgetRequestContext>.acceptableRequestID(raw)
        #expect((accepted != nil) == isAcceptable)
    }

    @Test func tooLongClientRequestIDIsReplaced() async throws {
        let header = RequestObservabilityMiddleware<BudgetRequestContext>.requestIDHeader
        let tooLong = String(repeating: "a", count: 65)
        try await application().test(.router) { client in
            let response = try await client.execute(uri: "/health", method: .get, headers: [header: tooLong])
            let echoed = try #require(response.headers[header])
            #expect(echoed != tooLong)
            #expect(!echoed.isEmpty)
        }
    }

    @Test func serverErrorsAreLoggedAtErrorLevel() async throws {
        let sink = LineSink()
        let router = buildRouter(
            keys: await TestSupport.keys(),
            repositories: .inMemory(),
            databaseProbe: { throw HealthTests.DatabaseDown() },
            logger: sink.logger()
        )
        try await Application(router: router, logger: sink.logger()).test(.router) { client in
            let response = try await client.execute(uri: "/health", method: .get)
            #expect(response.status == .serviceUnavailable)
            let access = try #require(sink.objects.first { $0["message"] == "request completed" })
            #expect(access["status"] == "503")
            #expect(access["level"] == "error")
            let warning = try #require(sink.objects.first { $0["message"] == "health check: database is down" })
            #expect(warning["level"] == "warning")
            #expect(warning["reason"]?.contains("refused") == true)
            #expect(warning["requestId"] == access["requestId"])
        }
    }

    @Test func summaryCacheLogsAndMetricsCarryTheRequestID() async throws {
        let sink = LineSink()
        let token = try await TestSupport.token()
        let header = RequestObservabilityMiddleware<BudgetRequestContext>.requestIDHeader
        try await application(sink: sink).test(.router) { client in
            _ = try await client.execute(
                uri: "/api/v1/summary",
                method: .get,
                headers: [.authorization: "Bearer \(token)", header: "req-miss"]
            )
            _ = try await client.execute(
                uri: "/api/v1/summary",
                method: .get,
                headers: [.authorization: "Bearer \(token)", header: "req-hit"]
            )
            let miss = try #require(sink.objects.first { $0["message"] == "summary cache miss" })
            let hit = try #require(sink.objects.first { $0["message"] == "summary cache hit" })
            #expect(miss["requestId"] == "req-miss")
            #expect(hit["requestId"] == "req-hit")

            let text = String(buffer: try await client.execute(uri: "/metrics", method: .get).body)
            #expect(text.contains(#"summary_cache_events_total{event="miss"} 1"#))
            #expect(text.contains(#"summary_cache_events_total{event="hit"} 1"#))
            #expect(text.contains(#"summary_cache_events_total{event="store"} 1"#))
        }
    }
}
