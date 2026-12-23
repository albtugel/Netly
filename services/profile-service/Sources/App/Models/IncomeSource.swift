import Fluent
import Foundation
import Vapor

/// How an income is paid, which decides how `rate` turns into a monthly amount.
enum PayPeriod: String, APIEnum {
    case hourly, daily, weekly, monthly
    /// A fixed sum received once a month that is not pay for time: a scholarship, average tips.
    case fixed

    /// Hours or days worked in a week, at most; `nil` for periods that have no number of units.
    var maximumUnitsPerWeek: Decimal? {
        switch self {
        case .hourly: 168
        case .daily: 7
        case .weekly, .monthly, .fixed: nil
        }
    }

    /// Monthly equivalent rounded to cents. A year has 52 weeks, as for weekly subscriptions in Budget Service.
    func monthlyAmount(rate: Decimal, unitsPerWeek: Decimal?) -> Decimal {
        let monthly =
            switch self {
            case .hourly, .daily: rate * (unitsPerWeek ?? 0) * 52 / 12
            case .weekly: rate * 52 / 12
            case .monthly, .fixed: rate
            }
        return monthly.rounded(scale: 2)
    }
}

final class IncomeSource: Model, @unchecked Sendable {
    static let schema = "income_sources"
    static let maximumNameLength = 100

    @ID(key: .id) var id: UUID?
    @Field(key: "user_id") var userID: UUID
    @Field(key: "name") var name: String
    @Field(key: "pay_period") var payPeriod: PayPeriod
    @Field(key: "rate") var rate: Decimal
    /// Hours or days worked in a week; only for hourly and daily pay.
    @OptionalField(key: "units_per_week") var unitsPerWeek: Decimal?
    /// Regular income is guaranteed; tips, bonuses and the like are only expected.
    @Field(key: "is_regular") var isRegular: Bool
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?
    @Timestamp(key: "updated_at", on: .update) var updatedAt: Date?

    init() {}

    var monthlyAmount: Decimal {
        payPeriod.monthlyAmount(rate: rate, unitsPerWeek: unitsPerWeek)
    }

    /// Body of `POST` (every field but `unitsPerWeek` and `isRegular` is required) and, with everything optional, of `PATCH`.
    struct Create: Content {
        let name: String
        let payPeriod: PayPeriod
        let rate: Decimal
        let unitsPerWeek: Decimal?
        let isRegular: Bool?
    }

    struct Update: Content {
        let name: String?
        let payPeriod: PayPeriod?
        let rate: Decimal?
        let unitsPerWeek: Decimal?
        let isRegular: Bool?
    }

    convenience init(_ input: Create, userID: UUID) {
        self.init()
        self.userID = userID
        name = Self.trimmed(input.name)
        payPeriod = input.payPeriod
        rate = input.rate
        unitsPerWeek = input.unitsPerWeek
        isRegular = input.isRegular ?? true
    }

    func apply(_ patch: Update) {
        if let name = patch.name { self.name = Self.trimmed(name) }
        if let rate = patch.rate { self.rate = rate }
        if let isRegular = patch.isRegular { self.isRegular = isRegular }
        if let payPeriod = patch.payPeriod {
            self.payPeriod = payPeriod
            // Hours or days mean nothing for the other periods, so switching to one of them drops the old number.
            if payPeriod.maximumUnitsPerWeek == nil { unitsPerWeek = nil }
        }
        if let unitsPerWeek = patch.unitsPerWeek { self.unitsPerWeek = unitsPerWeek }
    }

    func validate() throws {
        var errors: [FieldError] = []
        if name.isEmpty {
            errors.append(FieldError(field: "name", code: "blank", message: "Must not be blank"))
        } else if name.unicodeScalars.count > Self.maximumNameLength {
            // Code points, not characters: PostgreSQL's char_length in the CHECK counts them too.
            errors.append(FieldError(field: "name", code: "too_long", message: "Must be at most \(Self.maximumNameLength) characters"))
        }
        errors.checkMoney(rate, field: "rate", allowsZero: false)

        switch (payPeriod.maximumUnitsPerWeek, unitsPerWeek) {
        case (nil, nil):
            break
        case (nil, _?):
            errors.append(FieldError(field: "unitsPerWeek", code: "not_applicable", message: "Only for hourly and daily pay"))
        case (_?, nil):
            errors.append(FieldError(field: "unitsPerWeek", code: "required", message: "Hourly and daily pay needs the hours or days worked in a week"))
        case (let maximum?, let units?):
            if units <= 0 || units > maximum {
                errors.append(FieldError(field: "unitsPerWeek", code: "out_of_range", message: "Must be greater than 0 and at most \(maximum)"))
            } else if units.rounded(scale: 2) != units {
                errors.append(FieldError(field: "unitsPerWeek", code: "too_precise", message: "Must have at most 2 decimal places"))
            }
        }
        try errors.throwIfInvalid()
    }

    struct Response: Content, Equatable {
        let id: String
        let name: String
        let payPeriod: PayPeriod
        let rate: Decimal
        let unitsPerWeek: Decimal?
        let isRegular: Bool
        /// What this source adds to the monthly income.
        let monthlyAmount: Decimal
        let createdAt: Date
        let updatedAt: Date
    }

    func response() throws -> Response {
        Response(
            id: try requireID().uuidString.lowercased(),
            name: name,
            payPeriod: payPeriod,
            rate: rate,
            unitsPerWeek: unitsPerWeek,
            isRegular: isRegular,
            monthlyAmount: monthlyAmount,
            createdAt: createdAt ?? Date(),
            updatedAt: updatedAt ?? Date()
        )
    }

    private static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
