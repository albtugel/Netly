import Foundation

/// What an active goal asks for every month.
struct GoalDemand: Codable, Equatable, Sendable {
    let goalId: String
    let name: String
    let priority: Int
    let targetDate: CalendarDate
    let required: Decimal
}

/// What a goal gets out of the free balance.
struct GoalFunding: Codable, Equatable, Sendable {
    let goalId: String
    let name: String
    let priority: Int
    let required: Decimal
    let allocated: Decimal
    let isFunded: Bool
}

enum BudgetStatus: String, Codable, Sendable {
    /// `unknown`: the income could not be read, so there is nothing to compare the commitments with.
    case balanced, deficit, unknown
}

/// Hands the free balance out to the goals: higher priority first, then the nearer target date, then the id.
struct BudgetDistribution: Equatable, Sendable {
    let goalFunding: [GoalFunding]
    /// How much is missing to fund every goal.
    let deficit: Decimal

    var status: BudgetStatus { deficit > 0 ? .deficit : .balanced }

    /// A goal may be funded partly; a negative free balance funds nothing and adds to the deficit.
    init(freeBalance: Decimal, demands: [GoalDemand]) {
        let inFundingOrder =
            demands
            .filter { $0.required > 0 }
            .sorted { ($1.priority, $0.targetDate, $0.goalId) < ($0.priority, $1.targetDate, $1.goalId) }
        var left = max(0, freeBalance)
        goalFunding = inFundingOrder.map { demand in
            let allocated = min(demand.required, left)
            left -= allocated
            return GoalFunding(
                goalId: demand.goalId,
                name: demand.name,
                priority: demand.priority,
                required: demand.required,
                allocated: allocated,
                isFunded: allocated == demand.required
            )
        }
        deficit = max(0, inFundingOrder.map(\.required).reduce(0, +) - freeBalance)
    }
}
