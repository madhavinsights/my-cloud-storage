import AppKit
import SwiftUI
import UniformTypeIdentifiers
#if canImport(CloudCore)
import CloudCore
#endif

enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case search, storage, accounts, transfers, attention, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .search: return "Search"
        case .storage: return "Storage"
        case .accounts: return "Accounts"
        case .transfers: return "Transfers"
        case .attention: return "Needs Attention"
        case .settings: return "Backup & Settings"
        }
    }
    var symbol: String {
        switch self {
        case .search: return "magnifyingglass"
        case .storage: return "chart.bar.xaxis"
        case .accounts: return "person.2"
        case .transfers: return "arrow.left.arrow.right"
        case .attention: return "exclamationmark.triangle"
        case .settings: return "gearshape"
        }
    }
}

/// A file the user wants to move to another account.
struct MoveRequest: Identifiable {
    let id = UUID()
    var accountId: String
    var fileId: String
    var entryId: String?
    var name: String
}

struct ExportRequest: Identifiable {
    let id = UUID()
    var item: DriveItem
}

@MainActor
final class AppModel: ObservableObject {
    static var shared: AppModel?

    @Published var selection: SidebarItem = .search
    @Published var accounts: [Account] = []
    @Published var report: StorageReport?
    @Published var transfers: [TransferJob] = []
    @Published var childTransfers: [String: [TransferJob]] = [:]
    @Published var attention: [PendingUpload] = []
    @Published var activeUploads: [PendingUpload] = []
    @Published var message: String?
    @Published var signingIn = false
    @Published var finderStatus = "Setting up Finder location…"
    @Published var moveRequest: MoveRequest?
    @Published var exportRequest: ExportRequest?
    @Published var macBytes: Int64?

    let env: CoreEnvironment?
    let setupError: String?
    private var timers: [Timer] = []

    init() {
        do {
            let env = try CoreEnvironment.shared()
            self.env = env
            self.setupError = env.oauth == nil
                ? "Google client ID is missing. Add it to Config/Google.xcconfig and rebuild (see Docs/GOOGLE_SETUP.md)."
                : nil
            env.onChange = { FinderDomain.signal() }
        } catch {
            self.env = nil
            self.setupError = "Could not open the app database: \(error.localizedDescription)"
        }
        Self.shared = self
    }

    var slotText: String { "\(accounts.count) of \(AppConfig.maxAccounts) accounts connected" }
    var canAddAccount: Bool { accounts.count < AppConfig.maxAccounts && env?.oauth != nil }

    // MARK: Lifecycle

    func start() {
        guard let env else { return }
        Task {
            do {
                try await FinderDomain.register()
                finderStatus = "Finder location ready: My Cloud Storage"
            } catch {
                finderStatus = "Finder location unavailable: \(error.localizedDescription). See Docs/SIGNING.md."
            }
        }
        reload()
        timers.append(Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.backgroundSync() }
        })
        Task {
            // Pick up work left by a quit, crash, sleep or lost connection.
            await backgroundSync()
            await env.transfers.resumeUnfinished()
            FinderDomain.errorsResolved()
        }
    }

    func backgroundSync() async {
        guard let env else { return }
        await env.accounts.refreshQuotasIfStale(maxAge: 60)
        await env.indexer.syncAll(minInterval: 30)
        for job in transfers where job.state == .originalTrashed && !job.storageRecovered {
            await env.transfers.checkStorageRecovered(job.id)
        }
        reload()
    }

    func reload() {
        guard let env else { return }
        do {
            accounts = try env.store.accounts()
            report = try StorageReport.build(store: env.store)
            let top = try env.store.transfers(parent: nil)
            transfers = top
            var kids: [String: [TransferJob]] = [:]
            for t in top where t.isFolder { kids[t.id] = try env.store.transfers(parent: t.id) }
            childTransfers = kids
            let unfinished = try env.store.unfinishedUploads()
            attention = unfinished.filter { [.needsSpace, .needsReconnect, .failed].contains($0.state) }
            activeUploads = unfinished.filter { $0.state.isActive }
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Accounts

    func addAccount(loginHint: String? = nil) {
        guard let env else { return }
        signingIn = true
        Task {
            defer { signingIn = false }
            do {
                let (account, reconnected) = try await env.accounts.signIn(loginHint: loginHint) { url in
                    DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                }
                NSApp.activate(ignoringOtherApps: true)
                message = reconnected ? "Reconnected \(account.email)." : "Connected \(account.email). Indexing its files in the background…"
                reload()
                FinderDomain.errorsResolved()
                Task.detached { await env.indexer.fullIndex(account.id) }
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                message = error.localizedDescription
            }
        }
    }

    func setNickname(_ a: Account, _ name: String) { perform { try $0.accounts.setNickname(a.id, name) } }
    func setAutoUpload(_ a: Account, _ on: Bool) { perform { try $0.accounts.setAutoUpload(a.id, on) } }
    func setReserve(_ a: Account, gigabytes: Double) {
        perform { try $0.accounts.setReserve(a.id, bytes: Int64(gigabytes * 1_000_000_000)) }
    }

    func reindex(_ a: Account) {
        guard let env else { return }
        Task.detached { await env.indexer.fullIndex(a.id) }
    }

    func unsyncedWork(_ a: Account) -> AccountManager.UnsyncedWork? {
        try? env?.accounts.unsyncedWork(a.id)
    }

    func saveLocalCopies(_ uploads: [PendingUpload]) {
        guard let env, let folder = chooseFolder(prompt: "Save Copies Here") else { return }
        do {
            let saved = try env.accounts.saveLocalCopies(of: uploads, to: folder)
            message = "Saved \(saved.count) file(s) to \(folder.path)."
        } catch { message = error.localizedDescription }
    }

    func disconnect(_ a: Account) {
        guard let env else { return }
        Task {
            do {
                try await env.accounts.disconnect(a.id, revokeAtGoogle: true)
                message = "Disconnected \(a.email). Its files are still in Google Drive."
                reload()
            } catch { message = error.localizedDescription }
        }
    }

    // MARK: Search actions

    func search(_ text: String, filters: SearchFilters) -> (results: [SearchResult], coverage: SearchCoverage)? {
        try? env?.search.search(text, filters: filters)
    }

    func open(_ r: SearchResult) {
        if r.item.isGoogleNative, let url = r.item.driveURL { NSWorkspace.shared.open(url); return }
        Task {
            do { try await FinderDomain.open(r.revealNode) } catch {
                message = "Couldn't open it from Finder yet (\(error.localizedDescription)). Use Reveal in Finder."
            }
        }
    }

    func reveal(_ r: SearchResult) { Task { await FinderDomain.reveal(r.revealNode) } }
    func openInDrive(_ r: SearchResult) { if let u = r.item.driveURL { NSWorkspace.shared.open(u) } }

    func addToMyFiles(_ r: SearchResult) {
        perform { env in
            let e = try env.layout.addExisting(account: r.item.accountId, file: r.item.fileId)
            self.message = "Added “\(e.name)” to My Files. No second copy was made."
        }
    }

    func requestMove(_ r: SearchResult) {
        moveRequest = MoveRequest(accountId: r.item.accountId, fileId: r.item.fileId,
                                  entryId: r.myFilesEntryIds.first, name: r.item.name)
    }

    // MARK: Transfers

    func plan(_ req: MoveRequest, to dest: String) -> Result<TransferPlan, Error> {
        guard let env else { return .failure(CoreError.notConfigured("database")) }
        return Result { try env.transfers.plan(account: req.accountId, file: req.fileId, to: dest, entryId: req.entryId) }
    }

    func startMove(_ plan: TransferPlan) {
        guard let env else { return }
        do {
            let job = try env.transfers.enqueue(plan)
            selection = .transfers
            reload()
            Task {
                await env.transfers.run(job.id)
                reload()
            }
        } catch { message = error.localizedDescription }
    }

    func confirm(_ job: TransferJob) {
        guard let env else { return }
        perform { try $0.transfers.confirm(job.id) }
        Task { await env.transfers.run(job.id); reload() }
    }

    func cancel(_ job: TransferJob) { perform { try $0.transfers.cancel(job.id) } }

    func retry(_ job: TransferJob) {
        guard let env else { return }
        Task { await env.transfers.retry(job.id); reload() }
    }

    func forget(_ job: TransferJob) { perform { try $0.store.deleteTransfer(job.id) } }

    // MARK: Uploads needing attention

    func chooseAccount(_ u: PendingUpload, account: Account) {
        perform { try $0.uploads.chooseAccount(u.id, account: account.id) }
        FinderDomain.errorsResolved()   // Finder retries the save now
    }

    func cancelUpload(_ u: PendingUpload, saveCopy: Bool) {
        let folder = saveCopy ? chooseFolder(prompt: "Save Copy Here") : nil
        if saveCopy && folder == nil { return }
        perform { try $0.uploads.cancel(u.id, saveCopyTo: folder) }
    }

    func retryUploads() { FinderDomain.errorsResolved(); reload() }

    // MARK: Backup

    func exportBackup() {
        guard let env else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "My Cloud Storage Layout \(Date().formatted(.iso8601.year().month().day())).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try env.backup.export().write(to: url, options: .atomic)
            message = "Layout backup saved. It contains folder paths and file IDs, never sign-in tokens."
        } catch { message = error.localizedDescription }
    }

    func restoreBackup() {
        guard let env else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let report = try await env.backup.restore(try Data(contentsOf: url))
                message = report.summary + (report.missingFiles.isEmpty ? "" : "\nMissing: " + report.missingFiles.prefix(20).joined(separator: ", "))
                reload()
            } catch { message = error.localizedDescription }
        }
    }

    func rebuildFromDrive() {
        perform { env in self.message = try env.backup.rebuildFromDriveMirrors().summary }
    }

    func resetFinderLocation() {
        Task {
            do { try await FinderDomain.reset(); finderStatus = "Finder location re-created." }
            catch { finderStatus = "Could not re-create the Finder location: \(error.localizedDescription)" }
        }
    }

    func calculateMacUsage() {
        Task {
            guard let root = try? await FinderDomain.url(for: .root) else { return }
            let bytes = await Task.detached { LocalUsage.bytesOnDisk(at: root) }.value
            macBytes = bytes
        }
    }

    // MARK: Google Docs export

    func export(_ item: DriveItem, as format: GoogleMime.ExportFormat) {
        guard let env else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(item.name).\(format.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await env.drive(item.accountId).export(item.fileId, mimeType: format.mimeType, to: url)
                message = "Exported a \(format.label) copy to \(url.lastPathComponent)."
            } catch { message = error.localizedDescription }
        }
    }

    // MARK: URLs from Finder and link files

    func handle(url: URL) {
        if url.isFileURL {
            openLinkFile(url)
            return
        }
        guard url.scheme == "mycloudstorage", let env else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "items" })?.value?.split(separator: ",").compactMap { NodeID(raw: String($0)) } ?? []
        switch url.host {
        case "transfers": selection = .transfers
        case "attention": selection = .attention
        case "move":
            if let first = items.first, let target = resolve(first) {
                moveRequest = MoveRequest(accountId: target.account, fileId: target.file, entryId: target.entry,
                                          name: (try? env.store.driveItem(account: target.account, file: target.file))?.name ?? "")
            }
        case "export":
            if let first = items.first, let t = resolve(first), let item = try? env.store.driveItem(account: t.account, file: t.file) {
                exportRequest = ExportRequest(item: item)
            }
        default: selection = .search
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func resolve(_ id: NodeID) -> (account: String, file: String, entry: String?)? {
        switch id {
        case .entry(let e):
            guard let entry = try? env?.store.entry(e), let a = entry.accountId, let f = entry.fileId else { return nil }
            return (a, f, e)
        case .drive(let a, let f): return (a, f, nil)
        default: return nil
        }
    }

    /// Opens a .gdoc/.gsheet/.gslides link file from Finder in the browser.
    func openLinkFile(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let link = json["url"].flatMap(URL.init(string:)) else {
            message = "This link file couldn't be read."
            return
        }
        NSWorkspace.shared.open(link)
    }

    // MARK: Helpers

    private func perform(_ body: (CoreEnvironment) throws -> Void) {
        guard let env else { return }
        do { try body(env); reload() } catch { message = error.localizedDescription }
    }

    private func chooseFolder(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}
