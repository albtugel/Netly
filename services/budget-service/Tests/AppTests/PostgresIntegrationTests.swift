import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import PostgresNIO
import Testing

@testable import App

private let postgresTestConfiguration = (try? PostgresClient.Configuration.fromEnvironment(ProcessInfo.processInfo.environment))
    .flatMap { $0.database?.hasSuffix("_test") == true ? $0 : nil }

/// Runs the HTTP API against a real database. Enabled only when the `DB_*` variables are set, e.g.
/// `set -a && . ../../.env && set +a && DB_NAME=netly_budget_test swift test`.
@Suite(.enabled(if: postgresTestConfiguration != nil), .serialized)
struct PostgresIntegrationTests {
    /// A running client on a fully migrated database.
    private func withMigratedClient(_ body: (PostgresClient, Logger) async throws -> Void) async throws {
        let logger = Logger(label: "postgres-tests")
        let client = PostgresClient(configuration: postgresTestConfiguration!, backgroundLogger: logger)
        let running = Task { await client.run() }
        defer { running.cancel() }
        try await BudgetMigrations.apply(client: client, logger: logger)
        try await client.query("TRUNCATE subscriptions, debts, goals, goal_contributions")
        try await body(client, logger)
    }

    private func withPostgresAPI(_ body: @escaping @Sendable (any TestClientProtocol) async throws -> Void) async throws {
        try await withMigratedClient { client, logger in
            let router = buildRouter(
                keys: await TestSupport.keys(),
                repositories: .postgres(client: client, logger: logger),
                clock: { TestSupport.now }
            )
            try await Application(router: router).test(.router) { client in
                try await body(client)
            }
        }
    }

    private func indexExists(_ name: String, client: PostgresClient) async throws -> Bool {
        let rows = try await client.query("SELECT count(*) FROM pg_indexes WHERE indexname = \(name)")
        for try await count in rows.decode(Int.self) {
            return count == 1
        }
        return false
    }

    private func startedApplication() async throws -> some ApplicationProtocol {
        try await buildApplication(
            configuration: AppConfiguration(
                hostname: "127.0.0.1",
                port: 0,
                jwtSecret: TestSupport.secret,
                database: postgresTestConfiguration!,
                serviceVersion: "test-release"
            )
        )
    }

    @Test func applicationConnectsOnStartUp() async throws {
        try await withMigratedClient { _, _ in }
        try await startedApplication().test(.router) { client in
            let response = try await client.execute(uri: "/health", method: .get)
            #expect(response.status == .ok)
            let root = try await client.execute(uri: "/", method: .get)
            #expect(try JSONDecoder().decode(ServiceInfo.self, from: root.body).version == "test-release")
        }
    }

    /// Polls until `condition` holds, for what happens on another connection.
    private func eventually(_ what: Comment, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out: \(what)")
    }

    private struct NotCached: Error {}

    /// A miss computes, and a computation that throws stores nothing, so asking does not change the cache.
    private func isCached(_ userID: UUID, in cache: SummaryCache) async -> Bool {
        (try? await cache.summary(for: userID) { throw NotCached() })?.isHit == true
    }

    private func store(_ userID: UUID, in cache: SummaryCache) async throws {
        _ = try await cache.summary(for: userID) { TestSupport.emptyCommitments }
    }

    private func insertDebt(of userID: UUID, client: PostgresClient) async throws {
        try await client.query(
            "INSERT INTO debts (id, user_id, creditor, amount, due_date) VALUES (\(UUID()), \(userID), 'Bank', 100, '2027-01-01')")
    }

    private func client(named applicationName: String) -> PostgresClient {
        var configuration = postgresTestConfiguration!
        configuration.options.additionalStartupParameters = [("application_name", applicationName)]
        return PostgresClient(configuration: configuration, backgroundLogger: Logger(label: applicationName))
    }

    @Test func listenerDropsEntriesChangedElsewhereIgnoresItsOwnEchoAndClearsOnReconnect() async throws {
        try await withMigratedClient { elsewhere, logger in
            let name = "listener-test"
            let own = client(named: name)
            let running = Task { await own.run() }
            defer { running.cancel() }
            let cache = SummaryCache()
            let ownUser = UUID()
            let otherUser = UUID()
            // Nobody has stored anything yet: the entry disappearing means the listener is listening.
            try await store(ownUser, in: cache)
            let listener = SummaryChangeListener(client: own, cache: cache, applicationName: name, logger: logger, retryDelay: .milliseconds(50))
            let listening = Task { try await listener.run() }
            defer { listening.cancel() }
            try await eventually("listening") { await !isCached(ownUser, in: cache) }

            try await store(ownUser, in: cache)
            try await store(otherUser, in: cache)
            // Notifications arrive in commit order, so once the second is applied the echo of the first has been seen.
            try await insertDebt(of: ownUser, client: own)
            try await insertDebt(of: otherUser, client: elsewhere)
            try await eventually("a write elsewhere drops the entry") { await !isCached(otherUser, in: cache) }
            #expect(await isCached(ownUser, in: cache))

            try await elsewhere.query("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = \(name)")
            try await eventually("cleared after reconnecting") { await !isCached(ownUser, in: cache) }
            try await store(otherUser, in: cache)
            try await eventually("listening again") {
                try await insertDebt(of: otherUser, client: elsewhere)
                return await !isCached(otherUser, in: cache)
            }
        }
    }

    @Test func writeThroughOneApplicationIsVisibleThroughTheOther() async throws {
        try await withMigratedClient { postgres, _ in
            let token = try await TestSupport.token()
            let first = try await startedApplication()
            let second = try await startedApplication()
            try await first.test(.router) { firstClient in
                try await second.test(.router) { secondClient in
                    let writer = APIClient(client: firstClient, token: token)
                    let reader = APIClient(client: secondClient, token: token)
                    try await eventually("both applications listen") {
                        let rows = try await postgres.query(
                            "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND query LIKE 'LISTEN%'")
                        for try await count in rows.decode(Int.self) {
                            return count == 2
                        }
                        return false
                    }
                    try await eventually("the second application caches") {
                        try await reader.send(.get, "/api/v1/summary").headers[SummaryController.cacheHeader] == "HIT"
                    }

                    let debt = #"{"creditor": "Bank", "amount": 1200, "dueDate": "2027-01-15"}"#
                    #expect(try await writer.send(.post, "/api/v1/debts", json: debt).status == .created)
                    try await eventually("the second application sees the debt") {
                        try TestSupport.decode(CommitmentsSummary.self, from: try await reader.send(.get, "/api/v1/summary")).counts.debts == 1
                    }
                }
            }
        }
    }

    /// After a rollback of the service the database is ahead of the code.
    @Test func unknownNewerMigrationDoesNotStopStartUp() async throws {
        try await withMigratedClient { client, logger in
            try await client.query(#"INSERT INTO _hb_pg_migrations ("name", "group") VALUES ('999_from_a_newer_release', '_default')"#)
            do {
                try await BudgetMigrations.verify(client: client, logger: logger)
                try await BudgetMigrations.apply(client: client, logger: logger)
            } catch {
                Issue.record("\(error)")
            }
            try await client.query("DELETE FROM _hb_pg_migrations WHERE name = '999_from_a_newer_release'")
        }
    }

    private func triggerCount(client: PostgresClient) async throws -> Int {
        let rows = try await client.query("SELECT count(*) FROM pg_trigger WHERE tgname LIKE '%_summary_changed'")
        for try await count in rows.decode(Int.self) {
            return count
        }
        return 0
    }

    @Test func rollbackRevertsOnlyTheNewestMigration() async throws {
        try await withMigratedClient { client, logger in
            #expect(try await triggerCount(client: client) == 3)

            try await BudgetMigrations.revertLatest(client: client, logger: logger)
            let revertedCount = try await triggerCount(client: client)
            let previousMigrationIndex = try await indexExists("goals_user_status_idx", client: client)
            #expect(revertedCount == 0)
            #expect(previousMigrationIndex)

            try await BudgetMigrations.apply(client: client, logger: logger)
            #expect(try await triggerCount(client: client) == 3)
        }
    }

    @Test func subscriptionRoundTripKeepsExactValues() async throws {
        let token = try await TestSupport.token()
        let strangerToken = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            let body = #"{"name": "Spotify", "price": 4.99, "billingCycle": "monthly", "nextChargeDate": "2026-10-01"}"#
            let created = try TestSupport.decode(SubscriptionFields.Response.self, from: try await api.send(.post, "/api/v1/subscriptions", json: body))
            #expect(created.price == Decimal(string: "4.99"))
            #expect(created.nextChargeDate.description == "2026-10-01")

            let fetched = try TestSupport.decode(SubscriptionFields.Response.self, from: try await api.send(.get, "/api/v1/subscriptions/\(created.id)"))
            #expect(fetched == created)

            let foreign = try await APIClient(client: client, token: strangerToken).send(.get, "/api/v1/subscriptions/\(created.id)")
            #expect(foreign.status == .notFound)

            let patched = try TestSupport.decode(
                SubscriptionFields.Response.self,
                from: try await api.send(.patch, "/api/v1/subscriptions/\(created.id)", json: #"{"billingCycle": "yearly", "price": 59.88}"#)
            )
            #expect(patched.monthlyCost == Decimal(string: "4.99"))
            #expect(patched.updatedAt >= created.updatedAt)

            #expect(try await api.send(.delete, "/api/v1/subscriptions/\(created.id)").status == .noContent)
            #expect(try await api.send(.delete, "/api/v1/subscriptions/\(created.id)").status == .notFound)
        }
    }

    @Test func summaryAddsUpTheUsersActiveCommitmentsInPostgres() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            _ = try await api.send(
                .post, "/api/v1/subscriptions", json: #"{"name": "Netflix", "price": 119.88, "billingCycle": "yearly", "nextChargeDate": "2026-10-15"}"#)
            _ = try await api.send(.post, "/api/v1/debts", json: #"{"creditor": "Bank", "amount": 1200, "dueDate": "2026-12-26"}"#)
            _ = try await api.send(
                .post, "/api/v1/goals", json: #"{"name": "Laptop", "targetAmount": 1500, "savedAmount": 300, "targetDate": "2027-09-26", "priority": 8}"#)
            _ = try await api.send(
                .post, "/api/v1/goals", json: #"{"name": "Old", "targetAmount": 500, "targetDate": "2027-09-26", "priority": 1, "status": "archived"}"#)

            let response = try await api.send(.get, "/api/v1/summary")
            #expect(response.status == .ok)
            let summary = try TestSupport.decode(CommitmentsSummary.self, from: response)
            #expect(summary.totalMonthlyCommitments == Decimal(string: "509.99"))
            #expect(summary.counts == .init(subscriptions: 1, debts: 1, goals: 1))
        }
    }

    @Test func listPagesAndCountsPerUser() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            for creditor in ["A", "B", "C"] {
                let body = #"{"creditor": "\#(creditor)", "amount": 100.5, "dueDate": "2027-01-15"}"#
                #expect(try await api.send(.post, "/api/v1/debts", json: body).status == .created)
            }
            let page = try TestSupport.decode(Page<DebtFields.Response>.self, from: try await api.send(.get, "/api/v1/debts?limit=2&offset=2"))
            #expect(page.total == 3)
            #expect(page.items.map(\.creditor) == ["C"])
            #expect(page.items.first?.amount == Decimal(string: "100.5"))
        }
    }

    @Test func goalRoundTrip() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            let body = #"{"name": "Laptop", "targetAmount": 1500, "savedAmount": 300.25, "targetDate": "2027-09-26", "priority": 8}"#
            let goal = try TestSupport.decode(GoalFields.Response.self, from: try await api.send(.post, "/api/v1/goals", json: body))
            #expect(goal.status == .active)
            #expect(goal.savedAmount == Decimal(string: "300.25"))

            let completed = try TestSupport.decode(
                GoalFields.Response.self,
                from: try await api.send(.patch, "/api/v1/goals/\(goal.id)", json: #"{"status": "completed", "savedAmount": 1500}"#)
            )
            #expect(completed.status == .completed)
            #expect(completed.priority == 8)
            #expect(completed.requiredMonthlyContribution == 0)
        }
    }

    @Test func goalListFiltersByStatus() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            for (name, status) in [("Laptop", "active"), ("Bike", "completed"), ("Trip", "active")] {
                let body = #"{"name": "\#(name)", "targetAmount": 1000, "targetDate": "2027-09-26", "priority": 5, "status": "\#(status)"}"#
                #expect(try await api.send(.post, "/api/v1/goals", json: body).status == .created)
            }
            let page = try TestSupport.decode(Page<GoalFields.Response>.self, from: try await api.send(.get, "/api/v1/goals?status=active&limit=1&offset=1"))
            #expect(page.total == 2)
            #expect(page.items.map(\.name) == ["Trip"])
        }
    }

    @Test func sqlInjectionPayloadIsStoredAsPlainText() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            let payload = "x'); DROP TABLE subscriptions; --"
            let body = #"{"name": "\#(payload)", "price": 1, "billingCycle": "monthly", "nextChargeDate": "2026-10-01"}"#
            let created = try TestSupport.decode(SubscriptionFields.Response.self, from: try await api.send(.post, "/api/v1/subscriptions", json: body))
            #expect(created.name == payload)

            let page = try TestSupport.decode(Page<SubscriptionFields.Response>.self, from: try await api.send(.get, "/api/v1/subscriptions"))
            #expect(page.items.map(\.name) == [payload])

            let filtered = try await api.send(.get, "/api/v1/goals?status=active%27%20OR%20%271%27=%271")
            #expect(filtered.status == .unprocessableContent)
            #expect(try TestSupport.errorBody(from: filtered).details.map(\.code) == ["invalid_value"])
        }
    }

    @Test func duplicateSubscriptionNameIsAConflict() async throws {
        let token = try await TestSupport.token()
        try await withPostgresAPI { client in
            let api = APIClient(client: client, token: token)
            let netflix = #"{"name": "Netflix", "price": 9.99, "billingCycle": "monthly", "nextChargeDate": "2026-10-01"}"#
            #expect(try await api.send(.post, "/api/v1/subscriptions", json: netflix).status == .created)

            let duplicate = try await api.send(.post, "/api/v1/subscriptions", json: netflix.replacingOccurrences(of: "Netflix", with: "netflix"))
            #expect(duplicate.status == .conflict)
            #expect(try TestSupport.errorBody(from: duplicate).code == "conflict")

            let spotify = #"{"name": "Spotify", "price": 4.99, "billingCycle": "monthly", "nextChargeDate": "2026-10-01"}"#
            let other = try TestSupport.decode(SubscriptionFields.Response.self, from: try await api.send(.post, "/api/v1/subscriptions", json: spotify))
            let renamed = try await api.send(.patch, "/api/v1/subscriptions/\(other.id)", json: #"{"name": "NETFLIX"}"#)
            #expect(renamed.status == .conflict)

            let strangerAPI = APIClient(client: client, token: try await TestSupport.token())
            #expect(try await strangerAPI.send(.post, "/api/v1/subscriptions", json: netflix).status == .created)
        }
    }

    /// The transactional scenario: step 1 inserts the contribution, step 2 raises `goals.saved_amount`.
    /// When step 2 breaks the target constraint, step 1 must be rolled back as well.
    @Test func contributionPastTargetRollsBackBothSteps() async throws {
        let ownerID = UUID()
        let token = try await TestSupport.token(userID: ownerID)
        let goalBody = #"{"name": "Laptop", "targetAmount": 1500, "savedAmount": 300, "targetDate": "2027-09-26", "priority": 8}"#
        try await withMigratedClient { postgres, logger in
            let router = buildRouter(
                keys: await TestSupport.keys(),
                repositories: .postgres(client: postgres, logger: logger),
                clock: { TestSupport.now }
            )
            try await Application(router: router).test(.router) { client in
                let api = APIClient(client: client, token: token)
                let goal = try TestSupport.decode(GoalFields.Response.self, from: try await api.send(.post, "/api/v1/goals", json: goalBody))

                let accepted = try await api.send(.post, "/api/v1/goals/\(goal.id)/contributions", json: #"{"amount": 200.5}"#)
                #expect(accepted.status == .created)
                #expect(try TestSupport.decode(GoalContribution.CreatedResponse.self, from: accepted).goal.savedAmount == Decimal(string: "500.5"))

                let rejected = try await api.send(.post, "/api/v1/goals/\(goal.id)/contributions", json: #"{"amount": 1000}"#)
                #expect(try TestSupport.errorBody(from: rejected).details.map(\.code) == ["exceeds_target"])

                let after = try TestSupport.decode(GoalFields.Response.self, from: try await api.send(.get, "/api/v1/goals/\(goal.id)"))
                #expect(after.savedAmount == Decimal(string: "500.5"))

                let list = try #require(
                    try await PostgresGoalContributionRepository(client: postgres, logger: logger)
                        .list(goalID: UUID(uuidString: goal.id)!, userID: ownerID, limit: 50, offset: 0))
                #expect(list.total == 1)
                #expect(list.records.map(\.amount) == [Decimal(string: "200.5")!])
                let strangerList = try await PostgresGoalContributionRepository(client: postgres, logger: logger)
                    .list(goalID: UUID(uuidString: goal.id)!, userID: UUID(), limit: 50, offset: 0)
                #expect(strangerList == nil)

                #expect(try await api.send(.delete, "/api/v1/goals/\(goal.id)").status == .noContent)
                let orphans = try await postgres.query(
                    "SELECT count(*) FROM goal_contributions WHERE goal_id = \(UUID(uuidString: goal.id)!)"
                )
                for try await count in orphans.decode(Int.self) {
                    #expect(count == 0)
                }
            }
        }
    }
}
