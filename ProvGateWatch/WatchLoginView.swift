import SwiftUI

struct WatchLoginView: View {
    @Environment(WatchGateModel.self) private var model
    @State private var username = ""
    @State private var password = ""

    private var canLogIn: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty &&
        !password.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        Form {
            if let error = model.loginError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Section {
                Button {
                    Task { await model.useiPhoneLogin() }
                } label: {
                    Label("Use iPhone login", systemImage: "iphone")
                }
            }
            Section("Or log in here") {
                TextField("Username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Button("Log in") {
                    Task { await model.logIn(username: username, password: password) }
                }
                .disabled(!canLogIn)
            }
        }
        .disabled(model.isBusy)
        .overlay {
            if model.isBusy { ProgressView() }
        }
        .navigationTitle("ProvGate")
    }
}
