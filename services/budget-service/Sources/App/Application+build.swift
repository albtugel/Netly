import Foundation
import Hummingbird
import JWTKit
import Logging
import PostgresNIO

let serviceName = "netly-budget"

/// A logger whose level comes from the handler installed by `bootstrapLogging`.
func makeLogger() -> Logger {
    Logger(label: serviceName)
}

func buildApplication(configuration: AppConfiguration) async throws -> some ApplicationProtocol {
    let logger = makeLogger()
    let keys = await JWTKeyCollection.hmac(secret: configuration.jwtSecret)

    // Unique per process, so that the change listener can tell this process's writes from the others'.
    let applicationName = "\(serviceName)-\(UUID().uuidString.prefix(8))"
    var database = configuration.database
    database.options.additionalStartupParameters.append(("application_name", applicationName))
    let postgres = PostgresClient(configuration: database, backgroundLogger: logger)
    let metrics = MetricsRegistry()
    let summaryCache = SummaryCache(ttl: configuration.summaryCacheTTL, metrics: metrics, logger: logger)

    var app = Application(
        router: buildRouter(
            keys: keys,
            repositories: .postgres(client: postgres, logger: logger),
            summaryCache: summaryCache,
            version: configuration.serviceVersion,
            databaseProbe: {
                for try await _ in try await postgres.query("SELECT 1", logger: logger) {}
            },
            metrics: metrics,
            baselineLoader: ProfileService.baselineLoader(baseURL: configuration.profileServiceURL),
            logger: logger
        ),
        configuration: .init(
            address: .hostname(configuration.hostname, port: configuration.port),
            serverName: serviceName
        ),
        logger: logger
    )
    app.addServices(postgres)
    // Its own service, not part of start-up: a slow database must not hold the server back.
    app.addServices(SummaryChangeListener(client: postgres, cache: summaryCache, applicationName: applicationName, logger: logger))
    app.beforeServerStarts { [logger] in
        try await postgres.logConnection(to: configuration.database, logger: logger)
        try await BudgetMigrations.verify(client: postgres, logger: logger)
    }
    return app
}

func buildRouter(
    keys: JWTKeyCollection,
    repositories: Repositories,
    clock: @escaping @Sendable () -> Date = { Date() },
    summaryCacheTTL: TimeInterval = SummaryCache.defaultTTL,
    summaryCache: SummaryCache? = nil,
    version: String = AppConfiguration.defaultServiceVersion,
    summaryComputeTimeout: Duration = SummaryController.defaultComputeTimeout,
    databaseProbe: @escaping DatabaseProbe = {},
    healthTimeout: Duration = HealthResponse.defaultDatabaseTimeout,
    metrics: MetricsRegistry = MetricsRegistry(),
    baselineLoader: @escaping BaselineLoader = { _ in throw ProfileServiceError(description: "no baseline loader is configured") },
    logger: Logger = makeLogger()
) -> Router<BudgetRequestContext> {
    let router = Router(context: BudgetRequestContext.self)
    router.add(middleware: RequestObservabilityMiddleware(metrics: metrics))
    router.add(middleware: APIErrorMiddleware())

    router.get { _, _ in ServiceInfo(service: serviceName, health: "/health", version: version) }
    router.get("health") { _, context in
        await HealthResponse.check(service: serviceName, probe: databaseProbe, timeout: healthTimeout, logger: context.logger)
    }
    router.get("metrics") { _, _ in
        Response(
            status: .ok,
            headers: [.contentType: MetricsRegistry.contentType],
            body: ResponseBody(byteBuffer: ByteBuffer(string: metrics.render()))
        )
    }

    let api = router.group("api/v1")
        .add(middleware: JWTAuthenticator(keys: keys))
    let summaryCache = summaryCache ?? SummaryCache(ttl: summaryCacheTTL, clock: clock, metrics: metrics, logger: logger)
    ResourceController(repository: repositories.subscriptions, clock: clock, summaryCache: summaryCache).addRoutes(to: api)
    ResourceController(repository: repositories.debts, clock: clock, summaryCache: summaryCache).addRoutes(to: api)
    ResourceController(repository: repositories.goals, clock: clock, summaryCache: summaryCache).addRoutes(to: api)
    GoalContributionController(repository: repositories.goalContributions, clock: clock, summaryCache: summaryCache).addRoutes(to: api)
    SummaryController(
        repositories: repositories, cache: summaryCache, clock: clock, loadBaseline: baselineLoader, computeTimeout: summaryComputeTimeout
    )
    .addRoutes(to: api)

    return router
}
