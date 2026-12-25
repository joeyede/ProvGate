import SwiftUI

struct WatchLoginView: View {
    @Environment(WatchGateModel.self) private var model
    @State private var username = ""
    @State private var password = ""

    private var canLogIn: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty &&
        !password.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static let messageID = "message"

    var body: some View {
        ScrollViewReader { proxy in
            form
                .onChange(of: model.isBusy) { _, isBusy in
                    // The message is at the top, but the user is usually at the "Log in" button.
                    guard !isBusy, model.loginError != nil else { return }
                    withAnimation { proxy.scrollTo(Self.messageID, anchor: .top) }
                }
        }
        .disabled(model.isBusy)
        .overlay {
            if model.isBusy { ProgressView() }
        }
        .navigationTitle("ProvGate")
        .sensoryFeedback(.error, trigger: model.loginError) { _, error in error != nil }
    }

    private var form: some View {
        Form {
            if let error = model.loginError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .id(Self.messageID)
            } else if model.justLoggedOut {
                Label("Logged out", systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.green)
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
    }
}
