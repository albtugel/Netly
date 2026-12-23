import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct HealthTests {
    struct DatabaseDown: Error, CustomStringConvertible {
        let description = "connection refused by db.internal.example:5432"
    }

    private func application(probe: @escaping DatabaseProbe = {}, timeout: Duration = HealthResponse.defaultDatabaseTimeout) async -> some ApplicationProtocol {
        Application(router: buildRouter(keys: await TestSupport.keys(), repositories: .inMemory(), databaseProbe: probe, healthTimeout: timeout))
    }

    @Test func rootNamesTheServiceEvenWhenTheDatabaseIsDown() async throws {
        try await application(probe: { throw DatabaseDown() }).test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                #expect(response.status == .ok)
                let body = try JSONDecoder().decode(ServiceInfo.self, from: response.body)
                #expect(body.service == "netly-budget")
                #expect(body.health == "/health")
                #expect(body.version == "dev")
            }
        }
    }

    @Test func healthReturnsOkWhenTheDatabaseAnswers() async throws {
        try await application().test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body) == #"{"checks":{"database":"up"},"service":"netly-budget","status":"ok"}"#)
                let body = try JSONDecoder().decode(HealthResponse.self, from: response.body)
                #expect(body.status == "ok")
                #expect(body.service == "netly-budget")
                #expect(body.checks.database == "up")
            }
        }
    }

    @Test func healthIsDegradedWhenTheProbeFails() async throws {
        try await application(probe: { throw DatabaseDown() }).test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .serviceUnavailable)
                #expect(String(buffer: response.body) == #"{"checks":{"database":"down"},"service":"netly-budget","status":"degraded"}"#)
                #expect(!String(buffer: response.body).contains("refused"))
            }
        }
    }

    @Test func healthIsDegradedWhenTheProbeHangs() async throws {
        let started = ContinuousClock.now
        try await application(probe: { try await Task.sleep(for: .seconds(60)) }, timeout: .milliseconds(200)).test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .serviceUnavailable)
                let body = try JSONDecoder().decode(HealthResponse.self, from: response.body)
                #expect(body.status == "degraded")
                #expect(body.checks.database == "down")
            }
        }
        #expect(started.duration(to: .now) < .seconds(5))
    }

    @Test func healthRecoversWhenTheDatabaseComesBack() async throws {
        let isDown = Flag()
        try await application(probe: { if isDown.value { throw DatabaseDown() } }).test(.router) { client in
            isDown.value = true
            try await client.execute(uri: "/health", method: .get) { #expect($0.status == .serviceUnavailable) }
            isDown.value = false
            try await client.execute(uri: "/health", method: .get) { #expect($0.status == .ok) }
        }
    }

    @Test func healthAndMetricsNeedNoToken() async throws {
        try await application().test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { #expect($0.status == .ok) }
            try await client.execute(uri: "/metrics", method: .get) { #expect($0.status == .ok) }
        }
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

@Suite struct AppConfigurationTests {
    static let environment = DatabaseConfigurationTests.composeEnvironment.merging(["JWT_SECRET": TestSupport.secret]) { $1 }

    @Test func rejectsShortJWTSecret() {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            var environment = Self.environment
            environment["JWT_SECRET"] = "short"
            _ = try AppConfiguration.fromEnvironment(environment)
        }
    }

    @Test(arguments: [nil, ""])
    func rejectsMissingJWTSecretAndNamesIt(secret: String?) {
        var environment = Self.environment
        environment["JWT_SECRET"] = secret
        do {
            _ = try AppConfiguration.fromEnvironment(environment)
            Issue.record("a missing JWT_SECRET must be rejected")
        } catch let error as AppConfiguration.InvalidConfiguration {
            #expect(error.description.contains("JWT_SECRET"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func requiresDatabaseSettings() {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            _ = try AppConfiguration.fromEnvironment([:])
        }
    }

    @Test func defaultsToPortAndCacheTTL() throws {
        let configuration = try AppConfiguration.fromEnvironment(Self.environment)
        #expect(configuration.port == 8082)
        #expect(configuration.hostname == "127.0.0.1")
        #expect(try AppConfiguration.fromEnvironment(Self.environment.merging(["HOST": "0.0.0.0"]) { $1 }).hostname == "0.0.0.0")
        #expect(configuration.jwtSecret == TestSupport.secret)
        #expect(configuration.summaryCacheTTL == 60)
    }

    @Test func readsServiceVersionAndDefaultsToDev() throws {
        #expect(try AppConfiguration.fromEnvironment(Self.environment).serviceVersion == "dev")
        #expect(try AppConfiguration.fromEnvironment(Self.environment.merging(["SERVICE_VERSION": ""]) { $1 }).serviceVersion == "dev")
        #expect(try AppConfiguration.fromEnvironment(Self.environment.merging(["SERVICE_VERSION": "a1b2c3d"]) { $1 }).serviceVersion == "a1b2c3d")
    }

    @Test func readsProfileServiceURLAndDefaultsToTheLocalPort() throws {
        #expect(try AppConfiguration.fromEnvironment(Self.environment).profileServiceURL.absoluteString == "http://localhost:8081")
        let environment = Self.environment.merging(["PROFILE_SERVICE_URL": "https://profile.internal:9000"]) { $1 }
        #expect(try AppConfiguration.fromEnvironment(environment).profileServiceURL.absoluteString == "https://profile.internal:9000")
    }

    @Test(arguments: ["localhost:8081", "ftp://profile", "http://", "not a url"])
    func rejectsInvalidProfileServiceURL(raw: String) {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            _ = try AppConfiguration.fromEnvironment(Self.environment.merging(["PROFILE_SERVICE_URL": raw]) { $1 })
        }
    }

    @Test(arguments: [("15", 15.0), ("0", 0.0), ("", 60.0), ("86400", 86_400.0)])
    func readsSummaryCacheTTL(raw: String, expected: Double) throws {
        var environment = Self.environment
        environment["SUMMARY_CACHE_TTL_SECONDS"] = raw
        #expect(try AppConfiguration.fromEnvironment(environment).summaryCacheTTL == expected)
    }

    @Test(arguments: ["-1", "soon", "1.5", "86401", "9223372036854775807", "99999999999999999999"])
    func rejectsInvalidSummaryCacheTTL(raw: String) {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            var environment = Self.environment
            environment["SUMMARY_CACHE_TTL_SECONDS"] = raw
            _ = try AppConfiguration.fromEnvironment(environment)
        }
    }
}

@Suite struct ProtectedRoutesTests {
    static let id = UUID().uuidString

    @Test(arguments: [
        (HTTPRequest.Method.get, "/api/v1/subscriptions"),
        (.post, "/api/v1/subscriptions"),
        (.get, "/api/v1/subscriptions/\(id)"),
        (.patch, "/api/v1/subscriptions/\(id)"),
        (.delete, "/api/v1/subscriptions/\(id)"),
        (.get, "/api/v1/debts"),
        (.post, "/api/v1/debts"),
        (.get, "/api/v1/debts/\(id)"),
        (.patch, "/api/v1/debts/\(id)"),
        (.delete, "/api/v1/debts/\(id)"),
        (.get, "/api/v1/goals"),
        (.post, "/api/v1/goals"),
        (.get, "/api/v1/goals/\(id)"),
        (.patch, "/api/v1/goals/\(id)"),
        (.delete, "/api/v1/goals/\(id)"),
        (.get, "/api/v1/goals/\(id)/contributions"),
        (.post, "/api/v1/goals/\(id)/contributions"),
        (.get, "/api/v1/summary"),
    ])
    func everyBudgetRouteRequiresAToken(method: HTTPRequest.Method, path: String) async throws {
        try await TestSupport.apiApplication().test(.router) { client in
            let response = try await client.execute(uri: path, method: method, body: ByteBuffer(json: "{}"))
            #expect(response.status == .unauthorized)
            #expect(try TestSupport.errorBody(from: response).code == "unauthorized")
        }
    }
}
