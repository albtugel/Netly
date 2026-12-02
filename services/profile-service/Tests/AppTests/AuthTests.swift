import Foundation
import JWT
import Testing
import Vapor
import VaporTesting

@testable import App

/// Checks that stop before the database: they run without one.
@Suite struct AccessControlTests {
    @Test func missingTokenIsUnauthorized() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/users/me") { response in
                #expect(response.status == .unauthorized)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.message == "Missing bearer token")
            }
        }
    }

    @Test func tokenSignedWithAnotherSecretIsUnauthorized() async throws {
        let forged = try await TestSupport.token(role: .admin, secret: "another-secret-that-is-32-bytes-long")
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/admin/users", headers: .bearer(forged)) { response in
                #expect(response.status == .unauthorized)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.message == "Invalid token")
            }
        }
    }

    @Test func expiredTokenIsUnauthorized() async throws {
        let expired = try await TestSupport.token(issuedAt: Date().addingTimeInterval(-AccessTokenPayload.lifetime - 1))
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/users/me", headers: .bearer(expired)) { response in
                #expect(response.status == .unauthorized)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.message == "Token has expired")
            }
        }
    }

    @Test func userRoleIsForbiddenFromAdminRoutes() async throws {
        let token = try await TestSupport.token(role: .user)
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/admin/users", headers: .bearer(token)) { response in
                #expect(response.status == .forbidden)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.code == "forbidden")
                #expect(failure.message == "Requires the admin role")
            }
        }
    }

    @Test func registrationValidatesEveryField() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(
                .POST, "api/v1/auth/register",
                beforeRequest: { request in
                    try request.content.encode(["email": "not-an-email", "password": "short"])
                }
            ) { response in
                #expect(response.status == .unprocessableEntity)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.details.map(\.field) == ["email", "password"])
                #expect(failure.details.map(\.code) == ["invalid_format", "too_short"])
            }
        }
    }

    @Test func passwordLongerThanBcryptLimitIsRejected() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(
                .POST, "api/v1/auth/register",
                beforeRequest: { request in
                    try request.content.encode(["email": "a@netly.kz", "password": String(repeating: "x", count: 73)])
                }
            ) { response in
                #expect(response.status == .unprocessableEntity)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.details.first?.code == "too_long")
            }
        }
    }

    @Test func missingFieldIsReportedByName() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(
                .POST, "api/v1/auth/register",
                beforeRequest: { request in
                    try request.content.encode(["email": "a@netly.kz"])
                }
            ) { response in
                #expect(response.status == .unprocessableEntity)
                let error = try TestSupport.errorBody(response).details.first
                #expect(error?.field == "password")
                #expect(error?.code == "required")
            }
        }
    }

    @Test func malformedJSONIsBadRequest() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.POST, "api/v1/auth/login", headers: ["Content-Type": "application/json"], body: ByteBuffer(string: "{")) { response in
                #expect(response.status == .badRequest)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.code == "malformed_json")
            }
        }
    }

    @Test func eleventhAuthAttemptInAMinuteIsTooManyRequests() async throws {
        try await TestSupport.withApp { app in
            for _ in 1...10 {
                try await app.testing().test(
                    .POST, "api/v1/auth/register",
                    beforeRequest: { request in
                        try request.content.encode(["email": "brute@netly.kz", "password": "short"])
                    }
                ) { response in
                    #expect(response.status == .unprocessableEntity)
                }
            }
            try await app.testing().test(
                .POST, "api/v1//auth/register/",
                beforeRequest: { request in
                    try request.content.encode(["email": "brute@netly.kz", "password": "short"])
                }
            ) { response in
                #expect(response.status == .tooManyRequests)
                #expect(Int(response.headers.first(name: "Retry-After") ?? "") ?? 0 > 0)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.code == "too_many_requests")
            }
            try await app.testing().test(.POST, "api/v1/auth/login", headers: ["Content-Type": "application/json"], body: ByteBuffer(string: "{")) { response in
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test func unknownRouteUsesTheErrorEnvelope() async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/nope") { response in
                #expect(response.status == .notFound)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.code == "not_found")
            }
        }
    }

    private static let databaseSettings = ["DB_HOST": "h", "DB_NAME": "n", "DB_USER": "u", "DB_PASSWORD": "p"]

    @Test func rejectsShortJWTSecret() {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            _ = try AppConfiguration.fromEnvironment(Self.databaseSettings.merging(["JWT_SECRET": "short"]) { $1 })
        }
    }

    @Test(arguments: [nil, ""])
    func rejectsMissingJWTSecretAndNamesIt(secret: String?) {
        var environment = Self.databaseSettings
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

    @Test func defaultsToPort8081() throws {
        let configuration = try AppConfiguration.fromEnvironment(Self.databaseSettings.merging(["JWT_SECRET": TestSupport.secret]) { $1 })
        #expect(configuration.port == 8081)
        #expect(configuration.hostname == "127.0.0.1")
        let overridden = try AppConfiguration.fromEnvironment(
            Self.databaseSettings.merging(["JWT_SECRET": TestSupport.secret, "HOST": "0.0.0.0"]) { $1 })
        #expect(overridden.hostname == "0.0.0.0")
        #expect(configuration.jwtSecret == TestSupport.secret)
    }

    @Test func requiresDatabaseSettings() {
        #expect(throws: AppConfiguration.InvalidConfiguration.self) {
            _ = try AppConfiguration.fromEnvironment([:])
        }
    }
}

/// Registration, login and roles against PostgreSQL. Enabled only when the `DB_*` variables are set.
@Suite(.enabled(if: TestSupport.hasDatabase), .serialized)
struct AccountTests {
    private func register(_ app: Application, email: String = "alibek@netly.kz", password: String = "correct horse", extra: [String: String] = [:]) async throws
        -> User.Response
    {
        var body = ["email": email, "password": password]
        body.merge(extra) { $1 }
        var created: User.Response?
        try await app.testing().test(
            .POST, "api/v1/auth/register",
            beforeRequest: { request in
                try request.content.encode(body)
            }
        ) { response in
            #expect(response.status == .created)
            #expect(response.headers.first(name: .location) == "/api/v1/users/me")
            created = try response.content.decode(User.Response.self)
        }
        return try #require(created)
    }

    private func login(_ app: Application, email: String = "alibek@netly.kz", password: String = "correct horse") async throws -> AuthController.TokenResponse {
        var token: AuthController.TokenResponse?
        try await app.testing().test(
            .POST, "api/v1/auth/login",
            beforeRequest: { request in
                try request.content.encode(["email": email, "password": password])
            }
        ) { response in
            #expect(response.status == .ok)
            token = try response.content.decode(AuthController.TokenResponse.self)
        }
        return try #require(token)
    }

    @Test func registrationStoresOnlyABcryptHash() async throws {
        try await TestSupport.withApp(database: true) { app in
            let user = try await register(app, email: "  Alibek@Netly.KZ ")
            #expect(user.email == "alibek@netly.kz")
            #expect(user.role == .user)

            let stored = try #require(try await User.find(UUID(uuidString: user.id), on: app.db))
            #expect(stored.passwordHash.hasPrefix("$2b$12$"))
            #expect(!stored.passwordHash.contains("correct horse"))
        }
    }

    @Test func roleInRegistrationBodyIsIgnored() async throws {
        try await TestSupport.withApp(database: true) { app in
            let user = try await register(app, extra: ["role": "admin"])
            #expect(user.role == .user)
        }
    }

    @Test func duplicateEmailIsConflictIgnoringCase() async throws {
        try await TestSupport.withApp(database: true) { app in
            _ = try await register(app)
            try await app.testing().test(
                .POST, "api/v1/auth/register",
                beforeRequest: { request in
                    try request.content.encode(["email": "ALIBEK@netly.kz", "password": "another password"])
                }
            ) { response in
                #expect(response.status == .conflict)
            }
        }
    }

    @Test func loginIssuesAFifteenMinuteTokenWithSubjectAndRole() async throws {
        try await TestSupport.withApp(database: true) { app in
            let user = try await register(app)
            let token = try await login(app)
            #expect(token.tokenType == "Bearer")
            #expect(token.expiresIn == 900)

            let payload = try await app.jwt.keys.verify(token.accessToken, as: AccessTokenPayload.self)
            #expect(payload.sub.value == user.id)
            #expect(payload.role == .user)
            #expect(payload.exp.value.timeIntervalSince(payload.iat.value) == 900)

            try await app.testing().test(.GET, "api/v1/users/me", headers: .bearer(token.accessToken)) { response in
                #expect(response.status == .ok)
                let me = try response.content.decode(User.Response.self)
                #expect(me.id == user.id)
            }
        }
    }

    @Test func wrongPasswordAndUnknownEmailFailTheSameWay() async throws {
        try await TestSupport.withApp(database: true) { app in
            _ = try await register(app)
            var details: [String] = []
            for (email, password) in [("alibek@netly.kz", "wrong password"), ("nobody@netly.kz", "correct horse")] {
                try await app.testing().test(
                    .POST, "api/v1/auth/login",
                    beforeRequest: { request in
                        try request.content.encode(["email": email, "password": password])
                    }
                ) { response in
                    #expect(response.status == .unauthorized)
                    details.append(try TestSupport.errorBody(response).message)
                }
            }
            #expect(details == ["Invalid email or password", "Invalid email or password"])
        }
    }

    @Test func adminListsUsersAfterPromotion() async throws {
        try await TestSupport.withApp(database: true) { app in
            let admin = try await register(app, email: "admin@netly.kz")
            _ = try await register(app, email: "user@netly.kz")
            let stored = try #require(try await User.find(UUID(uuidString: admin.id), on: app.db))
            stored.role = .admin
            try await stored.save(on: app.db)

            let token = try await login(app, email: "admin@netly.kz")
            try await app.testing().test(.GET, "api/v1/admin/users?limit=1", headers: .bearer(token.accessToken)) { response in
                #expect(response.status == .ok)
                let page = try response.content.decode(AdminController.Page.self)
                #expect(page.total == 2)
                #expect(page.items.count == 1)
                #expect(page.items.first?.email == "admin@netly.kz")
            }
            try await app.testing().test(.GET, "api/v1/admin/users?offset=\(Int.max)", headers: .bearer(token.accessToken)) { response in
                #expect(response.status == .ok)
                let page = try response.content.decode(AdminController.Page.self)
                #expect(page.items.isEmpty)
            }
        }
    }
}
