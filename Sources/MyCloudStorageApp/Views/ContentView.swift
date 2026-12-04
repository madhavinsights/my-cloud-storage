import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $model.selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .badge(item == .attention ? model.attention.count : 0)
                    .tag(item)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.slotText).font(.caption).foregroundStyle(.secondary)
                    Text(model.finderStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                }
                .padding(10)
            }
        } detail: {
            Group {
                if let error = model.setupError {
                    ContentUnavailableView("Setup needed", systemImage: "wrench.and.screwdriver", description: Text(error))
                } else if model.accounts.isEmpty && model.selection != .settings {
                    WelcomeView()
                } else {
                    switch model.selection {
                    case .search: SearchView()
                    case .storage: StorageView()
                    case .accounts: AccountsView()
                    case .transfers: TransfersView()
                    case .attention: AttentionView()
                    case .settings: SettingsView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: $model.moveRequest) { MoveSheet(request: $0) }
        .sheet(item: $model.exportRequest) { ExportSheet(item: $0.item) }
        .alert("My Cloud Storage", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }
}

/// First run: explains what the app can and cannot access before the first Google sign-in.
struct WelcomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Combine up to 20 Google Drive accounts in Finder").font(.largeTitle.bold())
                Text("My Cloud Storage adds a location to the Finder sidebar with two sections:")
                VStack(alignment: .leading, spacing: 8) {
                    Label("**My Files**: one combined folder. The app picks which account stores each file, based on free space.", systemImage: "square.stack.3d.up")
                    Label("**Accounts**: one folder per account. Files saved there go to that exact account.", systemImage: "person.crop.rectangle.stack")
                }
                PermissionExplanation()
                HStack {
                    Button {
                        model.addAccount()
                    } label: {
                        Label(model.signingIn ? "Waiting for Google…" : "Sign in with Google", systemImage: "person.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(model.signingIn || !model.canAddAccount)
                    Text(model.slotText).foregroundStyle(.secondary)
                }
            }
            .padding(32)
            .frame(maxWidth: 720, alignment: .leading)
        }
    }
}

struct PermissionExplanation: View {
    var body: some View {
        GroupBox("What Google will ask you to allow") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Google will ask to let My Cloud Storage **see, edit, create and delete all of your Google Drive files**. The app needs this full Drive permission to show your existing files in Finder, save edits back to the same file, move files between your accounts and send files to Trash when you ask.")
                Text("The app **cannot** read your Gmail messages or your Google Photos library. It only asks for Drive access plus your email address, which it uses to label the account.")
                Text("Your sign-in is kept in the macOS Keychain on this Mac. Files go directly between this Mac and Google; there is no other server.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }
}
