import SwiftUI

/// What's wrong with each connection and where to fix it.
struct ConnectionProblemsSheet: View {
    let simpleFIN: [ConnectionProblem]
    let plaid: [ConnectionProblem]
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sync = SyncEngine.shared

    var body: some View {
        NavigationStack {
            List {
                if !simpleFIN.isEmpty {
                    Section {
                        ForEach(simpleFIN) { row($0) }
                        Link(destination: URL(string: "https://bridge.simplefin.org/auth/login")!) {
                            Label("Fix at SimpleFIN", systemImage: "arrow.up.right.square")
                        }
                    } header: {
                        Text("SimpleFIN")
                    } footer: {
                        Text("Sign in to each one again on SimpleFIN's site, then tap Sync now. Repair the connection there instead of deleting it, so the account isn't added twice. Until then, balances stay at their last known amounts.")
                    }
                }
                if !plaid.isEmpty {
                    Section {
                        ForEach(plaid) { row($0) }
                        Button {
                            dismiss()
                            openSettings()
                        } label: {
                            Label("Open Settings", systemImage: "gearshape")
                        }
                    } header: {
                        Text("Plaid")
                    } footer: {
                        Text("Use Reconnect next to the bank in Settings. It doesn't use up a Plaid slot.")
                    }
                }
                Section {
                    Button {
                        Task { await sync.syncAll(force: true) }
                    } label: {
                        HStack {
                            Label("Sync now", systemImage: "arrow.clockwise")
                            Spacer()
                            if sync.isSyncing { ProgressView() }
                        }
                    }
                    .disabled(sync.isSyncing)
                }
                if simpleFIN.isEmpty && plaid.isEmpty {
                    Label("Everything is connected.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Theme.accent)
                }
            }
            .navigationTitle("Connections")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ p: ConnectionProblem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(p.name)
            Text(p.count > 1 ? "\(p.detail) · reported \(p.count) times" : p.detail)
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
