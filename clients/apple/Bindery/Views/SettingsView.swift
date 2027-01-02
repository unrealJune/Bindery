import BinderyKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingUnpair = false

    var body: some View {
        @Bindable var shelf = model.shelf

        Form {
            if let pairing = shelf.pairing {
                Section {
                    LabeledContent {
                        Text(status(pairing)).foregroundStyle(pairing.rejected ? .red : .secondary)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pairing.serverName)
                                Text(URL(string: pairing.serverURL)?.host() ?? pairing.serverURL).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "server.rack")
                        }
                    }
                    if let account = pairing.accountName { LabeledContent("Signed in as", value: account) }
                    if let device = pairing.deviceName { LabeledContent("This device", value: device) }

                    if pairing.rejected {
                        Button("Pair Again", systemImage: "link") { model.showingPairing = true }
                    } else {
                        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await model.refresh() } }
                            .disabled(model.sync.running)
                    }
                    Button("Unpair This Device", systemImage: "xmark.circle", role: .destructive) {
                        // Last chance to send them, while the question is on screen.
                        Task { await model.sync.pushReading() }
                        confirmingUnpair = true
                    }
                } header: {
                    Text("Server")
                }
            }

            Section {
                Toggle("Download Every Book", systemImage: "arrow.down.circle", isOn: $shelf.syncSettings.downloadAll)
                Toggle("Wi‑Fi Only", systemImage: "wifi", isOn: $shelf.syncSettings.wifiOnly)
                #if os(iOS)
                Toggle("Background Refresh", systemImage: "clock.arrow.2.circlepath", isOn: $shelf.syncSettings.backgroundRefresh)
                #endif
                Toggle("New Chapter Notifications", systemImage: "bell.badge", isOn: $shelf.syncSettings.notifyUpdates)
                #if os(iOS)
                Toggle("Live Activity for Downloads", systemImage: "platter.filled.top.iphone", isOn: $shelf.syncSettings.liveActivity)
                #endif
            } header: {
                Text("Keeping Up")
            }

            Section {
                Toggle("Share Diagnostics", systemImage: "waveform.path.ecg", isOn: $shelf.syncSettings.shareDiagnostics)
            } footer: {
                Text("Sends battery use, crashes and timings to the collector your server names, if it names one. Never what you read, or who you are.")
            }

            Section("About") {
                LabeledContent("Bindery", value: "Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")")
                LabeledContent("Client API", value: "\(BinderyAPI.supportedMajor)")
            }
        }
        .formStyle(.grouped)
        .onChange(of: shelf.syncSettings.downloadAll) { _, all in
            if all {
                shelf.wantAll()
                Task { await model.refresh() }
            }
        }
        .onChange(of: shelf.syncSettings.notifyUpdates) { _, on in
            if on { model.askToNotify() }
        }
        .onChange(of: shelf.syncSettings.shareDiagnostics) { _, on in model.diagnostics.enabled = on }
        .confirmationDialog("Unpair this device?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { model.unpair() }
            Button("Keep", role: .cancel) {}
        } message: {
            switch model.shelf.unsentHighlights {
            case 0: Text("Downloaded books are removed from this device.")
            case 1: Text("Downloaded books are removed from this device. 1 highlight has not reached the server and will be lost.")
            case let count: Text("Downloaded books are removed from this device. \(count) highlights have not reached the server and will be lost.")
            }
        }
    }

    private func status(_ pairing: Pairing) -> String {
        if pairing.rejected { return "Token refused" }
        if model.sync.running { return "Syncing…" }
        if let last = model.shelf.lastSyncAt { return "Synced \(last.formatted(.relative(presentation: .named)))" }
        return "Not synced yet"
    }
}
