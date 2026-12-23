import SwiftUI

@main
struct NetlyApp: App {
    // The token lives 15 minutes, so it is kept in memory only: a restart of the app asks to log in again.
    @State private var token: String?

    var body: some Scene {
        WindowGroup {
            if let token {
                SummaryView(token: token, logOut: { self.token = nil })
            } else {
                LoginView(onLogIn: { token = $0 })
            }
        }
    }
}
