import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite struct IncomeRulesTests {
    @Test(
        arguments: [
            (PayPeriod.hourly, "10", "20", "866.67"),
            (.daily, "100", "5", "2166.67"),
            (.weekly, "300", nil, "1300"),
            (.monthly, "1500.50", nil, "1500.50"),
            (.fixed, "80", nil, "80"),
        ] as [(PayPeriod, String, String?, String)])
    func monthlyEquivalent(period: PayPeriod, rate: String, units: String?, expected: String) {
        let amount = period.monthlyAmount(rate: Decimal(string: rate)!, unitsPerWeek: units.flatMap { Decimal(string: $0) })
        #expect(amount == Decimal(string: expected))
    }

    @Test(arguments: [
        (#"{"name": " ", "payPeriod": "monthly", "rate": 0}"#, ["name", "rate"], ["blank", "must_be_positive"]),
        (#"{"name": "Job", "payPeriod": "hourly", "rate": 10}"#, ["unitsPerWeek"], ["required"]),
        (#"{"name": "Job", "payPeriod": "daily", "rate": 10, "unitsPerWeek": 8}"#, ["unitsPerWeek"], ["out_of_range"]),
        (#"{"name": "Job", "payPeriod": "monthly", "rate": 10, "unitsPerWeek": 5}"#, ["unitsPerWeek"], ["not_applicable"]),
        (#"{"name": "Job", "payPeriod": "monthly", "rate": 10.005}"#, ["rate"], ["too_precise"]),
        (#"{"name": "Job", "payPeriod": "yearly", "rate": 10}"#, ["payPeriod"], ["invalid_value"]),
        (#"{"payPeriod": "monthly", "rate": 10}"#, ["name"], ["required"]),
        // 60 characters but 120 code points, which is what the database counts.
        ("{\"name\": \"\(String(repeating: "\u{0438}\u{0306}", count: 60))\", \"payPeriod\": \"monthly\", \"rate\": 10}", ["name"], ["too_long"]),
    ])
    func invalidIncomeSourceNamesTheField(json: String, fields: [String], codes: [String]) async throws {
        let token = try await TestSupport.token()
        try await TestSupport.withApp { app in
            var headers = HTTPHeaders.bearer(token)
            headers.contentType = .json
            try await app.testing().test(.POST, "api/v1/income-sources", headers: headers, body: ByteBuffer(string: json)) { response in
                #expect(response.status == .unprocessableEntity)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.details.map(\.field) == fields)
                #expect(failure.details.map(\.code) == codes)
            }
        }
    }

    @Test func negativeExpenseIsRejected() async throws {
        let token = try await TestSupport.token()
        try await TestSupport.withApp { app in
            var headers = HTTPHeaders.bearer(token)
            headers.contentType = .json
            try await app.testing().test(.PUT, "api/v1/expenses", headers: headers, body: ByteBuffer(string: #"{"food": -1}"#)) { response in
                #expect(response.status == .unprocessableEntity)
                let failure = try TestSupport.errorBody(response)
                #expect(failure.details.map(\.code) == ["must_not_be_negative"])
            }
        }
    }

    @Test(arguments: ["income-sources", "expenses", "users/me/baseline"])
    func routesNeedAToken(path: String) async throws {
        try await TestSupport.withApp { app in
            try await app.testing().test(.GET, "api/v1/\(path)") { response in
                #expect(response.status == .unauthorized)
            }
        }
    }
}

/// Income, expenses and the baseline against PostgreSQL; in `AccountTests` because its tests share the tables and run one by one.
extension AccountTests {
    private func send<Body: Decodable>(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String, json: String? = nil, expecting status: HTTPStatus, as type: Body.Type
    ) async throws -> Body {
        var body: Body?
        try await send(app, method, path, token: token, json: json, expecting: status) { body = try $0.content.decode(Body.self) }
        return try #require(body)
    }

    private func send(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String, json: String? = nil, expecting status: HTTPStatus,
        _ check: (TestingHTTPResponse) throws -> Void = { _ in }
    ) async throws {
        var headers = HTTPHeaders.bearer(token)
        headers.contentType = .json
        try await app.testing().test(method, "api/v1/\(path)", headers: headers, body: json.map { ByteBuffer(string: $0) }) { response in
            #expect(response.status == status, "\(method) \(path)")
            try check(response)
        }
    }

    @Test func baselineSeparatesGuaranteedFromExpectedIncome() async throws {
        try await TestSupport.withApp(database: true) { app in
            _ = try await register(app)
            let token = try await login(app).accessToken

            let empty = try await send(app, .GET, "users/me/baseline", token: token, expecting: .ok, as: BaselineController.Baseline.self)
            #expect(empty == .init(incomeGuaranteed: 0, incomeExpected: 0, essentialExpenses: 0))

            let job = try await send(
                app, .POST, "income-sources", token: token, json: #"{"name": "Barista", "payPeriod": "hourly", "rate": 10, "unitsPerWeek": 20}"#,
                expecting: .created, as: IncomeSource.Response.self)
            #expect(job.monthlyAmount == Decimal(string: "866.67"))
            #expect(job.isRegular)
            _ = try await send(
                app, .POST, "income-sources", token: token, json: #"{"name": "Tips", "payPeriod": "fixed", "rate": 100, "isRegular": false}"#,
                expecting: .created, as: IncomeSource.Response.self)
            let expenses = try await send(
                app, .PUT, "expenses", token: token, json: #"{"rent": 300, "food": 150.5}"#, expecting: .ok, as: EssentialExpenses.Response.self)
            #expect(expenses == .init(rent: 300, food: Decimal(string: "150.5")!, utilities: 0, transport: 0, total: Decimal(string: "450.5")!))

            let baseline = try await send(app, .GET, "users/me/baseline", token: token, expecting: .ok, as: BaselineController.Baseline.self)
            #expect(
                baseline
                    == .init(
                        incomeGuaranteed: Decimal(string: "866.67")!, incomeExpected: Decimal(string: "966.67")!, essentialExpenses: Decimal(string: "450.5")!))

            // PUT replaces the set: what is left out becomes zero.
            let replaced = try await send(app, .PUT, "expenses", token: token, json: "{}", expecting: .ok, as: EssentialExpenses.Response.self)
            #expect(replaced.total == 0)
            let stored = try await send(app, .GET, "expenses", token: token, expecting: .ok, as: EssentialExpenses.Response.self)
            #expect(stored.total == 0)
        }
    }

    @Test func incomeSourceCRUDIsLimitedToItsOwner() async throws {
        try await TestSupport.withApp(database: true) { app in
            _ = try await register(app)
            _ = try await register(app, email: "other@netly.kz")
            let token = try await login(app).accessToken
            let other = try await login(app, email: "other@netly.kz").accessToken

            let created = try await send(
                app, .POST, "income-sources", token: token, json: #"{"name": "Job", "payPeriod": "daily", "rate": 100, "unitsPerWeek": 5}"#,
                expecting: .created, as: IncomeSource.Response.self)
            let path = "income-sources/\(created.id)"

            try await send(app, .GET, path, token: other, expecting: .notFound)
            try await send(app, .PATCH, path, token: other, json: #"{"rate": 1}"#, expecting: .notFound)
            try await send(app, .DELETE, path, token: other, expecting: .notFound)
            let otherList = try await send(app, .GET, "income-sources", token: other, expecting: .ok, as: ListPage<IncomeSource.Response>.self)
            #expect(otherList.total == 0)

            // Switching to monthly pay drops the days a week, which would otherwise be invalid.
            let updated = try await send(
                app, .PATCH, path, token: token, json: #"{"payPeriod": "monthly", "rate": 2000}"#, expecting: .ok, as: IncomeSource.Response.self)
            #expect(updated.unitsPerWeek == nil)
            #expect(updated.monthlyAmount == 2000)
            try await send(app, .PATCH, path, token: token, json: #"{"payPeriod": "hourly"}"#, expecting: .unprocessableEntity)

            let list = try await send(app, .GET, "income-sources?limit=1", token: token, expecting: .ok, as: ListPage<IncomeSource.Response>.self)
            #expect(list.items.map(\.id) == [created.id])
            try await send(app, .DELETE, path, token: token, expecting: .noContent)
            try await send(app, .GET, path, token: token, expecting: .notFound)
            try await send(app, .GET, "income-sources/not-a-uuid", token: token, expecting: .unprocessableEntity)
        }
    }

    @Test func tokenOfADeletedAccountCannotWrite() async throws {
        try await TestSupport.withApp(database: true) { app in
            let token = try await TestSupport.token()
            try await send(app, .POST, "income-sources", token: token, json: #"{"name": "Job", "payPeriod": "monthly", "rate": 1}"#, expecting: .notFound)
            try await send(app, .PUT, "expenses", token: token, json: #"{"rent": 1}"#, expecting: .notFound)
        }
    }

    @Test func databaseRejectsUnitsThatDoNotFitThePayPeriod() async throws {
        try await TestSupport.withApp(database: true) { app in
            let user = try await register(app)
            let sql = app.db as! any SQLDatabase
            for (period, units) in [("hourly", "NULL"), ("daily", "8"), ("monthly", "5")] {
                await #expect(throws: (any Error).self, "\(period) with \(units)") {
                    try await sql.raw(
                        """
                        INSERT INTO income_sources (id, user_id, name, pay_period, rate, units_per_week)
                        VALUES (gen_random_uuid(), \(bind: UUID(uuidString: user.id)!), 'Job', \(bind: period), 10, \(unsafeRaw: units))
                        """
                    ).run()
                }
            }
        }
    }

    @Test func incomeMigrationCanBeReverted() async throws {
        try await TestSupport.withApp(database: true) { app in
            let migration = CreateIncomeAndExpenses()
            try await migration.revert(on: app.db)
            try await migration.prepare(on: app.db)
            #expect(try await IncomeSource.query(on: app.db).count() == 0)
        }
    }
}
