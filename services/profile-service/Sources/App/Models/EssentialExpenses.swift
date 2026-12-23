import Fluent
import Foundation
import SQLKit
import Vapor

/// Mandatory monthly expenses by category. A category the user left out is zero, so skipping the step is valid.
struct EssentialExpenses: Content, Equatable {
    enum Category: String, CaseIterable, Codable {
        case rent, food, utilities, transport
    }

    var rent: Decimal = 0
    var food: Decimal = 0
    var utilities: Decimal = 0
    var transport: Decimal = 0

    var total: Decimal { rent + food + utilities + transport }

    subscript(category: Category) -> Decimal {
        get {
            switch category {
            case .rent: rent
            case .food: food
            case .utilities: utilities
            case .transport: transport
            }
        }
        set {
            switch category {
            case .rent: rent = newValue
            case .food: food = newValue
            case .utilities: utilities = newValue
            case .transport: transport = newValue
            }
        }
    }

    /// Body of `PUT`: every category is optional.
    struct Input: Content {
        let rent: Decimal?
        let food: Decimal?
        let utilities: Decimal?
        let transport: Decimal?
    }

    struct Response: Content, Equatable {
        let rent: Decimal
        let food: Decimal
        let utilities: Decimal
        let transport: Decimal
        let total: Decimal
    }

    var response: Response {
        Response(rent: rent, food: food, utilities: utilities, transport: transport, total: total)
    }

    init() {}

    init(_ input: Input) {
        rent = input.rent ?? 0
        food = input.food ?? 0
        utilities = input.utilities ?? 0
        transport = input.transport ?? 0
    }

    func validate() throws {
        var errors: [FieldError] = []
        for category in Category.allCases {
            errors.checkMoney(self[category], field: category.rawValue, allowsZero: true)
        }
        try errors.throwIfInvalid()
    }

    // The table has one row per category and a composite key, which Fluent models awkwardly, hence the SQL.

    static func find(userID: UUID, on database: any Database) async throws -> EssentialExpenses {
        struct Row: Decodable {
            let category: Category
            let amount: Decimal
        }
        let rows = try await (database as! any SQLDatabase)
            .raw("SELECT category, amount FROM essential_expenses WHERE user_id = \(bind: userID)")
            .all(decoding: Row.self)
        return rows.reduce(into: EssentialExpenses()) { $0[$1.category] = $1.amount }
    }

    /// Replaces every category in one statement, so a reader never sees half of the new amounts.
    func save(userID: UUID, on database: any Database) async throws {
        try await (database as! any SQLDatabase).raw(
            """
            INSERT INTO essential_expenses (user_id, category, amount)
            VALUES (\(bind: userID), 'rent', \(bind: rent)), (\(bind: userID), 'food', \(bind: food)),
                   (\(bind: userID), 'utilities', \(bind: utilities)), (\(bind: userID), 'transport', \(bind: transport))
            ON CONFLICT (user_id, category) DO UPDATE SET amount = excluded.amount
            """
        ).run()
    }
}
