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
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "book.pages.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 96, height: 96)
                    .glassEffect(.regular.tint(.accentColor.opacity(0.85)), in: .rect(cornerRadius: 28, style: .continuous))
                    .padding(.top, 36)

                VStack(spacing: 8) {
                    Text(fromLink ? "Pair with this server?" : "Bring your shelf along")
                        .font(.system(.largeTitle, design: .serif, weight: .bold))
                        .multilineTextAlignment(.center)
                    Text(fromLink
                         ? "A pairing link was opened. Check the address is your Bindery before connecting — this device will send its token there."
                         : "In Bindery, open Readers and issue a token for this device. Then enter your server's address and the token here — or open the pairing link Bindery shows you.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 0) {
                    field("Server", systemImage: "server.rack") {
                        TextField("books.example.com", text: $server)
                            .focused($focus, equals: .server)
                            .textContentType(.URL)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .submitLabel(.next)
                            .onSubmit { focus = .token }
                    }
                    Divider().padding(.leading, 52)
                    field("Token", systemImage: "key.horizontal") {
                        SecureField("Device token", text: $token)
                            .focused($focus, equals: .token)
                            .submitLabel(.go)
                            .onSubmit(connect)
                    }
                }
                .background(.fill.quaternary, in: .rect(cornerRadius: 22, style: .continuous))

                if insecure {
                    Label("This address isn't encrypted. Fine on your own network; not across the internet.", systemImage: "lock.open")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }

                Button(action: connect) {
                    ZStack {
                        Text("Connect").opacity(busy ? 0 : 1)
                        if busy { ProgressView() }
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .disabled(busy || server.trimmingCharacters(in: .whitespaces).isEmpty || token.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.defaultAction)

                if canCancel {
                    Button("Not Now") {
                        model.showingPairing = false
                        model.pairRequest = nil
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 30)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background {
            LinearGradient(colors: [.accentColor.opacity(0.22), .clear], startPoint: .top, endPoint: .center).ignoresSafeArea()
        }
        .animation(.smooth, value: problem)
        .onAppear(perform: fill)
        .onChange(of: request) { fill() }
    }

    private func field(_ title: String, systemImage: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage).foregroundStyle(.tint).frame(width: 24)
            content().textFieldStyle(.plain).accessibilityLabel(title)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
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
