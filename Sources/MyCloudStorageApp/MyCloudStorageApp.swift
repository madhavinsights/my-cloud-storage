import AppKit
import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

@main
struct MyCloudStorageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("My Cloud Storage", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear { model.start() }
                .onOpenURL { model.handle(url: $0) }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Google Account…") { model.addAccount() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!model.canAddAccount)
            }
            CommandMenu("Go") {
                ForEach(SidebarItem.allCases) { item in
                    Button(item.title) { model.selection = item }
                }
            }
        }

        MenuBarExtra("My Cloud Storage", systemImage: "externaldrive.connected.to.line.below") {
            MenuBarContent().environmentObject(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Closing the window leaves the app (and Finder syncing) running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls { AppModel.shared?.handle(url: url) }
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.slotText)
        if let r = model.report {
            Text("Usable today: \(ByteFormat.string(r.usableToday))")
        }
        if !model.activeUploads.isEmpty { Text("Uploading \(model.activeUploads.count) file(s)…") }
        if !model.attention.isEmpty { Text("\(model.attention.count) item(s) need attention") }
        Divider()
        Button("Open My Cloud Storage") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Show in Finder") { Task { await FinderDomain.reveal(.myFiles) } }
        Button("Search…") {
            model.selection = .search
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit My Cloud Storage") { NSApp.terminate(nil) }
    }
}
