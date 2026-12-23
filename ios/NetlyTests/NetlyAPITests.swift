import Foundation
import Testing

@testable import Netly

/// Answers the requests of the app without a server.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (URLRequest) -> (status: Int, body: String) = { _ in (500, "") }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let (status, body) = Self.respond(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct NetlyAPITests {
    let api: NetlyAPI = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return NetlyAPI(session: URLSession(configuration: configuration))
    }()

    @Test func logInAsksProfileServiceAndReturnsTheToken() async throws {
        StubProtocol.respond = { request in
            let isLogin = request.httpMethod == "POST" && request.url?.absoluteString == "http://localhost:8081/api/v1/auth/login"
            return isLogin ? (200, #"{"accessToken":"abc","tokenType":"Bearer","expiresIn":900}"#) : (404, "{}")
        }
        #expect(try await api.logIn(email: "a@b.kz", password: "secret") == "abc")
    }

    @Test(arguments: [(401, APIError.wrongCredentials), (429, .tooManyAttempts), (503, .server(status: 503))])
    func logInExplainsARefusal(status: Int, expected: APIError) async {
        StubProtocol.respond = { _ in (status, #"{"error":{"code":"x","message":"y","details":[]}}"#) }
        await #expect(throws: expected) { try await api.logIn(email: "a@b.kz", password: "secret") }
    }

    @Test func summarySendsTheTokenAndKeepsExactAmounts() async throws {
        StubProtocol.respond = { request in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer abc" else { return (401, "{}") }
            return (
                200,
                """
                {"budgetStatus":"deficit","subscriptionsMonthly":84.14,"debtsMonthly":361.43,"freeBalance":524.43,"deficit":946.43,
                 "baseline":{"incomeGuaranteed":1620,"incomeExpected":1770,"essentialExpenses":650},
                 "goalFunding":[{"goalId":"945cc3e3-9293-49a0-8ea0-f5d7e8463517","name":"Camera","priority":9,
                                 "required":117.12,"allocated":117.12,"isFunded":true}]}
                """
            )
        }
        let summary = try await api.summary(token: "abc")
        #expect(summary.budgetStatus == .deficit)
        #expect(summary.freeBalance == Decimal(string: "524.43"))
        #expect(summary.goalFunding?.first?.name == "Camera")
    }

    @Test func summaryWithoutIncomeIsStillRead() async throws {
        StubProtocol.respond = { _ in (200, #"{"budgetStatus":"unknown","subscriptionsMonthly":9.99,"debtsMonthly":0}"#) }
        let summary = try await api.summary(token: "abc")
        #expect(summary.budgetStatus == .unknown)
        #expect(summary.freeBalance == nil)
    }

    @Test func expiredTokenIsReported() async {
        StubProtocol.respond = { _ in (401, "{}") }
        await #expect(throws: APIError.unauthorized) { try await api.summary(token: "old") }
    }
}
