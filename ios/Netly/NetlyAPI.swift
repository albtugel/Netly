import Foundation

/// The two calls the app makes: log in at Profile Service, read the summary at Budget Service with the issued token.
struct NetlyAPI: Sendable {
    // The simulator shares the network of the Mac, so localhost is the machine scripts/stack.sh runs on.
    var profileURL = URL(string: "http://localhost:8081/api/v1")!
    var budgetURL = URL(string: "http://localhost:8082/api/v1")!
    var session = URLSession.shared

    func logIn(email: String, password: String) async throws -> String {
        var request = URLRequest(url: profileURL.appending(path: "auth/login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["email": email, "password": password])
        struct Response: Decodable { let accessToken: String }
        do {
            return try await send(request, as: Response.self).accessToken
        } catch APIError.unauthorized {
            throw APIError.wrongCredentials
        }
    }

    func summary(token: String) async throws -> BudgetSummary {
        var request = URLRequest(url: budgetURL.appending(path: "summary"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await send(request, as: BudgetSummary.self)
    }

    private func send<Response: Decodable>(_ request: URLRequest, as type: Response.Type) async throws -> Response {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            throw APIError.unreachable
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return try JSONDecoder().decode(type, from: data)
        case 401: throw APIError.unauthorized
        case 429: throw APIError.tooManyAttempts
        case let status: throw APIError.server(status: status)
        }
    }
}

enum APIError: LocalizedError, Equatable {
    case wrongCredentials, unauthorized, tooManyAttempts, unreachable
    case server(status: Int)

    var errorDescription: String? {
        switch self {
        case .wrongCredentials: "Неверная почта или пароль."
        case .unauthorized: "Сеанс закончился. Войдите снова."
        case .tooManyAttempts: "Слишком много попыток входа. Подождите минуту."
        case .unreachable: "Сервер не отвечает. Проверьте, что он запущен."
        case .server(let status): "Сервер вернул ошибку \(status). Попробуйте позже."
        }
    }
}
