import Foundation

/// A subscription charge or a debt repayment with its date.
struct UpcomingPayment: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case subscription, debt
    }

    static let windowDays = 7

    let kind: Kind
    let id: String
    let name: String
    let date: CalendarDate
    let amount: Decimal

    /// The payments dated from today to `windowDays` days ahead inclusive, earliest first.
    static func due(_ payments: [UpcomingPayment], now: Date) -> [UpcomingPayment] {
        let window = CalendarDate(now)...CalendarDate(now.addingTimeInterval(TimeInterval(windowDays) * 86_400))
        return payments.filter { window.contains($0.date) }.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }
}
