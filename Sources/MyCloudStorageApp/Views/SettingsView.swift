import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("My Files layout backup") {
                Text("A backup holds your My Files folders and which Drive file each entry points to. It never contains sign-in tokens or file contents.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Export Layout Backup…") { model.exportBackup() }
                    Button("Restore from Backup…") { model.restoreBackup() }
                    Button("Rebuild from Google Drive") { model.rebuildFromDrive() }
                        .help("Rebuilds My Files from the “\(AppConfig.driveMirrorFolderName)” folder in each connected account")
                }
            }
            Section("Finder") {
                Text(model.finderStatus)
                Button("Show My Cloud Storage in Finder") { Task { await FinderDomain.reveal(.root) } }
                Button("Re-create Finder Location") { model.resetFinderLocation() }
                    .help("Use if Finder stops showing the location. Files in Google Drive are not affected.")
            }
            Section("Permissions") {
                PermissionExplanation()
            }
            Section("Privacy") {
                Text("Logs record only events and error codes, never file contents or sign-in tokens. The app talks only to Google; there is no other server.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
