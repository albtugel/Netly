import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdAuth
import Logging

/// What the user has to pay every month: subscriptions, debts and the savings goals' required contributions.
struct CommitmentsSummary: ResponseCodable, Equatable {
    struct Counts: Codable, Equatable, Sendable {
        let subscriptions: Int
        let debts: Int
        /// Active goals only; the others require nothing.
        let goals: Int
    }

    let subscriptionsMonthly: Decimal
    let debtsMonthly: Decimal
    let goalsRequiredMonthly: Decimal
    let totalMonthlyCommitments: Decimal
    let counts: Counts
    let computedAt: Date

    /// Cached with the figures, because they come from the same reads; not part of this type's JSON.
    var goalDemands: [GoalDemand] = []
    /// Every subscription and debt; the 7-day window is applied when answering, so a cached list survives midnight.
    var payments: [UpcomingPayment] = []

    private enum CodingKeys: String, CodingKey {
        case subscriptionsMonthly, debtsMonthly, goalsRequiredMonthly, totalMonthlyCommitments, counts, computedAt
    }
}

/// The body of `GET /api/v1/summary`: the commitments and what follows from the income, as one flat JSON object.
struct SummaryResponse: ResponseCodable, Equatable {
    /// The fields that need the income are absent when `budgetStatus` is `unknown`.
    struct Budget: Codable, Equatable, Sendable {
        let budgetStatus: BudgetStatus
        var baseline: Baseline?
        /// Guaranteed income minus essential expenses, subscriptions and debts; negative when those exceed the income.
        var freeBalance: Decimal?
        var goalFunding: [GoalFunding]?
        var deficit: Decimal?
        let upcoming: [UpcomingPayment]
    }

    let commitments: CommitmentsSummary
    let budget: Budget

    init(_ commitments: CommitmentsSummary, baseline: Baseline?, now: Date) {
        self.commitments = commitments
        let upcoming = UpcomingPayment.due(commitments.payments, now: now)
        guard let baseline else {
            budget = Budget(budgetStatus: .unknown, upcoming: upcoming)
            return
        }
        let freeBalance =
            baseline.incomeGuaranteed - baseline.essentialExpenses - commitments.subscriptionsMonthly - commitments.debtsMonthly
        let distribution = BudgetDistribution(freeBalance: freeBalance, demands: commitments.goalDemands)
        budget = Budget(
            budgetStatus: distribution.status,
            baseline: baseline,
            freeBalance: freeBalance,
            goalFunding: distribution.goalFunding,
            deficit: distribution.deficit,
            upcoming: upcoming
        )
    }

    init(from decoder: any Decoder) throws {
        commitments = try CommitmentsSummary(from: decoder)
        budget = try Budget(from: decoder)
    }

    func encode(to encoder: any Encoder) throws {
        try commitments.encode(to: encoder)
        try budget.encode(to: encoder)
    }
}

/// `GET /api/v1/summary`: the monthly commitments, computed from three reads and cached per user,
/// set against the income that Profile Service reports on every request.
struct SummaryController: Sendable {
    static let cacheHeader = HTTPField.Name("X-Cache")!
    static let defaultComputeTimeout = Duration.seconds(5)

    let repositories: Repositories
    let cache: SummaryCache
    let clock: @Sendable () -> Date
    let loadBaseline: BaselineLoader
    /// How long a computation may take. A database that is down makes the pool wait for a connection
    /// instead of failing, so without this limit a cache miss would hang until the client gives up.
    var computeTimeout = SummaryController.defaultComputeTimeout

    func addRoutes(to api: RouterGroup<BudgetRequestContext>) {
        api.get("summary", use: show)
    }

    /// The `X-Cache` response header tells whether the commitments came from the cache (`HIT`) or were computed (`MISS`).
    /// The baseline is never cached: this service cannot know when the user edits their income.
    @Sendable func show(_ request: Request, context: BudgetRequestContext) async throws -> EditedResponse<SummaryResponse> {
        let userID = try context.requireIdentity().id
        // The authenticator has already rejected a request without a bearer token.
        let token = request.headers.bearer?.token ?? ""
        async let baseline = baseline(token: token, logger: context.logger)
        let (summary, isHit) = try await cache.summary(for: userID) {
            try await withTimeout(
                computeTimeout,
                throwing: APIError.serviceUnavailable("The summary could not be computed in time; try again later")
            ) { try await compute(for: userID) }
        }
        let response = SummaryResponse(summary, baseline: await baseline, now: clock())
        return EditedResponse(headers: [Self.cacheHeader: isHit ? "HIT" : "MISS"], response: response)
    }

    /// Profile Service is a soft dependency: without it the commitments are still worth answering.
    private func baseline(token: String, logger: Logger) async -> Baseline? {
        do {
            return try await loadBaseline(token)
        } catch {
            logger.warning("profile baseline is unavailable", metadata: ["reason": "\(String(reflecting: error))"])
            return nil
        }
    }

    private func compute(for userID: UUID) async throws -> CommitmentsSummary {
        let now = clock()
        let today = CalendarDate(now)
        let subscriptions = try await Self.all(repositories.subscriptions, userID: userID)
        let debts = try await Self.all(repositories.debts, userID: userID)
        let activeGoals = try await Self.all(
            repositories.goals,
            userID: userID,
            filters: GoalFields.listFilters.map { AppliedFilter(filter: $0, value: GoalStatus.active.rawValue) }
        )

        let subscriptionsMonthly =
            subscriptions
            .map { MonthlyEquivalent.subscriptionCost(price: $0.fields.price, cycle: $0.fields.billingCycle) }
            .reduce(0, +)
        let debtsMonthly =
            debts
            .map { MonthlyEquivalent.installment(amount: $0.fields.amount, from: today, until: $0.fields.dueDate) }
            .reduce(0, +)
        let goalsRequiredMonthly =
            activeGoals
            .map { $0.fields.requiredMonthlyContribution(today: today) }
            .reduce(0, +)
        return CommitmentsSummary(
            subscriptionsMonthly: subscriptionsMonthly,
            debtsMonthly: debtsMonthly,
            goalsRequiredMonthly: goalsRequiredMonthly,
            totalMonthlyCommitments: subscriptionsMonthly + debtsMonthly + goalsRequiredMonthly,
            counts: .init(subscriptions: subscriptions.count, debts: debts.count, goals: activeGoals.count),
            computedAt: now,
            goalDemands: activeGoals.map { goal in
                GoalDemand(
                    goalId: goal.id.uuidString.lowercased(),
                    name: goal.fields.name,
                    priority: goal.fields.priority,
                    targetDate: goal.fields.targetDate,
                    required: goal.fields.requiredMonthlyContribution(today: today)
                )
            },
            payments: subscriptions.map { subscription in
                UpcomingPayment(
                    kind: .subscription,
                    id: subscription.id.uuidString.lowercased(),
                    name: subscription.fields.name,
                    date: subscription.fields.nextChargeDate,
                    amount: subscription.fields.price
                )
            }
                + debts.map { debt in
                    UpcomingPayment(
                        kind: .debt,
                        id: debt.id.uuidString.lowercased(),
                        name: debt.fields.creditor,
                        date: debt.fields.dueDate,
                        amount: debt.fields.amount
                    )
                }
        )
    }

    /// Every record of the user, read page by page.
    private static func all<Fields: ResourceFields>(
        _ repository: any RecordRepository<Fields>,
        userID: UUID,
        filters: [AppliedFilter<Fields>] = []
    ) async throws -> [Record<Fields>] {
        var records: [Record<Fields>] = []
        while true {
            let page = try await repository.list(userID: userID, filters: filters, limit: Pagination.maximumLimit, offset: records.count)
            records += page.records
            if page.records.isEmpty || records.count >= page.total {
                return records
            }
        }
    }
}
