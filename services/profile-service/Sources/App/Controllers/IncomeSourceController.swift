import Fluent
import Vapor

/// CRUD of the caller's income sources under `/api/v1/income-sources`.
/// Another user's source answers `404`, so its existence is not revealed.
struct IncomeSourceController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let sources = routes.grouped("income-sources")
        sources.post(use: create)
        sources.get(use: list)
        sources.get(":id", use: show)
        sources.patch(":id", use: update)
        sources.delete(":id", use: delete)
    }

    @Sendable func create(_ request: Request) async throws -> Response {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        let source = IncomeSource(try request.content.decode(IncomeSource.Create.self), userID: userID)
        try source.validate()
        try await APIError.mappingMissingAccount(userID) { try await source.create(on: request.db) }

        let body = try source.response()
        let response = Response(status: .created)
        response.headers.replaceOrAdd(name: .location, value: "/api/v1/income-sources/\(body.id)")
        try response.content.encode(body)
        return response
    }

    @Sendable func list(_ request: Request) async throws -> ListPage<IncomeSource.Response> {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        let pagination = try Pagination(request)
        let query = IncomeSource.query(on: request.db).filter(\.$userID == userID)
        let total = try await query.copy().count()
        let sources = try await query.sort(\.$createdAt).sort(\.$id).offset(pagination.offset).limit(pagination.limit).all()
        return ListPage(items: try sources.map { try $0.response() }, limit: pagination.limit, offset: pagination.offset, total: total)
    }

    @Sendable func show(_ request: Request) async throws -> IncomeSource.Response {
        try await find(request).response()
    }

    @Sendable func update(_ request: Request) async throws -> IncomeSource.Response {
        let patch = try request.content.decode(IncomeSource.Update.self)
        let source = try await find(request)
        source.apply(patch)
        try source.validate()
        try await source.save(on: request.db)
        return try source.response()
    }

    @Sendable func delete(_ request: Request) async throws -> HTTPStatus {
        try await find(request).delete(on: request.db)
        return .noContent
    }

    private func find(_ request: Request) async throws -> IncomeSource {
        let userID = try request.auth.require(AuthenticatedUser.self).id
        guard let id = request.parameters.get("id", as: UUID.self) else {
            throw APIError.validationFailed([FieldError(field: "id", code: "invalid_value", message: "Must be a UUID")])
        }
        guard let source = try await IncomeSource.query(on: request.db).filter(\.$id == id).filter(\.$userID == userID).first() else {
            throw APIError.notFound("Income source \(id.uuidString.lowercased()) was not found")
        }
        return source
    }
}
