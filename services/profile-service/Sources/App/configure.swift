import Fluent
import FluentPostgresDriver
import JWT
import Vapor

let serviceName = "netly-profile"

/// `databaseProbe` and `healthTimeout` exist so tests can simulate a database that is down or slow;
/// by default `/health` runs `SELECT 1` against the real pool.
func configure(
    _ app: Application,
    configuration: AppConfiguration,
    databaseProbe: DatabaseProbe? = nil,
    healthTimeout: Duration = HealthResponse.defaultDatabaseTimeout
) async throws {
    app.http.server.configuration.hostname = configuration.hostname
    app.http.server.configuration.port = configuration.port

    app.databases.use(.postgres(configuration: configuration.database), as: .psql)
    app.migrations.add(CreateUsers(), CreateIncomeAndExpenses())
    app.asyncCommands.use(MakeAdminCommand(), as: "make-admin")

    await app.jwt.keys.add(hmac: HMACKey(from: configuration.jwtSecret), digestAlgorithm: .sha256)
    // Vapor's default cost for bcrypt is 12; set it explicitly because the defence of the choice depends on it.
    app.passwords.use(.bcrypt(cost: 12))

    // ISO 8601 dates and sorted keys, the same JSON as Budget Service.
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    ContentConfiguration.global.use(encoder: encoder, for: .json)
    ContentConfiguration.global.use(decoder: decoder, for: .json)

    // Replaces Vapor's ErrorMiddleware so every error leaves the service in the same envelope as Budget Service.
    let metrics = MetricsRegistry()
    app.middleware = Middlewares()
    app.middleware.use(RequestObservabilityMiddleware(metrics: metrics))
    app.middleware.use(APIErrorMiddleware())

    try routes(
        app,
        version: configuration.serviceVersion,
        metrics: metrics,
        databaseProbe: databaseProbe ?? HealthResponse.databaseProbe(for: app),
        healthTimeout: healthTimeout
    )
}

func routes(_ app: Application, version: String, metrics: MetricsRegistry, databaseProbe: @escaping DatabaseProbe, healthTimeout: Duration) throws {
    app.get { _ in ServiceInfo(service: serviceName, health: "/health", version: version) }
    app.get("health") { request async throws -> Response in
        let result = await HealthResponse.check(service: serviceName, probe: databaseProbe, timeout: healthTimeout, logger: request.logger)
        return try await result.body.encodeResponse(status: result.isUp ? .ok : .serviceUnavailable, for: request)
    }
    app.get("metrics") { _ in
        Response(status: .ok, headers: ["Content-Type": MetricsRegistry.contentType], body: .init(string: metrics.render()))
    }

    let api = app.grouped("api", "v1")
    try api.register(collection: AuthController())

    let authenticated = api.grouped(AccessTokenAuthenticator())
    try authenticated.register(collection: UserController())
    try authenticated.register(collection: IncomeSourceController())
    try authenticated.register(collection: BaselineController())
    try authenticated.grouped(RoleGuard(.admin)).register(collection: AdminController())
}
