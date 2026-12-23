import SwiftUI

struct LoginView: View {
    var api = NetlyAPI()
    let onLogIn: (String) -> Void

    @State private var email = ""
    @State private var password = ""
    @State private var errorText: String?
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Почта", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("login.email")
                    SecureField("Пароль", text: $password)
                        .textContentType(.password)
                        .accessibilityIdentifier("login.password")
                } footer: {
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("login.error")
                    }
                }
                Button(action: logIn) {
                    if isLoading { ProgressView() } else { Text("Войти") }
                }
                .disabled(email.isEmpty || password.isEmpty || isLoading)
                .accessibilityIdentifier("login.submit")
            }
            .navigationTitle("Netly")
        }
    }

    private func logIn() {
        isLoading = true
        errorText = nil
        Task {
            defer { isLoading = false }
            do {
                onLogIn(try await api.logIn(email: email, password: password))
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
