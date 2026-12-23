import Foundation

extension Decimal {
    /// Largest single amount the API accepts; NUMERIC(12,2) holds it with room to spare.
    static let maximumAmount: Decimal = 100_000_000

    func rounded(scale: Int) -> Decimal {
        var source = self
        var result = Decimal()
        NSDecimalRound(&result, &source, scale, .plain)
        return result
    }
}

extension [FieldError] {
    /// Adds the violation of a money field, if any: not negative (or positive), within the maximum, whole cents.
    mutating func checkMoney(_ value: Decimal, field: String, allowsZero: Bool) {
        if allowsZero ? value < 0 : value <= 0 {
            append(
                FieldError(
                    field: field,
                    code: allowsZero ? "must_not_be_negative" : "must_be_positive",
                    message: allowsZero ? "Must be greater than or equal to 0" : "Must be greater than 0"
                ))
        } else if value > .maximumAmount {
            append(FieldError(field: field, code: "too_large", message: "Must be at most \(Decimal.maximumAmount)"))
        } else if value.rounded(scale: 2) != value {
            append(FieldError(field: field, code: "too_precise", message: "Must have at most 2 decimal places"))
        }
    }

    func throwIfInvalid() throws {
        if !isEmpty {
            throw APIError.validationFailed(self)
        }
    }
}
