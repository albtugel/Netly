import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

private func demand(_ goalId: String, priority: Int = 5, date: String = "2027-01-01", required: Decimal) -> GoalDemand {
    GoalDemand(goalId: goalId, name: goalId, priority: priority, targetDate: CalendarDate(date)!, required: required)
}

@Suite struct BudgetDistributionTests {
    private let demands = [demand("low", priority: 1, required: 100), demand("high", priority: 9, required: 200)]

    @Test func enoughMoneyFundsEveryGoalByPriority() {
        let result = BudgetDistribution(freeBalance: 500, demands: demands)
        #expect(result.goalFunding.map(\.goalId) == ["high", "low"])
        #expect(result.goalFunding.map(\.allocated) == [200, 100])
        #expect(result.goalFunding.map(\.isFunded) == [true, true])
        #expect(result.deficit == 0)
        #expect(result.status == .balanced)
    }

    @Test func theLastGoalIsFundedPartly() {
        let result = BudgetDistribution(freeBalance: 250, demands: demands)
        #expect(result.goalFunding.map(\.allocated) == [200, 50])
        #expect(result.goalFunding.map(\.isFunded) == [true, false])
        #expect(result.deficit == 50)
        #expect(result.status == .deficit)
    }

    @Test(arguments: [(Decimal(0), Decimal(300)), (Decimal(-100), Decimal(400))])
    func noMoneyFundsNothing(freeBalance: Decimal, deficit: Decimal) {
        let result = BudgetDistribution(freeBalance: freeBalance, demands: demands)
        #expect(result.goalFunding.map(\.allocated) == [0, 0])
        #expect(result.goalFunding.map(\.isFunded) == [false, false])
        #expect(result.deficit == deficit)
    }

    @Test func equalPrioritiesGoByNearerDateThenId() {
        let result = BudgetDistribution(
            freeBalance: 1,
            demands: [demand("c", date: "2027-02-01", required: 1), demand("b", required: 1), demand("a", date: "2027-02-01", required: 1)])
        #expect(result.goalFunding.map(\.goalId) == ["b", "a", "c"])
    }

    @Test func goalsThatNeedNothingAreLeftOutAndAShortfallWithoutGoalsIsStillADeficit() {
        #expect(BudgetDistribution(freeBalance: 10, demands: [demand("done", required: 0)]).goalFunding.isEmpty)
        #expect(BudgetDistribution(freeBalance: 10, demands: []).status == .balanced)
        #expect(BudgetDistribution(freeBalance: -10, demands: []).deficit == 10)
    }
}

/// A Profile Service whose answer the test sets; `nil` means it is unavailable.
private actor StubProfile {
    var baseline: Baseline?
    private(set) var tokens: [String] = []

    init(_ baseline: Baseline?) {
        self.baseline = baseline
    }

    func set(_ baseline: Baseline?) {
        self.baseline = baseline
    }

    func load(token: String) throws -> Baseline {
        tokens.append(token)
        guard let baseline else { throw ProfileServiceError(description: "down") }
        return baseline
    }
}

private func application(profile: StubProfile) async -> some ApplicationProtocol {
    let clock: @Sendable () -> Date = { TestSupport.now }
    let router = buildRouter(
        keys: await TestSupport.keys(),
        repositories: .inMemory(clock: clock),
        clock: clock,
        baselineLoader: { try await profile.load(token: $0) }
    )
    return Application(router: router)
}

private func getSummary(_ api: APIClient) async throws -> (body: SummaryResponse, cache: String?, json: String) {
    let response = try await api.send(.get, "/api/v1/summary")
    #expect(response.status == .ok)
    return (
        try TestSupport.decode(SummaryResponse.self, from: response), response.headers[SummaryController.cacheHeader],
        String(buffer: response.body)
    )
}

@Suite struct SummaryBudgetTests {
    private let baseline = Baseline(incomeGuaranteed: 1000, incomeExpected: 1200, essentialExpenses: 500)

    @Test func summarySetsTheCommitmentsAgainstTheGuaranteedIncome() async throws {
        let profile = StubProfile(baseline)
        let token = try await TestSupport.token()
        try await application(profile: profile).test(.router) { client in
            let api = APIClient(client: client, token: token)
            _ = try await api.send(
                .post, "/api/v1/subscriptions", json: #"{"name": "Gym", "price": 100, "billingCycle": "monthly", "nextChargeDate": "2026-10-15"}"#)
            _ = try await api.send(.post, "/api/v1/debts", json: #"{"creditor": "Bank", "amount": 300, "dueDate": "2026-12-26"}"#)
            _ = try await api.send(
                .post, "/api/v1/goals", json: #"{"name": "Laptop", "targetAmount": 4800, "targetDate": "2027-09-26", "priority": 8}"#)

            let summary = try await getSummary(api).body
            #expect(summary.commitments.totalMonthlyCommitments == 600)
            #expect(summary.budget.baseline == baseline)
            #expect(summary.budget.freeBalance == 300)
            #expect(summary.budget.goalFunding?.map(\.allocated) == [300])
            #expect(summary.budget.goalFunding?.map(\.required) == [400])
            #expect(summary.budget.deficit == 100)
            #expect(summary.budget.budgetStatus == .deficit)
        }
        #expect(await profile.tokens == [token])
    }

    @Test func unavailableProfileStillAnswersAndIsNotRemembered() async throws {
        let profile = StubProfile(nil)
        let token = try await TestSupport.token()
        try await application(profile: profile).test(.router) { client in
            let api = APIClient(client: client, token: token)
            let down = try await getSummary(api)
            #expect(down.body.budget.budgetStatus == .unknown)
            #expect(down.body.commitments.totalMonthlyCommitments == 0)
            #expect(down.body.budget.upcoming.isEmpty)
            for field in ["baseline", "freeBalance", "goalFunding", "deficit"] {
                #expect(!down.json.contains("\"\(field)\""), "\(field) must be absent")
            }

            await profile.set(baseline)
            let up = try await getSummary(api)
            #expect(up.cache == "HIT")
            #expect(up.body.budget.budgetStatus == .balanced)
            #expect(up.body.budget.freeBalance == 500)
        }
    }

    @Test func incomeChangeShowsAtOnceOnACacheHit() async throws {
        let profile = StubProfile(baseline)
        let token = try await TestSupport.token()
        try await application(profile: profile).test(.router) { client in
            let api = APIClient(client: client, token: token)
            #expect(try await getSummary(api).body.budget.freeBalance == 500)
            await profile.set(Baseline(incomeGuaranteed: 2000, incomeExpected: 2000, essentialExpenses: 500))
            let second = try await getSummary(api)
            #expect(second.cache == "HIT")
            #expect(second.body.budget.freeBalance == 1500)
        }
    }

    @Test func upcomingHoldsTodayToSevenDaysAheadByDate() async throws {
        let token = try await TestSupport.token()
        try await application(profile: StubProfile(nil)).test(.router) { client in
            let api = APIClient(client: client, token: token)
            for (name, date) in [("today", "2026-09-26"), ("yesterday", "2026-09-25"), ("eighth", "2026-10-04")] {
                _ = try await api.send(
                    .post, "/api/v1/subscriptions", json: #"{"name": "\#(name)", "price": 5, "billingCycle": "yearly", "nextChargeDate": "\#(date)"}"#)
            }
            _ = try await api.send(.post, "/api/v1/debts", json: #"{"creditor": "seventh", "amount": 300, "dueDate": "2026-10-03"}"#)

            let upcoming = try await getSummary(api).body.budget.upcoming
            #expect(upcoming.map(\.name) == ["today", "seventh"])
            #expect(upcoming.map(\.kind) == [.subscription, .debt])
            #expect(upcoming.map(\.amount) == [5, 300])
            #expect(upcoming.map(\.date.description) == ["2026-09-26", "2026-10-03"])
        }
    }
}

/// The real loader against a local server standing in for Profile Service.
@Suite struct ProfileServiceLoaderTests {
    /// Answers only the expected headers with 200, so a loader that drops one fails.
    private func profileServer(delay: Duration = .zero) -> some ApplicationProtocol {
        let router = Router()
        router.get("api/v1/users/me/baseline") { request, _ -> Response in
            try await Task.sleep(for: delay)
            guard request.headers[.authorization] == "Bearer the-token", request.headers[.init("X-Request-ID")!] == "req-1" else {
                return Response(status: .unauthorized)
            }
            return Response(
                status: .ok,
                body: ResponseBody(
                    byteBuffer: ByteBuffer(string: #"{"incomeGuaranteed": 1000.5, "incomeExpected": 1200, "essentialExpenses": 0.01}"#)))
        }
        return Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)))
    }

    private func load(port: Int, token: String = "the-token", timeout: Duration = ProfileService.defaultTimeout) async throws -> Baseline {
        let loader = ProfileService.baselineLoader(baseURL: URL(string: "http://localhost:\(port)")!, timeout: timeout)
        return try await RequestLogContext.$requestID.withValue("req-1") { try await loader(token) }
    }

    @Test func forwardsTheTokenAndTheRequestIDAndRejectsAnythingButOK() async throws {
        try await profileServer().test(.live) { client in
            let port = try #require(client.port)
            #expect(
                try await load(port: port)
                    == Baseline(
                        incomeGuaranteed: Decimal(string: "1000.5")!, incomeExpected: 1200, essentialExpenses: Decimal(string: "0.01")!))
            await #expect(throws: ProfileServiceError.self) { try await load(port: port, token: "another") }
        }
    }

    @Test func slowAnswerTimesOut() async throws {
        try await profileServer(delay: .seconds(2)).test(.live) { client in
            let port = try #require(client.port)
            let started = ContinuousClock.now
            await #expect(throws: ProfileServiceError.self) { try await load(port: port, timeout: .milliseconds(200)) }
            #expect(ContinuousClock.now - started < .seconds(1.5))
        }
    }

    @Test func refusedConnectionThrows() async throws {
        // Port 1 is privileged and unused, so nothing listens there.
        await #expect(throws: URLError.self) { try await load(port: 1) }
    }
}
