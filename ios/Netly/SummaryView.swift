import SwiftUI

struct SummaryView: View {
    var api = NetlyAPI()
    let token: String
    let logOut: () -> Void

    @State private var summary: BudgetSummary?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("summary.error")
                }
                if let summary { sections(summary) }
            }
            .overlay { if summary == nil && errorText == nil { ProgressView() } }
            .navigationTitle("Сводка")
            .toolbar {
                Button("Выйти", systemImage: "rectangle.portrait.and.arrow.right", action: logOut)
                    .accessibilityIdentifier("summary.logout")
            }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    @ViewBuilder private func sections(_ summary: BudgetSummary) -> some View {
        Section("Свободный остаток за месяц") {
            if let freeBalance = summary.freeBalance {
                Text(freeBalance.money)
                    .font(.largeTitle.bold())
                    .accessibilityIdentifier("summary.freeBalance")
            } else {
                Label("Доход сейчас недоступен", systemImage: "wifi.exclamationmark")
                    .accessibilityIdentifier("summary.unknown")
            }
            if let deficit = summary.deficit, deficit > 0 {
                Label("На цели не хватает \(deficit.money)", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("summary.deficit")
            }
        }
        Section("За месяц") {
            if let baseline = summary.baseline {
                LabeledContent("Гарантированный доход", value: baseline.incomeGuaranteed.money)
                LabeledContent("Обязательные расходы", value: baseline.essentialExpenses.money)
            }
            LabeledContent("Подписки", value: summary.subscriptionsMonthly.money)
            LabeledContent("Долги", value: summary.debtsMonthly.money)
        }
        if let goals = summary.goalFunding, !goals.isEmpty {
            Section("Цели по приоритету") {
                ForEach(goals) { goal in
                    LabeledContent {
                        Text("\(goal.allocated.money) из \(goal.required.money)")
                    } label: {
                        Label(goal.name, systemImage: goal.isFunded ? "checkmark.circle.fill" : "circle.dashed")
                    }
                }
            }
        }
    }

    private func load() async {
        do {
            summary = try await api.summary(token: token)
            errorText = nil
        } catch APIError.unauthorized {
            logOut()
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            errorText = error.localizedDescription
        }
    }
}

extension Decimal {
    /// Two decimals; the API has no currency, so none is shown.
    var money: String { formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU"))) }
}
