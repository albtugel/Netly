import XCTest

/// The app against the running system: scripts/stack.sh up, then scripts/seed.sh for the demo account.
@MainActor
final class LoginFlowTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        let health = try? await URLSession.shared.data(from: URL(string: "http://localhost:8082/health")!)
        try XCTSkipUnless((health?.1 as? HTTPURLResponse)?.statusCode == 200, "the system is not running")
        app.launch()
    }

    private func logIn(password: String) {
        let email = app.textFields["login.email"]
        XCTAssertTrue(email.waitForExistence(timeout: 10))
        email.tap()
        email.typeText("demo.user@netly.kz")
        app.secureTextFields["login.password"].tap()
        app.secureTextFields["login.password"].typeText(password)
        app.buttons["login.submit"].tap()
    }

    func testDemoUserSeesTheSummaryAndLogsOut() {
        logIn(password: "demo-user-pass")
        let freeBalance = app.staticTexts["summary.freeBalance"]
        XCTAssertTrue(freeBalance.waitForExistence(timeout: 10))
        // Not a fixed sum: debts are spread over the months left, so the balance changes every month.
        XCTAssertNotNil(freeBalance.label.wholeMatch(of: /-?[\d\s]+,\d{2}/), "not an amount: \(freeBalance.label)")
        app.buttons["summary.logout"].tap()
        XCTAssertTrue(app.textFields["login.email"].waitForExistence(timeout: 5))
    }

    func testWrongPasswordIsExplained() {
        logIn(password: "wrong password")
        let message = app.staticTexts["Неверная почта или пароль."]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
    }
}
