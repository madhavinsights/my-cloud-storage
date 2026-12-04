import Foundation

/// Operations on the combined My Files folder.
///
/// The layout lives in the local database. Each Google account that stores a My Files file
/// also gets a matching folder path under "My Cloud Storage" in its Drive, so the files are
/// organized sensibly in Drive too and the layout can be rebuilt from Drive if needed.
public final class LayoutService: @unchecked Sendable {
    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    init(env: CoreEnvironment) { self.env = env }

    private var store: Store { env.store }

    // MARK: Local layout operations

    public func createFolder(parent: String, name: String) throws -> LayoutEntry {
        try validateParent(parent)
        if let existing = try store.entry(parent: parent, name: name) {
            if existing.isFolder { return existing }
            throw CoreError.notAllowed("An item named “\(name)” already exists in this folder.")
        }
        let e = LayoutEntry(parentId: parent, name: name, isFolder: true)
        try store.save(e)
        env.changed([.entry(e.id), parentNode(parent)])
        return e
    }

    /// "Add to My Files": references an existing Drive file. No second cloud copy is made.
    public func addExisting(account: String, file: String, parent: String = LayoutEntry.rootParent,
                            preferredName: String? = nil) throws -> LayoutEntry {
        try validateParent(parent)
        guard let item = try store.driveItem(account: account, file: file) else { throw CoreError.notFound }
        if let already = try store.entries(account: account, file: file).first(where: { $0.parentId == parent }) {
            return already
        }
        if item.isFolder {
            // Adding a Drive folder adds its whole subtree (as references).
            let folder = try createFolder(parent: parent, name: uniqueName(parent: parent, preferredName ?? item.name))
            for child in try store.driveChildren(account: account, parent: file) {
                _ = try addExisting(account: account, file: child.fileId, parent: folder.id)
            }
            return folder
        }
        let base = preferredName ?? FinderNaming.finderName(driveName: item.name, mime: item.mimeType,
                                                            fileId: item.fileId, duplicateRank: 0)
        let e = LayoutEntry(parentId: parent, name: try uniqueName(parent: parent, base), isFolder: false,
                            accountId: account, fileId: file)
        try store.save(e)
        env.changed([.entry(e.id), parentNode(parent)])
        return e
    }

    /// "Remove from My Files": deletes only the entry (and for folders, the entries inside).
    /// The cloud files stay where they are and remain visible under Accounts.
    public func remove(_ entryId: String) throws {
        guard let e = try store.entry(entryId) else { return }
        let removed = try store.deleteEntryTree(entryId)
        env.changed(removed.map { .entry($0) }, deleted: true)
        env.changed([parentNode(e.parentId)])
    }

    /// Renames an entry. For files the Drive file is renamed too (metadata only, no re-upload).
    /// For folders, the matching Drive folders are renamed in every account.
    @discardableResult
    public func rename(_ entryId: String, to newName: String) async throws -> LayoutEntry {
        guard var e = try store.entry(entryId) else { throw CoreError.notFound }
        guard e.name != newName else { return e }
        if let clash = try store.entry(parent: e.parentId, name: newName), clash.id != e.id {
            throw CoreError.notAllowed("An item named “\(newName)” already exists in this folder.")
        }
        e.name = newName
        e.modified = Date()
        try store.save(e)
        env.changed([.entry(e.id)])
        if e.isFolder {
            for (account, folder) in try store.mirrorFolders(entry: e.id) {
                do {
                    let f = try await env.drive(account).update(folder, name: newName, addParents: [], removeParents: [],
                                                                 trashed: nil, appProperties: nil)
                    try store.upsert([f.toItem(accountId: account)])
                    env.changed([.drive(account: account, file: folder)])
                } catch CoreError.notFound {
                    try store.setMirrorFolder(entry: e.id, account: account, folder: nil)
                }
            }
        } else if let account = e.accountId, let file = e.fileId, let item = try store.driveItem(account: account, file: file) {
            let driveName = FinderNaming.driveName(finderName: newName, mime: item.mimeType)
            let f = try await env.drive(account).update(file, name: driveName, addParents: [], removeParents: [],
                                                         trashed: nil, appProperties: nil)
            try store.upsert([f.toItem(accountId: account)])
            env.changed(env.nodeIDs(account: account, file: file))
        }
        return e
    }

    /// Moves an entry to another My Files folder. The Drive file (or mirror folders) are
    /// re-parented to match; the storage account does not change.
    @discardableResult
    public func move(_ entryId: String, to newParent: String) async throws -> LayoutEntry {
        guard var e = try store.entry(entryId) else { throw CoreError.notFound }
        guard e.parentId != newParent else { return e }
        try validateParent(newParent)
        if e.isFolder, newParent != LayoutEntry.rootParent, try store.isEntry(newParent, inside: e.id) {
            throw CoreError.notAllowed("A folder can't be moved inside itself.")
        }
        if let clash = try store.entry(parent: newParent, name: e.name), clash.id != e.id {
            throw CoreError.notAllowed("An item named “\(e.name)” already exists in the destination.")
        }
        let oldParent = e.parentId
        e.parentId = newParent
        e.modified = Date()
        try store.save(e)
        env.changed([.entry(e.id), parentNode(oldParent), parentNode(newParent)])

        if e.isFolder {
            for (account, folder) in try store.mirrorFolders(entry: e.id) {
                let target = try await ensureMirrorFolder(layoutFolder: newParent, account: account)
                let current = try store.driveItem(account: account, file: folder)?.parentId
                let f = try await env.drive(account).update(folder, name: nil, addParents: [target],
                                                             removeParents: current.map { [$0] } ?? [], trashed: nil, appProperties: nil)
                try store.upsert([f.toItem(accountId: account)])
                env.changed([.drive(account: account, file: folder)])
            }
        } else if let account = e.accountId, let file = e.fileId,
                  let item = try store.driveItem(account: account, file: file), item.ownedByMe {
            let target = try await ensureMirrorFolder(layoutFolder: newParent, account: account)
            if item.parentId != target {
                let f = try await env.drive(account).update(file, name: nil, addParents: [target],
                                                             removeParents: item.parentId.map { [$0] } ?? [],
                                                             trashed: nil, appProperties: nil)
                try store.upsert([f.toItem(accountId: account)])
                env.changed(env.nodeIDs(account: account, file: file))
            }
        }
        return e
    }

    // MARK: Drive mirror folders

    /// Drive folder in `account` that mirrors the My Files folder `layoutFolder`, created on demand.
    public func ensureMirrorFolder(layoutFolder: String, account: String) async throws -> String {
        if layoutFolder == LayoutEntry.rootParent { return try await ensureMirrorRoot(account: account) }
        if let existing = try store.mirrorFolder(entry: layoutFolder, account: account),
           let item = try store.driveItem(account: account, file: existing), !item.trashed {
            return existing
        }
        guard let e = try store.entry(layoutFolder), e.isFolder else { throw CoreError.notFound }
        let parentDrive = try await ensureMirrorFolder(layoutFolder: e.parentId, account: account)
        let drive = try env.drive(account)
        let q = "'\(parentDrive)' in parents and name='\(DriveQuery.escape(e.name))' and mimeType='\(GoogleMime.folder)' and trashed=false"
        let folder: DriveFile
        if let found = try await drive.listFiles(query: q, pageToken: nil, pageSize: 5).files.first {
            folder = found
        } else {
            folder = try await drive.createFolder(name: e.name, parent: parentDrive, appProperties: [AppProperty.entry: e.id])
        }
        try store.upsert([folder.toItem(accountId: account)])
        try store.setMirrorFolder(entry: e.id, account: account, folder: folder.id)
        env.changed([.drive(account: account, file: folder.id)])
        return folder.id
    }

    /// The "My Cloud Storage" folder at the top of the account's My Drive.
    public func ensureMirrorRoot(account: String) async throws -> String {
        guard let acct = try store.account(account) else { throw CoreError.notFound }
        if let id = acct.mirrorRootId, let item = try store.driveItem(account: account, file: id), !item.trashed {
            return id
        }
        let drive = try env.drive(account)
        let folder: DriveFile
        if let found = try await drive.findByAppProperty(AppProperty.mirrorRoot, "1").first {
            folder = found
        } else {
            folder = try await drive.createFolder(name: AppConfig.driveMirrorFolderName, parent: "root",
                                                  appProperties: [AppProperty.mirrorRoot: "1"])
        }
        try store.upsert([folder.toItem(accountId: account)])
        try store.updateAccount(account) { $0.mirrorRootId = folder.id }
        env.changed([.drive(account: account, file: folder.id)])
        return folder.id
    }

    // MARK: Helpers

    public func uniqueName(parent: String, _ name: String) throws -> String {
        var candidate = name
        var n = 2
        while try store.entry(parent: parent, name: candidate) != nil {
            candidate = FinderNaming.numbered(name, n)
            n += 1
        }
        return candidate
    }

    /// Accounts that already hold files in this My Files folder, most files first.
    public func preferredAccounts(forFolder parent: String) throws -> [String] {
        let rows = try store.db.query("""
        SELECT account_id, COUNT(*) AS n FROM layout_entries
        WHERE parent_id=? AND is_folder=0 AND account_id IS NOT NULL GROUP BY account_id ORDER BY n DESC
        """, [parent])
        return rows.compactMap { $0.string("account_id") }
    }

    func parentNode(_ parent: String) -> NodeID {
        parent == LayoutEntry.rootParent ? .myFiles : .entry(parent)
    }

    private func validateParent(_ parent: String) throws {
        if parent == LayoutEntry.rootParent { return }
        guard let p = try store.entry(parent), p.isFolder else {
            throw CoreError.notAllowed("The destination folder no longer exists.")
        }
    }
}
