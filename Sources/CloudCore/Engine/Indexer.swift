import Foundation

/// Keeps a local index of file *details* (never contents) for every connected account, so
/// search across all accounts is instant and works for files never opened on this Mac.
/// Initial build: list every file. Afterwards: Drive's changes feed picks up files renamed,
/// moved or deleted directly in Google Drive.
public final class Indexer: @unchecked Sendable {
    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    private let running = NSMutableSet()
    private let lock = NSLock()

    init(env: CoreEnvironment) { self.env = env }
    private var store: Store { env.store }

    private func begin(_ key: String) -> Bool {
        lock.withLock {
            if running.contains(key) { return false }
            running.add(key); return true
        }
    }
    private func end(_ key: String) { lock.withLock { running.remove(key) } }

    /// Brings every account up to date: full index where needed, changes feed otherwise.
    /// Each account is independent; one failing account doesn't stop the rest.
    public func syncAll(minInterval: TimeInterval = 20) async {
        let accounts = ((try? store.accounts()) ?? []).filter { $0.status == .connected }
        await withTaskGroup(of: Void.self) { group in
            for a in accounts {
                group.addTask {
                    if a.indexState == .ready, a.changesToken != nil {
                        try? await self.syncChanges(a.id, minInterval: minInterval)
                    } else if a.indexState != .indexing || !self.isRunning(a.id) {
                        await self.fullIndex(a.id)
                    }
                }
            }
        }
    }

    private func isRunning(_ id: String) -> Bool { lock.withLock { running.contains("full:\(id)") } }

    public func fullIndex(_ accountId: String) async {
        guard begin("full:\(accountId)") else { return }
        defer { end("full:\(accountId)") }
        do {
            try store.updateAccount(accountId) { a in
                a.indexState = .indexing; a.indexedCount = 0; a.indexError = nil
            }
            env.changed([.account(accountId)])
            let drive = try env.drive(accountId)
            let startToken = try await drive.startPageToken()
            let root = try await drive.getFile("root")
            try store.updateAccount(accountId) { $0.myDriveRootId = root.id }

            let previous = Set(try store.db.query("SELECT file_id FROM drive_items WHERE account_id=?", [accountId])
                .compactMap { $0.string("file_id") })
            var seen = Set<String>()
            var token: String?
            var count = 0
            repeat {
                let page = try await drive.listFiles(query: "trashed=false", pageToken: token, pageSize: 1000)
                try store.upsert(page.files.map { $0.toItem(accountId: accountId) })
                seen.formUnion(page.files.map(\.id))
                count += page.files.count
                token = page.nextPageToken
                try store.updateAccount(accountId) { $0.indexedCount = count }
            } while token != nil

            for stale in previous.subtracting(seen) {
                try store.deleteDriveItem(account: accountId, file: stale)
            }
            try store.updateAccount(accountId) { a in
                a.changesToken = startToken
                a.indexState = .ready
                a.indexedCount = count
            }
            // Refresh folders Finder has already shown, so they get the complete listing.
            var refresh: [NodeID] = [.account(accountId)]
            for raw in try store.seenContainers(account: accountId) {
                guard let id = NodeID(raw: raw) else { continue }
                refresh.append(id)
                refresh += try env.nodes.children(id).map(\.id)
            }
            env.changed(refresh)
            env.changed(previous.subtracting(seen).map { .drive(account: accountId, file: $0) }, deleted: true)
            Log.sync.info("Indexed \(count) items for account")
        } catch {
            _ = try? store.updateAccount(accountId) { a in
                a.indexState = .failed
                a.indexError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            }
            env.changed([.account(accountId)])
        }
    }

    /// Applies Drive's changes feed since the last check.
    public func syncChanges(_ accountId: String, minInterval: TimeInterval = 0) async throws {
        let key = "lastChanges:\(accountId)"
        if minInterval > 0, let last = try store.value(key).flatMap(Double.init),
           Date().timeIntervalSince1970 - last < minInterval { return }
        guard begin("changes:\(accountId)") else { return }
        defer { end("changes:\(accountId)") }
        guard let account = try store.account(accountId), var token = account.changesToken else {
            await fullIndex(accountId); return
        }
        let drive = try env.drive(accountId)
        var updated: [NodeID] = []
        var deleted: [NodeID] = []
        while true {
            let page: DriveChangeList
            do { page = try await drive.changes(pageToken: token) } catch CoreError.notFound {
                // Token expired: rebuild.
                try store.updateAccount(accountId) { $0.changesToken = nil; $0.indexState = .notStarted }
                await fullIndex(accountId); return
            }
            for change in page.changes {
                guard let fileId = change.fileId ?? change.file?.id else { continue }
                if change.removed == true || change.file?.trashed == true {
                    let wasTrashed = change.file?.trashed == true
                    try store.deleteDriveItem(account: accountId, file: fileId)
                    deleted.append(.drive(account: accountId, file: fileId))
                    for var e in try store.entries(account: accountId, file: fileId) {
                        e.missingReason = wasTrashed ? "This file was moved to the Trash in Google Drive."
                                                     : "This file was deleted or is no longer shared with this account."
                        try store.save(e)
                        updated.append(.entry(e.id))
                    }
                } else if let file = change.file {
                    let old = try store.driveItem(account: accountId, file: fileId)
                    let item = file.toItem(accountId: accountId)
                    try store.upsert([item])
                    updated.append(.drive(account: accountId, file: fileId))
                    for var e in try store.entries(account: accountId, file: fileId) {
                        var dirty = false
                        if e.missingReason != nil { e.missingReason = nil; dirty = true }
                        if let old, old.name != item.name {
                            let newName = FinderNaming.finderName(driveName: item.name, mime: item.mimeType,
                                                                  fileId: item.fileId, duplicateRank: 0)
                            if try store.entry(parent: e.parentId, name: newName) == nil { e.name = newName; dirty = true }
                        }
                        if dirty { try store.save(e) }
                        updated.append(.entry(e.id))
                    }
                }
            }
            if let next = page.nextPageToken {
                token = next
            } else {
                token = page.newStartPageToken ?? token
                break
            }
        }
        let finalToken = token
        try store.updateAccount(accountId) { $0.changesToken = finalToken }
        try store.setValue(String(Date().timeIntervalSince1970), for: key)
        env.changed(deleted, deleted: true)
        env.changed(updated)
    }
}
