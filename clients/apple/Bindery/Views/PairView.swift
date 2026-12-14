import BinderyKit
import SwiftUI

/// Pairing: a server's address and a device token, typed or delivered by a `bindery://pair`
/// link. A link is shown and asked about before it is trusted.
struct PairView: View {
    @Environment(AppModel.self) private var model
    let request: PairRequest?
    let canCancel: Bool

    @State private var server = ""
    @State private var token = ""
    @State private var busy = false
    @State private var problem: String?
    @FocusState private var focus: Field?

    private enum Field { case server, token }

    private var fromLink: Bool { request != nil }
    private var insecure: Bool { server.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://") }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "book.pages.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(Color("Ocean"))
                        Text(fromLink ? "Pair with This Server?" : "Bindery")
                            .font(.title.weight(.bold))
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }

                Section {
                    TextField("Server", text: $server, prompt: Text("books.example.com"))
                        .focused($focus, equals: .server)
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focus = .token }
                    SecureField("Token", text: $token, prompt: Text("Device token"))
                        .focused($focus, equals: .token)
                        .submitLabel(.go)
                        .onSubmit(connect)
                } footer: {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    } else if insecure {
                        Label("Not encrypted", systemImage: "lock.open")
                    }
                }

                Section {
                    Button(action: connect) {
                        ZStack {
                            Text("Connect").opacity(busy ? 0 : 1)
                            if busy { ProgressView() }
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(Color("Ocean"))
                    .disabled(busy || server.trimmingCharacters(in: .whitespaces).isEmpty || token.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if canCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") {
                            model.showingPairing = false
                            model.pairRequest = nil
                        }
                    }
                }
            }
        }
        .animation(.smooth, value: problem)
        .onAppear(perform: fill)
        .onChange(of: request) { fill() }
    }

    private func fill() {
        if let request {
            server = request.server
            token = request.token
        } else if let pairing = model.shelf.pairing, server.isEmpty {
            server = pairing.serverURL
        }
    }

    private func connect() {
        guard !busy else { return }
        busy = true
        problem = nil
        focus = nil
        Task {
            do {
                try await model.pair(server: server, token: token)
            } catch {
                problem = error.localizedDescription
            }
            busy = false
        }
    }
}
