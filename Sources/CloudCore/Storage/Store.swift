import Foundation

/// Persistent state shared by the app and the Finder extension:
/// accounts, the metadata index of every connected Drive, the My Files layout, the upload
/// queue, transfer jobs, and a change log that drives Finder updates.
public final class Store: @unchecked Sendable {
    public let db: Database
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(db: Database) throws {
        self.db = db
        try migrate()
    }

    public static func openShared() throws -> Store {
        try Store(db: Database(url: AppConfig.databaseURL))
    }

    public static func inMemory() throws -> Store {
        try Store(db: Database(inMemory: ()))
    }

    // MARK: Schema

    private func migrate() throws {
        let version = try db.scalarInt("PRAGMA user_version")
        if version < 1 {
            try db.executeScript("""
            CREATE TABLE IF NOT EXISTS accounts(
              id TEXT PRIMARY KEY, permission_id TEXT UNIQUE NOT NULL, email TEXT NOT NULL,
              nickname TEXT NOT NULL DEFAULT '', auto_upload INTEGER NOT NULL DEFAULT 1,
              reserve_bytes INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL,
              quota_limit INTEGER, quota_usage INTEGER, quota_drive INTEGER, quota_trash INTEGER, quota_updated REAL,
              root_id TEXT, mirror_root_id TEXT, changes_token TEXT,
              index_state TEXT NOT NULL DEFAULT 'notStarted', indexed_count INTEGER NOT NULL DEFAULT 0,
              index_error TEXT, added_at REAL NOT NULL, sort_order INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS drive_items(
              account_id TEXT NOT NULL, file_id TEXT NOT NULL, name TEXT NOT NULL, name_lc TEXT NOT NULL,
              mime TEXT NOT NULL, size INTEGER, md5 TEXT, modified REAL, created REAL, parent_id TEXT,
              owned_by_me INTEGER NOT NULL DEFAULT 1, owner_email TEXT, trashed INTEGER NOT NULL DEFAULT 0,
              web_link TEXT, head_rev TEXT, entry_tag TEXT, transfer_tag TEXT, upload_tag TEXT,
              PRIMARY KEY(account_id, file_id));
            CREATE INDEX IF NOT EXISTS drive_items_parent ON drive_items(account_id, parent_id);
            CREATE INDEX IF NOT EXISTS drive_items_name ON drive_items(name_lc);
            CREATE INDEX IF NOT EXISTS drive_items_size ON drive_items(size);
            CREATE TABLE IF NOT EXISTS layout_entries(
              id TEXT PRIMARY KEY, parent_id TEXT NOT NULL, name TEXT NOT NULL, name_lc TEXT NOT NULL,
              is_folder INTEGER NOT NULL, account_id TEXT, file_id TEXT,
              created REAL NOT NULL, modified REAL NOT NULL, missing_reason TEXT);
            CREATE UNIQUE INDEX IF NOT EXISTS layout_unique_name ON layout_entries(parent_id, name_lc);
            CREATE INDEX IF NOT EXISTS layout_file ON layout_entries(account_id, file_id);
            CREATE TABLE IF NOT EXISTS mirror_folders(
              entry_id TEXT NOT NULL, account_id TEXT NOT NULL, folder_id TEXT NOT NULL,
              PRIMARY KEY(entry_id, account_id));
            CREATE TABLE IF NOT EXISTS uploads(
              id TEXT PRIMARY KEY, state TEXT NOT NULL, account_id TEXT, promised INTEGER NOT NULL DEFAULT 0,
              target_key TEXT NOT NULL, name_lc TEXT NOT NULL, entry_id TEXT, json TEXT NOT NULL, updated REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS uploads_state ON uploads(state);
            CREATE TABLE IF NOT EXISTS transfers(
              id TEXT PRIMARY KEY, parent_id TEXT, state TEXT NOT NULL, json TEXT NOT NULL, updated REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS change_log(
              seq INTEGER PRIMARY KEY AUTOINCREMENT, identifier TEXT NOT NULL, deleted INTEGER NOT NULL, at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS seen_containers(identifier TEXT PRIMARY KEY, account_id TEXT);
            CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT);
            PRAGMA user_version = 1;
            """)
        }
    }

    // MARK: Key/value

    public func value(_ key: String) throws -> String? {
        try db.query("SELECT value FROM kv WHERE key=?", [key]).first?.string("value")
    }

    public func setValue(_ value: String?, for key: String) throws {
        if let value {
            try db.execute("INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [key, value])
        } else {
            try db.execute("DELETE FROM kv WHERE key=?", [key])
        }
    }

    // MARK: Accounts

    public func accounts(includeDisconnected: Bool = false) throws -> [Account] {
        let sql = includeDisconnected
            ? "SELECT * FROM accounts ORDER BY sort_order, added_at"
            : "SELECT * FROM accounts WHERE status <> 'disconnected' ORDER BY sort_order, added_at"
        return try db.query(sql).map(Self.account)
    }

    public func account(_ id: String) throws -> Account? {
        try db.query("SELECT * FROM accounts WHERE id=?", [id]).first.map(Self.account)
    }

    public func account(permissionId: String) throws -> Account? {
        try db.query("SELECT * FROM accounts WHERE permission_id=?", [permissionId]).first.map(Self.account)
    }

    public func account(email: String) throws -> Account? {
        try db.query("SELECT * FROM accounts WHERE lower(email)=lower(?)", [email]).first.map(Self.account)
    }

    public func occupiedSlots() throws -> Int {
        Int(try db.scalarInt("SELECT COUNT(*) FROM accounts WHERE status <> 'disconnected'"))
    }

    public func save(_ a: Account) throws {
        try db.execute("""
        INSERT INTO accounts(id, permission_id, email, nickname, auto_upload, reserve_bytes, status,
          quota_limit, quota_usage, quota_drive, quota_trash, quota_updated, root_id, mirror_root_id,
          changes_token, index_state, indexed_count, index_error, added_at, sort_order)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET permission_id=excluded.permission_id, email=excluded.email,
          nickname=excluded.nickname, auto_upload=excluded.auto_upload, reserve_bytes=excluded.reserve_bytes,
          status=excluded.status, quota_limit=excluded.quota_limit, quota_usage=excluded.quota_usage,
          quota_drive=excluded.quota_drive, quota_trash=excluded.quota_trash, quota_updated=excluded.quota_updated,
          root_id=excluded.root_id, mirror_root_id=excluded.mirror_root_id, changes_token=excluded.changes_token,
          index_state=excluded.index_state, indexed_count=excluded.indexed_count, index_error=excluded.index_error,
          sort_order=excluded.sort_order
        """, [a.id, a.permissionId, a.email, a.nickname, a.autoUpload, a.reserveBytes, a.status.rawValue,
              a.quota?.limit, a.quota?.usage, a.quota?.usageInDrive, a.quota?.usageInDriveTrash, a.quota?.updated,
              a.myDriveRootId, a.mirrorRootId, a.changesToken, a.indexState.rawValue, a.indexedCount,
              a.indexError, a.addedAt, a.sortOrder])
    }

    /// Applies `change` to the latest stored copy, so concurrent writers don't overwrite each
    /// other's fields with stale values.
    @discardableResult
    public func updateAccount(_ id: String, _ change: (inout Account) -> Void) throws -> Account? {
        try db.transaction {
            guard var a = try account(id) else { return nil }
            change(&a)
            try save(a)
            return a
        }
    }

    private static func account(_ r: Row) -> Account {
        var quota: Quota?
        if let usage = r.int("quota_usage") {
            quota = Quota(limit: r.int("quota_limit"), usage: usage, usageInDrive: r.int("quota_drive") ?? 0,
                          usageInDriveTrash: r.int("quota_trash") ?? 0, updated: r.date("quota_updated") ?? .distantPast)
        }
        return Account(id: r.string("id")!, permissionId: r.string("permission_id")!, email: r.string("email")!,
                       nickname: r.string("nickname") ?? "", autoUpload: r.bool("auto_upload"),
                       reserveBytes: r.int("reserve_bytes") ?? 0,
                       status: AccountStatus(rawValue: r.string("status") ?? "") ?? .connected,
                       quota: quota, myDriveRootId: r.string("root_id"), mirrorRootId: r.string("mirror_root_id"),
                       changesToken: r.string("changes_token"),
                       indexState: IndexState(rawValue: r.string("index_state") ?? "") ?? .notStarted,
                       indexedCount: Int(r.int("indexed_count") ?? 0), indexError: r.string("index_error"),
                       addedAt: r.date("added_at") ?? Date(), sortOrder: Int(r.int("sort_order") ?? 0))
    }

    // MARK: Drive index

    public func upsert(_ items: [DriveItem]) throws {
        guard !items.isEmpty else { return }
        try db.transaction {
            for i in items {
                try db.execute("""
                INSERT INTO drive_items(account_id, file_id, name, name_lc, mime, size, md5, modified, created, parent_id,
                  owned_by_me, owner_email, trashed, web_link, head_rev, entry_tag, transfer_tag, upload_tag)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(account_id, file_id) DO UPDATE SET name=excluded.name, name_lc=excluded.name_lc,
                  mime=excluded.mime, size=excluded.size, md5=excluded.md5, modified=excluded.modified,
                  created=excluded.created, parent_id=excluded.parent_id, owned_by_me=excluded.owned_by_me,
                  owner_email=excluded.owner_email, trashed=excluded.trashed, web_link=excluded.web_link,
                  head_rev=excluded.head_rev, entry_tag=excluded.entry_tag, transfer_tag=excluded.transfer_tag,
                  upload_tag=excluded.upload_tag
                """, [i.accountId, i.fileId, i.name, i.name.lowercased(), i.mimeType, i.size, i.md5, i.modified,
                      i.created, i.parentId, i.ownedByMe, i.ownerEmail, i.trashed, i.webLink, i.headRevision,
                      i.entryTag, i.transferTag, i.uploadTag])
            }
        }
    }

    public func driveItem(account: String, file: String) throws -> DriveItem? {
        try db.query("SELECT * FROM drive_items WHERE account_id=? AND file_id=?", [account, file]).first.map(Self.item)
    }

    public func driveChildren(account: String, parent: String) throws -> [DriveItem] {
        try db.query("SELECT * FROM drive_items WHERE account_id=? AND parent_id=? AND trashed=0 ORDER BY name_lc, file_id",
                     [account, parent]).map(Self.item)
    }

    public func driveItems(account: String) throws -> [DriveItem] {
        try db.query("SELECT * FROM drive_items WHERE account_id=? AND trashed=0", [account]).map(Self.item)
    }

    /// Drive allows duplicate names in one folder; Finder does not. Returns how many siblings
    /// with the same name sort before this file, so each gets a stable distinct Finder name.
    public func duplicateRank(of item: DriveItem) throws -> Int {
        Int(try db.scalarInt("""
        SELECT COUNT(*) FROM drive_items WHERE account_id=? AND parent_id IS ? AND name_lc=? AND trashed=0 AND file_id < ?
        """, [item.accountId, item.parentId, item.name.lowercased(), item.fileId]))
    }

    public func deleteDriveItem(account: String, file: String) throws {
        try db.execute("DELETE FROM drive_items WHERE account_id=? AND file_id=?", [account, file])
    }

    public func deleteDriveItems(account: String) throws {
        try db.execute("DELETE FROM drive_items WHERE account_id=?", [account])
    }

    public func driveItemCount(account: String) throws -> Int {
        Int(try db.scalarInt("SELECT COUNT(*) FROM drive_items WHERE account_id=?", [account]))
    }

    static func item(_ r: Row) -> DriveItem {
        DriveItem(accountId: r.string("account_id")!, fileId: r.string("file_id")!, name: r.string("name")!,
                  mimeType: r.string("mime")!, size: r.int("size"), md5: r.string("md5"), modified: r.date("modified"),
                  created: r.date("created"), parentId: r.string("parent_id"), ownedByMe: r.bool("owned_by_me"),
                  ownerEmail: r.string("owner_email"), trashed: r.bool("trashed"), webLink: r.string("web_link"),
                  headRevision: r.string("head_rev"), entryTag: r.string("entry_tag"),
                  transferTag: r.string("transfer_tag"), uploadTag: r.string("upload_tag"))
    }

    // MARK: My Files layout

    public func entry(_ id: String) throws -> LayoutEntry? {
        try db.query("SELECT * FROM layout_entries WHERE id=?", [id]).first.map(Self.entry)
    }

    public func entries(parent: String) throws -> [LayoutEntry] {
        try db.query("SELECT * FROM layout_entries WHERE parent_id=? ORDER BY name_lc", [parent]).map(Self.entry)
    }

    public func entry(parent: String, name: String) throws -> LayoutEntry? {
        try db.query("SELECT * FROM layout_entries WHERE parent_id=? AND name_lc=?", [parent, name.lowercased()])
            .first.map(Self.entry)
    }

    public func entries(account: String, file: String) throws -> [LayoutEntry] {
        try db.query("SELECT * FROM layout_entries WHERE account_id=? AND file_id=?", [account, file]).map(Self.entry)
    }

    public func entries(account: String) throws -> [LayoutEntry] {
        try db.query("SELECT * FROM layout_entries WHERE account_id=?", [account]).map(Self.entry)
    }

    public func allEntries() throws -> [LayoutEntry] {
        try db.query("SELECT * FROM layout_entries ORDER BY parent_id, name_lc").map(Self.entry)
    }

    public func save(_ e: LayoutEntry) throws {
        try db.execute("""
        INSERT INTO layout_entries(id, parent_id, name, name_lc, is_folder, account_id, file_id, created, modified, missing_reason)
        VALUES(?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET parent_id=excluded.parent_id, name=excluded.name, name_lc=excluded.name_lc,
          is_folder=excluded.is_folder, account_id=excluded.account_id, file_id=excluded.file_id,
          modified=excluded.modified, missing_reason=excluded.missing_reason
        """, [e.id, e.parentId, e.name, e.name.lowercased(), e.isFolder, e.accountId, e.fileId, e.created,
              e.modified, e.missingReason])
    }

    /// Deletes an entry and, for folders, everything under it. Returns removed entry ids.
    @discardableResult
    public func deleteEntryTree(_ id: String) throws -> [String] {
        try db.transaction {
            var removed: [String] = []
            var stack = [id]
            while let next = stack.popLast() {
                removed.append(next)
                stack.append(contentsOf: try db.query("SELECT id FROM layout_entries WHERE parent_id=?", [next])
                    .compactMap { $0.string("id") })
            }
            for r in removed {
                try db.execute("DELETE FROM layout_entries WHERE id=?", [r])
                try db.execute("DELETE FROM mirror_folders WHERE entry_id=?", [r])
            }
            return removed
        }
    }

    /// Path components from My Files down to (and including) the entry.
    public func entryPath(_ id: String) throws -> [String] {
        var parts: [String] = []
        var current: String? = id
        var guardCount = 0
        while let c = current, c != LayoutEntry.rootParent, let e = try entry(c), guardCount < 256 {
            parts.insert(e.name, at: 0)
            current = e.parentId
            guardCount += 1
        }
        return parts
    }

    /// True if `ancestor` is `id` or one of its parents (prevents moving a folder into itself).
    public func isEntry(_ id: String, inside ancestor: String) throws -> Bool {
        var current: String? = id
        while let c = current, c != LayoutEntry.rootParent {
            if c == ancestor { return true }
            current = try entry(c)?.parentId
        }
        return false
    }

    static func entry(_ r: Row) -> LayoutEntry {
        LayoutEntry(id: r.string("id")!, parentId: r.string("parent_id")!, name: r.string("name")!,
                    isFolder: r.bool("is_folder"), accountId: r.string("account_id"), fileId: r.string("file_id"),
                    created: r.date("created") ?? Date(), modified: r.date("modified") ?? Date(),
                    missingReason: r.string("missing_reason"))
    }

    // MARK: Mirror folders (My Files folder ↔ Drive folder in one account)

    public func mirrorFolder(entry: String, account: String) throws -> String? {
        try db.query("SELECT folder_id FROM mirror_folders WHERE entry_id=? AND account_id=?", [entry, account])
            .first?.string("folder_id")
    }

    public func mirrorFolders(entry: String) throws -> [(account: String, folder: String)] {
        try db.query("SELECT account_id, folder_id FROM mirror_folders WHERE entry_id=?", [entry])
            .map { ($0.string("account_id")!, $0.string("folder_id")!) }
    }

    public func setMirrorFolder(entry: String, account: String, folder: String?) throws {
        if let folder {
            try db.execute("""
            INSERT INTO mirror_folders(entry_id, account_id, folder_id) VALUES(?,?,?)
            ON CONFLICT(entry_id, account_id) DO UPDATE SET folder_id=excluded.folder_id
            """, [entry, account, folder])
        } else {
            try db.execute("DELETE FROM mirror_folders WHERE entry_id=? AND account_id=?", [entry, account])
        }
    }

    // MARK: Uploads

    public func save(_ u: PendingUpload) throws {
        var u = u
        u.updated = Date()
        let json = String(data: try encoder.encode(u), encoding: .utf8)!
        try db.execute("""
        INSERT INTO uploads(id, state, account_id, promised, target_key, name_lc, entry_id, json, updated) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET state=excluded.state, account_id=excluded.account_id, promised=excluded.promised,
          target_key=excluded.target_key, name_lc=excluded.name_lc, entry_id=excluded.entry_id, json=excluded.json,
          updated=excluded.updated
        """, [u.id, u.state.rawValue, u.accountId, u.state.isActive ? u.promisedBytes : 0, Self.targetKey(u.target),
              u.name.lowercased(), u.entryId, json, u.updated])
    }

    public func upload(_ id: String) throws -> PendingUpload? {
        try db.query("SELECT json FROM uploads WHERE id=?", [id]).first.flatMap(decodeUpload)
    }

    public func uploads(states: [UploadState]? = nil) throws -> [PendingUpload] {
        let rows: [Row]
        if let states {
            let list = states.map { "'\($0.rawValue)'" }.joined(separator: ",")
            rows = try db.query("SELECT json FROM uploads WHERE state IN (\(list)) ORDER BY updated")
        } else {
            rows = try db.query("SELECT json FROM uploads ORDER BY updated")
        }
        return rows.compactMap(decodeUpload)
    }

    public func unfinishedUploads() throws -> [PendingUpload] {
        try uploads(states: [.waiting, .uploading, .needsSpace, .needsReconnect, .failed])
    }

    /// The system retries a failed createItem with the same parent + name. Matching lets us
    /// reuse the existing staged copy instead of creating a duplicate.
    public func unfinishedUpload(target: PendingUpload.Target, name: String) throws -> PendingUpload? {
        try db.query("""
        SELECT json FROM uploads WHERE target_key=? AND name_lc=? AND state NOT IN ('done','cancelled') ORDER BY updated DESC LIMIT 1
        """, [Self.targetKey(target), name.lowercased()]).first.flatMap(decodeUpload)
    }

    public func unfinishedUpload(entry: String) throws -> PendingUpload? {
        try db.query("SELECT json FROM uploads WHERE entry_id=? AND state NOT IN ('done','cancelled') ORDER BY updated DESC LIMIT 1",
                     [entry]).first.flatMap(decodeUpload)
    }

    /// Space already promised to uploads that are waiting or in progress, per account.
    public func promisedBytesByAccount(excluding uploadId: String? = nil) throws -> [String: Int64] {
        var out: [String: Int64] = [:]
        for r in try db.query("""
            SELECT account_id, SUM(promised) AS total FROM uploads
            WHERE state IN ('waiting','uploading') AND account_id IS NOT NULL AND id IS NOT ?
            GROUP BY account_id
            """, [uploadId]) {
            out[r.string("account_id")!] = r.int("total") ?? 0
        }
        return out
    }

    public func pruneFinishedUploads(olderThan: Date) throws {
        try db.execute("DELETE FROM uploads WHERE state IN ('done','cancelled') AND updated < ?", [olderThan])
    }

    private func decodeUpload(_ r: Row) -> PendingUpload? {
        r.string("json").flatMap { try? decoder.decode(PendingUpload.self, from: Data($0.utf8)) }
    }

    static func targetKey(_ t: PendingUpload.Target) -> String {
        switch t {
        case .myFiles(let p): return "mf:\(p)"
        case .account(let a, let p): return "acct:\(a):\(p)"
        }
    }

    // MARK: Transfers

    public func save(_ j: TransferJob) throws {
        var j = j
        j.updated = Date()
        let json = String(data: try encoder.encode(j), encoding: .utf8)!
        try db.execute("""
        INSERT INTO transfers(id, parent_id, state, json, updated) VALUES(?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET parent_id=excluded.parent_id, state=excluded.state, json=excluded.json, updated=excluded.updated
        """, [j.id, j.parentJobId, j.state.rawValue, json, j.updated])
    }

    public func transfer(_ id: String) throws -> TransferJob? {
        try db.query("SELECT json FROM transfers WHERE id=?", [id]).first.flatMap(decodeTransfer)
    }

    public func transfers(parent: String?) throws -> [TransferJob] {
        try db.query("SELECT json FROM transfers WHERE parent_id IS ? ORDER BY updated DESC", [parent]).compactMap(decodeTransfer)
    }

    public func transfers(states: [TransferState]) throws -> [TransferJob] {
        let list = states.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try db.query("SELECT json FROM transfers WHERE state IN (\(list)) ORDER BY updated").compactMap(decodeTransfer)
    }

    public func deleteTransfer(_ id: String) throws {
        try db.execute("DELETE FROM transfers WHERE id=? OR parent_id=?", [id, id])
    }

    private func decodeTransfer(_ r: Row) -> TransferJob? {
        r.string("json").flatMap { try? decoder.decode(TransferJob.self, from: Data($0.utf8)) }
    }

    // MARK: Change log (Finder sync anchor)

    public func logChange(_ identifiers: [String], deleted: Bool = false) throws {
        guard !identifiers.isEmpty else { return }
        try db.transaction {
            let now = Date()
            for id in Set(identifiers) {
                try db.execute("INSERT INTO change_log(identifier, deleted, at) VALUES(?,?,?)", [id, deleted, now])
            }
        }
    }

    public func currentChangeAnchor() throws -> Int64 {
        try db.scalarInt("SELECT COALESCE(MAX(seq), 0) FROM change_log")
    }

    public func oldestChangeAnchor() throws -> Int64 {
        try db.scalarInt("SELECT COALESCE(MIN(seq), 0) FROM change_log")
    }

    /// Changes after `anchor`, collapsed to the latest state per identifier.
    public func changes(after anchor: Int64, limit: Int = 2000) throws -> (updated: [String], deleted: [String], newAnchor: Int64, more: Bool) {
        let rows = try db.query("SELECT seq, identifier, deleted FROM change_log WHERE seq > ? ORDER BY seq LIMIT ?",
                                [anchor, limit + 1])
        let more = rows.count > limit
        let page = rows.prefix(limit)
        var latest: [String: Bool] = [:]
        var order: [String] = []
        for r in page {
            let id = r.string("identifier")!
            if latest[id] == nil { order.append(id) }
            latest[id] = r.bool("deleted")
        }
        let newAnchor = page.last?.int("seq") ?? anchor
        return (order.filter { latest[$0] == false }, order.filter { latest[$0] == true }, newAnchor, more)
    }

    public func pruneChangeLog(olderThan: Date) throws {
        try db.execute("DELETE FROM change_log WHERE at < ? AND seq < (SELECT MAX(seq) FROM change_log)", [olderThan])
    }

    public func markContainerSeen(_ identifier: String, account: String?) throws {
        try db.execute("INSERT OR IGNORE INTO seen_containers(identifier, account_id) VALUES(?,?)", [identifier, account])
    }

    public func seenContainers(account: String) throws -> [String] {
        try db.query("SELECT identifier FROM seen_containers WHERE account_id=?", [account]).compactMap { $0.string("identifier") }
    }
}
