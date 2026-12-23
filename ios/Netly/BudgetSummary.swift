import Foundation

/// `GET /api/v1/summary` of Budget Service, the fields the screen shows.
struct BudgetSummary: Decodable, Equatable {
    enum Status: String, Decodable { case balanced, deficit, unknown }

    struct Baseline: Decodable, Equatable {
        let incomeGuaranteed: Decimal
        let essentialExpenses: Decimal
    }

    struct GoalFunding: Decodable, Equatable, Identifiable {
        let goalId: UUID
        let name: String
        let required: Decimal
        let allocated: Decimal
        let isFunded: Bool
        var id: UUID { goalId }
    }

    let budgetStatus: Status
    let subscriptionsMonthly: Decimal
    let debtsMonthly: Decimal
    // Absent when budgetStatus is unknown: Budget Service could not ask Profile Service for the income.
    let baseline: Baseline?
    let freeBalance: Decimal?
    let deficit: Decimal?
    let goalFunding: [GoalFunding]?
}
