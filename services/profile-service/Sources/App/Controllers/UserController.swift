import Fluent
import Vapor

/// `GET /api/v1/users/me`: the account behind the token. Any role.
struct UserController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.get("users", "me", use: me)
    }

    @Sendable func me(_ request: Request) async throws -> User.Response {
        let caller = try request.auth.require(AuthenticatedUser.self)
        guard let user = try await User.find(caller.id, on: request.db) else {
            throw APIError.notFound("User \(caller.id.uuidString.lowercased()) was not found")
        }
        return try user.response()
    }
}

/// `GET /api/v1/admin/users`: every account, for the `admin` role only (`RoleGuard`).
struct AdminController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.get("admin", "users", use: list)
    }

    @Sendable func list(_ request: Request) async throws -> ListPage<User.Response> {
        let pagination = try Pagination(request)
        let total = try await User.query(on: request.db).count()
        let users = try await User.query(on: request.db)
            .sort(\.$createdAt)
            .sort(\.$id)
            // offset and limit separately: a range would trap on offset + limit overflowing for a huge offset.
            .offset(pagination.offset)
            .limit(pagination.limit)
            .all()
        return ListPage(items: try users.map { try $0.response() }, limit: pagination.limit, offset: pagination.offset, total: total)
    }
}
