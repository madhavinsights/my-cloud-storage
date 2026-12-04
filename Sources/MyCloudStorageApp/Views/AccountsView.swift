import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct AccountsView: View {
    @EnvironmentObject var model: AppModel
    @State private var disconnecting: Account?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Accounts").font(.title2.bold())
                    Text(model.slotText).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.addAccount()
                } label: {
                    Label(model.signingIn ? "Waiting for Google…" : "Add Google Account", systemImage: "plus")
                }
                .disabled(model.signingIn || !model.canAddAccount)
                .help(model.accounts.count >= AppConfig.maxAccounts
                      ? "All 20 slots are in use. Disconnect an account to add another." : "Sign in with Google in your browser")
            }
            .padding()
            if model.accounts.count >= AppConfig.maxAccounts {
                Text("All \(AppConfig.maxAccounts) slots are in use. Disconnect an account before adding another. Reconnecting an account that is already listed does not use a new slot.")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal)
            }
            List {
                ForEach(model.accounts) { account in
                    AccountRow(account: account, onDisconnect: { disconnecting = account })
                }
            }
        }
        .sheet(item: $disconnecting) { DisconnectSheet(account: $0) }
    }
}

struct AccountRow: View {
    @EnvironmentObject var model: AppModel
    let account: Account
    var onDisconnect: () -> Void
    @State private var nickname = ""
    @State private var reserveGB = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                statusIcon
                TextField("Nickname", text: $nickname, onCommit: { model.setNickname(account, nickname) })
                    .textFieldStyle(.plain).font(.headline).frame(maxWidth: 260)
                Text(account.email).foregroundStyle(.secondary)
                Spacer()
                Text(indexText).font(.caption).foregroundStyle(.secondary)
            }
            if account.status == .needsReconnect {
                HStack {
                    Text("Google needs you to sign in again. Your other accounts keep working.").foregroundStyle(.orange)
                    Button("Reconnect") { model.addAccount(loginHint: account.email) }
                }
            }
            if let q = account.quota {
                ProgressView(value: q.limit.map { Double(q.usage) / Double(max(1, $0)) } ?? 0)
                Text("\(ByteFormat.string(q.usage)) used of \(q.limit.map { ByteFormat.string($0) } ?? "unlimited"), \(ByteFormat.string(q.free)) free")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                Toggle("Allow automatic uploads", isOn: Binding(get: { account.autoUpload },
                                                                set: { model.setAutoUpload(account, $0) }))
                    .help("When off, My Files never places new files in this account. Saving into this account's own folder still works.")
                HStack {
                    Text("Keep this much space free:")
                    TextField("GB", value: $reserveGB, format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 60).onSubmit { model.setReserve(account, gigabytes: reserveGB) }
                    Text("GB")
                    Button("Set") { model.setReserve(account, gigabytes: reserveGB) }
                }
                Spacer()
                Menu("More") {
                    Button("Show in Finder") { Task { await FinderDomain.reveal(.account(account.id)) } }
                    Button("Re-index Files") { model.reindex(account) }
                    Divider()
                    Button("Disconnect…", role: .destructive, action: onDisconnect)
                }
                .fixedSize()
            }
        }
        .padding(.vertical, 6)
        .onAppear {
            nickname = account.nickname
            reserveGB = Double(account.reserveBytes) / 1_000_000_000
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch account.status {
        case .connected: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .needsReconnect: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .disconnected: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    private var indexText: String {
        switch account.indexState {
        case .notStarted: return "Not indexed yet"
        case .indexing: return "Indexing… \(account.indexedCount) items"
        case .ready: return "\(account.indexedCount) items indexed"
        case .failed: return "Indexing failed: \(account.indexError ?? "unknown error")"
        }
    }
}

/// Shows unsynced work before disconnecting and offers to finish syncing or save local copies.
struct DisconnectSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let account: Account

    var body: some View {
        let work = model.unsyncedWork(account)
        VStack(alignment: .leading, spacing: 14) {
            Text("Disconnect \(account.displayName)?").font(.title2.bold())
            Text(account.email).foregroundStyle(.secondary)
            Text("Disconnecting removes this account from My Cloud Storage and from Finder on this Mac. **Your files stay in Google Drive.** Files in My Files stored in this account will show as unavailable until you reconnect it.")
            if let work, !work.isEmpty {
                GroupBox("Not finished syncing") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(work.uploads) { u in Label("\(u.name) (\(ByteFormat.string(u.size))): \(u.state.rawValue)", systemImage: "arrow.up.circle") }
                        ForEach(work.transfers) { t in Label("\(t.name): transfer \(t.state.rawValue)", systemImage: "arrow.left.arrow.right") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("If you disconnect now, these changes won't reach Google from this account.").foregroundStyle(.orange)
                HStack {
                    Button("Finish Syncing First") { model.retryUploads(); dismiss() }
                    Button("Save Local Copies…") { model.saveLocalCopies(work.uploads) }
                        .disabled(work.uploads.isEmpty)
                }
            } else {
                Label("Everything from this account has finished syncing.", systemImage: "checkmark.circle")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Disconnect", role: .destructive) { model.disconnect(account); dismiss() }
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}
