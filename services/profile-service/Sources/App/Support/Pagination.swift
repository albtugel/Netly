import Vapor

/// `?limit=1..100` (default 50) and `?offset=0..` (default 0), as in Budget Service.
struct Pagination {
    static let defaultLimit = 50
    static let maximumLimit = 100

    var limit = defaultLimit
    var offset = 0

    init(_ request: Request) throws {
        var errors: [FieldError] = []
        if let raw = request.query[String.self, at: "limit"] {
            if let value = Int(raw), (1...Self.maximumLimit).contains(value) {
                limit = value
            } else {
                errors.append(FieldError(field: "limit", code: "out_of_range", message: "Must be an integer between 1 and \(Self.maximumLimit)"))
            }
        }
        if let raw = request.query[String.self, at: "offset"] {
            if let value = Int(raw), value >= 0 {
                offset = value
            } else {
                errors.append(FieldError(field: "offset", code: "out_of_range", message: "Must be an integer greater than or equal to 0"))
            }
        }
        try errors.throwIfInvalid()
    }
}

/// One page of a list endpoint.
struct ListPage<Item: Content>: Content {
    let items: [Item]
    let limit: Int
    let offset: Int
    let total: Int
}
