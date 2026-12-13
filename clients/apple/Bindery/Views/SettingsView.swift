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
                    Button("Unpair This Device", systemImage: "xmark.circle", role: .destructive) { confirmingUnpair = true }
                } header: {
                    Text("Server")
                }
            }

            Section {
                Toggle("Download Every Book", systemImage: "arrow.down.circle", isOn: $shelf.syncSettings.downloadAll)
                Toggle("Wi‑Fi Only", systemImage: "wifi", isOn: $shelf.syncSettings.wifiOnly)
                #if os(iOS)
                Toggle("Check in the Background", systemImage: "clock.arrow.2.circlepath", isOn: $shelf.syncSettings.backgroundRefresh)
                #endif
                Toggle("Tell Me About New Chapters", systemImage: "bell.badge", isOn: $shelf.syncSettings.notifyUpdates)
                #if os(iOS)
                Toggle("Show Downloads in the Dynamic Island", systemImage: "platter.filled.top.iphone", isOn: $shelf.syncSettings.liveActivity)
                #endif
            } header: {
                Text("Keeping Up")
            } footer: {
                Text("New books and new chapters arrive on their own, ready to read offline. With Download Every Book off, only the books you choose are kept on this device. A book you ask for comes straight away on any network. Bindery also checks whenever you open it or pull down on the shelf.")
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
        .confirmationDialog("Unpair this device?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { model.unpair() }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("Every downloaded book is removed from this device. Nothing changes on the server, and reading positions already synced are kept there.")
        }
    }

    private func status(_ pairing: Pairing) -> String {
        if pairing.rejected { return "Token refused" }
        if model.sync.running { return "Syncing…" }
        if let last = model.shelf.lastSyncAt { return "Synced \(last.formatted(.relative(presentation: .named)))" }
        return "Not synced yet"
    }
}
