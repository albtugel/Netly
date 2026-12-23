import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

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

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var current = false

    var value: Bool {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

@Suite struct HealthTests {
    struct DatabaseDown: Error, CustomStringConvertible {
        let description = "connection refused by db.internal.example:5432"
    }

    @Test func rootNamesTheService() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "/") { response in
                #expect(response.status == .ok)
                let body = try response.content.decode(ServiceInfo.self)
                #expect(body.service == "netly-profile")
                #expect(body.health == "/health")
                #expect(body.version == "dev")
            }
        }
    }

    @Test func rootReportsTheReleaseFromTheEnvironment() async throws {
        try await TestSupport.withApp(overriding: ["SERVICE_VERSION": "a1b2c3d"]) { app in
            try await app.testing().test(.GET, "/") { response in
                let body = try response.content.decode(ServiceInfo.self)
                #expect(body.version == "a1b2c3d")
            }
        }
    }

    @Test func healthReturnsOkWhenTheDatabaseAnswers() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "health") { response in
                #expect(response.status == .ok)
                #expect(response.body.string == #"{"checks":{"database":"up"},"service":"netly-profile","status":"ok"}"#)
                let body = try response.content.decode(HealthResponse.self)
                #expect(body.service == "netly-profile")
                #expect(body.checks.database == "up")
            }
        }
    }

    @Test func healthIsDegradedWhenTheProbeFails() async throws {
        try await TestSupport.withApp(databaseProbe: { throw DatabaseDown() }) { app in
            try await app.testing().test(.GET, "health") { response in
                #expect(response.status == .serviceUnavailable)
                #expect(response.body.string == #"{"checks":{"database":"down"},"service":"netly-profile","status":"degraded"}"#)
                #expect(!response.body.string.contains("refused"))
            }
        }
    }

    @Test func healthIsDegradedWhenTheProbeHangs() async throws {
        let started = ContinuousClock.now
        try await TestSupport.withApp(databaseProbe: { try await Task.sleep(for: .seconds(60)) }, healthTimeout: .milliseconds(200)) { app in
            try await app.testing().test(.GET, "health") { response in
                #expect(response.status == .serviceUnavailable)
                let body = try response.content.decode(HealthResponse.self)
                #expect(body.status == "degraded")
                #expect(body.checks.database == "down")
            }
        }
        #expect(started.duration(to: .now) < .seconds(5))
    }

    @Test func healthRecoversWhenTheDatabaseComesBack() async throws {
        let isDown = Flag()
        try await TestSupport.withApp(databaseProbe: { if isDown.value { throw DatabaseDown() } }) { app in
            isDown.value = true
            try await app.testing().test(.GET, "health") { #expect($0.status == .serviceUnavailable) }
            isDown.value = false
            try await app.testing().test(.GET, "health") { #expect($0.status == .ok) }
        }
    }

    /// The real probe against a port nobody listens on: no injected failure, a real refused connection.
    @Test func healthWithTheRealProbeIsDegradedWhenNothingListensOnTheDatabasePort() async throws {
        let started = ContinuousClock.now
        try await TestSupport.withApp(realHealthProbe: true, overriding: ["DB_HOST": "127.0.0.1", "DB_PORT": "1"]) { app in
            try await app.testing().test(.GET, "health") { response in
                #expect(response.status == .serviceUnavailable)
                let body = try response.content.decode(HealthResponse.self)
                #expect(body.checks.database == "down")
            }
        }
        #expect(started.duration(to: .now) < .seconds(10))
    }

    @Test func healthAndMetricsNeedNoToken() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "health") { #expect($0.status == .ok) }
            try await app.testing().test(.GET, "metrics") { #expect($0.status == .ok) }
        }
    }
}

@Suite(.enabled(if: TestSupport.hasDatabase))
struct DatabaseHealthTests {
    @Test func healthWithTheRealProbeIsOkWhenPostgresAnswers() async throws {
        try await TestSupport.withApp(realHealthProbe: true) { app in
            try await app.testing().test(.GET, "health") { response in
                #expect(response.status == .ok)
                let body = try response.content.decode(HealthResponse.self)
                #expect(body.checks.database == "up")
            }
        }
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

    @Test func reportsVaporsRequestIDAsRequestId() throws {
        let sink = LineSink()
        var logger = sink.logger()
        logger[metadataKey: "request-id"] = "abc123"
        logger.info("handling")
        let line = try #require(sink.objects.first)
        #expect(line["requestId"] == "abc123")
        #expect(line["request-id"] == nil)
    }

    @Test func takesTheRequestIDFromTheTaskWhenTheLoggerHasNone() {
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
    private static let header = RequestObservabilityMiddleware.requestIDHeader

    @Test func metricsCountRequestsAndUseTheExpositionContentType() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "health") { _ in }
            try await app.testing().test(.GET, "health") { _ in }
            try await app.testing().test(.GET, "api/v1/users/me") { _ in }
            try await app.testing().test(.GET, "nowhere/\(UUID())") { _ in }

            try await app.testing().test(.GET, "metrics") { response in
                #expect(response.status == .ok)
                #expect(response.headers.first(name: .contentType) == "text/plain; version=0.0.4; charset=utf-8")
                let text = response.body.string
                #expect(text.contains(#"http_requests_total{method="GET",route="/health",status="200"} 2"#))
                #expect(text.contains(#"http_requests_total{method="GET",route="/api/v1/users/me",status="401"} 1"#))
                #expect(text.contains(#"http_requests_total{method="GET",route="unmatched",status="404"} 1"#))
                #expect(text.contains(#"http_request_duration_seconds_count{method="GET",route="/health"} 2"#))
                #expect(text.contains("process_start_time_seconds "))
                #expect(!text.contains("nowhere"))
            }
        }
    }

    @Test func generatedRequestIDIsEchoedAndLogged() async throws {
        let sink = LineSink()
        try await TestSupport.withApp { app in
            app.logger = sink.logger()
            try await app.testing().test(.GET, "health") { response in
                let id = try #require(response.headers.first(name: Self.header))
                #expect(!id.isEmpty)
                let access = try #require(sink.objects.first { $0["message"] == "request completed" })
                #expect(access["requestId"] == id)
                #expect(access["method"] == "GET")
                #expect(access["path"] == "/health")
                #expect(access["status"] == "200")
                #expect(access["level"] == "info")
                #expect(Double(try #require(access["durationMs"])) != nil)
            }
        }
    }

    @Test func clientRequestIDReachesTheAccessLogAndOtherLinesOfTheRequest() async throws {
        let sink = LineSink()
        try await TestSupport.withApp(databaseProbe: { throw HealthTests.DatabaseDown() }) { app in
            app.logger = sink.logger()
            try await app.testing().test(.GET, "health", headers: [Self.header: "req-77"]) { response in
                #expect(response.status == .serviceUnavailable)
            }
            let warning = try #require(sink.objects.first { $0["message"] == "health check: database is down" })
            #expect(warning["requestId"] == "req-77")
            #expect(warning["level"] == "warning")
            #expect(warning["reason"]?.contains("refused") == true)
            let access = try #require(sink.objects.first { $0["message"] == "request completed" })
            #expect(access["requestId"] == "req-77")
            #expect(access["status"] == "503")
            #expect(access["level"] == "error")
        }
    }

    @Test func clientRequestIDIsKeptAndAppearsInErrorResponses() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/users/me", headers: [Self.header: "trace-42.a_b"]) { response in
                #expect(response.status == .unauthorized)
                #expect(response.headers.first(name: Self.header) == "trace-42.a_b")
            }
            try await app.testing().test(.GET, "nope", headers: [Self.header: "trace-43"]) { response in
                #expect(response.status == .notFound)
                #expect(response.headers.first(name: Self.header) == "trace-43")
            }
        }
    }

    @Test(arguments: [
        ("trace-42.a_b", true), (String(repeating: "a", count: 64), true), (String(repeating: "a", count: 65), false), ("", false),
        ("has\ttab", false), ("bell\u{7}", false), ("naïve", false), ("with space", true),
    ])
    func acceptsOnlyShortPrintableASCIIRequestIDs(raw: String, isAcceptable: Bool) {
        #expect((RequestObservabilityMiddleware.acceptableRequestID(raw) != nil) == isAcceptable)
    }

    @Test func tooLongClientRequestIDIsReplaced() async throws {
        let tooLong = String(repeating: "a", count: 65)
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "health", headers: [Self.header: tooLong]) { response in
                let echoed = try #require(response.headers.first(name: Self.header))
                #expect(echoed != tooLong)
                #expect(!echoed.isEmpty)
            }
        }
    }
}
