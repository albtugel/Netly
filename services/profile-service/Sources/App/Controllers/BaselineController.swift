import Fluent
import Vapor

/// `GET` and `PUT /api/v1/expenses`, and `GET /api/v1/users/me/baseline`, which Budget Service calls with the user's own token.
struct BaselineController: RouteCollection {
    /// The user's monthly money before subscriptions, debts and goals.
    struct Baseline: Content, Equatable {
        /// Regular sources only.
        let incomeGuaranteed: Decimal
        /// Regular and irregular sources together.
        let incomeExpected: Decimal
        let essentialExpenses: Decimal
    }

    func boot(routes: any RoutesBuilder) throws {
        routes.get("expenses", use: showExpenses)
        routes.put("expenses", use: replaceExpenses)
        routes.get("users", "me", "baseline", use: baseline)
    }

    @Sendable func showExpenses(_ request: Request) async throws -> EssentialExpenses.Response {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        return try await EssentialExpenses.find(userID: userID, on: request.db).response
    }

    /// Replaces the whole set: a category missing from the body becomes zero.
    @Sendable func replaceExpenses(_ request: Request) async throws -> EssentialExpenses.Response {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        let expenses = EssentialExpenses(try request.content.decode(EssentialExpenses.Input.self))
        try expenses.validate()
        try await APIError.mappingMissingAccount(userID) { try await expenses.save(userID: userID, on: request.db) }
        return expenses.response
    }

    @Sendable func baseline(_ request: Request) async throws -> Baseline {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        let sources = try await IncomeSource.query(on: request.db).filter(\.$userID == userID).all()
        let expenses = try await EssentialExpenses.find(userID: userID, on: request.db)
        return Baseline(
            incomeGuaranteed: sources.filter(\.isRegular).map(\.monthlyAmount).reduce(0, +),
            incomeExpected: sources.map(\.monthlyAmount).reduce(0, +),
            essentialExpenses: expenses.total
        )
    }
}
