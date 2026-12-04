import Foundation

/// Versioned, portable backup of the My Files layout. Contains folder paths and the
/// (account email, Drive file ID) behind each file. Never contains sign-in tokens.
public struct LayoutBackup: Codable, Sendable {
    public static let formatName = "com.mycloudstorage.layout"
    public static let currentVersion = 1

    public struct AccountRecord: Codable, Sendable, Hashable {
        public var email: String
        public var nickname: String
        public var autoUpload: Bool
        public var reserveBytes: Int64
    }

    public struct EntryRecord: Codable, Sendable, Hashable {
        public var id: String
        public var parentId: String
        public var name: String
        public var isFolder: Bool
        public var accountEmail: String?
        public var fileId: String?
        public var size: Int64?
        public var md5: String?
        /// Human-readable path, for reports.
        public var path: String
    }

    public var format: String
    public var version: Int
    public var createdAt: Date
    public var accounts: [AccountRecord]
    public var entries: [EntryRecord]
}

public struct RestoreReport: Sendable {
    public var foldersRestored = 0
    public var filesRestored = 0
    public var filesRelinked = 0          // found by tag after moving in Drive
    public var missingFiles: [String] = []        // paths
    public var waitingForAccounts: [String: Int] = [:]   // email → files
    public var alreadyPresent = 0

    public var summary: String {
        var s = "Restored \(foldersRestored) folders and \(filesRestored + filesRelinked) files."
        if alreadyPresent > 0 { s += " \(alreadyPresent) were already present." }
        if !missingFiles.isEmpty { s += " \(missingFiles.count) files could not be found in Google Drive." }
        if !waitingForAccounts.isEmpty {
            s += " \(waitingForAccounts.values.reduce(0, +)) files are waiting for accounts that aren't connected: "
                + waitingForAccounts.keys.sorted().joined(separator: ", ") + ". Connect them and run Restore again."
        }
        return s
    }
}

public final class LayoutBackupService: @unchecked Sendable {
    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    init(env: CoreEnvironment) { self.env = env }
    private var store: Store { env.store }

    public func export() throws -> Data {
        let accounts = try store.accounts(includeDisconnected: true)
        let byId = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let entries = try store.allEntries().map { e -> LayoutBackup.EntryRecord in
            let item = try e.accountId.flatMap { a in try e.fileId.flatMap { try store.driveItem(account: a, file: $0) } }
            return LayoutBackup.EntryRecord(id: e.id, parentId: e.parentId, name: e.name, isFolder: e.isFolder,
                                            accountEmail: e.accountId.flatMap { byId[$0]?.email }, fileId: e.fileId,
                                            size: item?.size, md5: item?.md5,
                                            path: (try store.entryPath(e.id)).joined(separator: "/"))
        }
        let backup = LayoutBackup(format: LayoutBackup.formatName, version: LayoutBackup.currentVersion, createdAt: Date(),
                                  accounts: accounts.map { .init(email: $0.email, nickname: $0.nickname,
                                                                  autoUpload: $0.autoUpload, reserveBytes: $0.reserveBytes) },
                                  entries: entries)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(backup)
    }

    public static func decode(_ data: Data) throws -> LayoutBackup {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let b = try dec.decode(LayoutBackup.self, from: data)
        guard b.format == LayoutBackup.formatName else { throw CoreError.notAllowed("This file is not a My Cloud Storage layout backup.") }
        guard b.version <= LayoutBackup.currentVersion else {
            throw CoreError.notAllowed("This backup was made by a newer version of My Cloud Storage (format \(b.version)).")
        }
        return b
    }

    /// Rebuilds folder paths and file links. Safe to run more than once: entries already present
    /// are skipped, and files for accounts not yet connected are reported so the restore can be
    /// run again after connecting them.
    /// - Parameter verifyWithDrive: check each file still exists (and find it by its tag if it moved).
    public func restore(_ data: Data, verifyWithDrive: Bool = true) async throws -> RestoreReport {
        let backup = try Self.decode(data)
        var report = RestoreReport()
        let accounts = try store.accounts()
        let byEmail = Dictionary(accounts.map { ($0.email.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })

        for rec in backup.accounts {
            if let a = byEmail[rec.email.lowercased()] {
                try store.updateAccount(a.id) { x in
                    if x.nickname.isEmpty { x.nickname = rec.nickname }
                    x.autoUpload = rec.autoUpload
                    x.reserveBytes = rec.reserveBytes
                }
            }
        }

        // Parents before children.
        let children = Dictionary(grouping: backup.entries, by: \.parentId)
        var queue = children[LayoutEntry.rootParent] ?? []
        var idMap: [String: String] = [LayoutEntry.rootParent: LayoutEntry.rootParent]
        var changed: [NodeID] = [.myFiles]

        while !queue.isEmpty {
            let rec = queue.removeFirst()
            guard let parent = idMap[rec.parentId] else { continue }
            if rec.isFolder {
                let existing = try store.entry(rec.id) ?? store.entry(parent: parent, name: rec.name)
                if let existing, existing.isFolder {
                    idMap[rec.id] = existing.id
                } else {
                    let name = try env.layout.uniqueName(parent: parent, rec.name)
                    let e = LayoutEntry(id: rec.id, parentId: parent, name: name, isFolder: true)
                    try store.save(e)
                    idMap[rec.id] = e.id
                    report.foldersRestored += 1
                    changed.append(.entry(e.id))
                }
                queue += children[rec.id] ?? []
                continue
            }
            if try store.entry(rec.id) != nil { report.alreadyPresent += 1; continue }
            guard let email = rec.accountEmail, let fileId = rec.fileId else { report.missingFiles.append(rec.path); continue }
            guard let account = byEmail[email.lowercased()] else {
                report.waitingForAccounts[email, default: 0] += 1
                continue
            }
            var target: (account: String, file: String)? = (account.id, fileId)
            var relinked = false
            if verifyWithDrive {
                target = try await locate(fileId: fileId, entryId: rec.id, preferred: account, all: accounts)
                relinked = target != nil && (target!.account != account.id || target!.file != fileId)
            }
            guard let found = target else { report.missingFiles.append(rec.path); continue }
            let name = try env.layout.uniqueName(parent: parent, rec.name)
            let e = LayoutEntry(id: rec.id, parentId: parent, name: name, isFolder: false,
                                accountId: found.account, fileId: found.file)
            try store.save(e)
            changed.append(.entry(e.id))
            if relinked { report.filesRelinked += 1 } else { report.filesRestored += 1 }
        }
        env.changed(changed)
        return report
    }

    /// Finds the file: first by ID in the expected account, then by its My Files tag in any account.
    private func locate(fileId: String, entryId: String, preferred: Account, all: [Account]) async throws -> (account: String, file: String)? {
        if let drive = try? env.drive(preferred.id), let f = try? await drive.getFile(fileId), f.trashed != true {
            try store.upsert([f.toItem(accountId: preferred.id)])
            return (preferred.id, f.id)
        }
        for a in [preferred] + all.filter({ $0.id != preferred.id }) where a.status == .connected {
            guard let drive = try? env.drive(a.id),
                  let f = try? await drive.findByAppProperty(AppProperty.entry, entryId).first else { continue }
            try store.upsert([f.toItem(accountId: a.id)])
            return (a.id, f.id)
        }
        return nil
    }

    /// Without a backup: rebuilds My Files from the "My Cloud Storage" folder each account keeps
    /// in its Drive (the app files every upload there under its My Files path).
    public func rebuildFromDriveMirrors() throws -> RestoreReport {
        var report = RestoreReport()
        for account in try store.accounts() where account.status == .connected {
            guard let root = try account.mirrorRootId ?? (store.db.query(
                "SELECT file_id FROM drive_items WHERE account_id=? AND mime=? AND name=? AND parent_id=? AND trashed=0 LIMIT 1",
                [account.id, GoogleMime.folder, AppConfig.driveMirrorFolderName, account.myDriveRootId]).first?.string("file_id"))
            else { continue }
            try adopt(account: account.id, driveFolder: root, layoutParent: LayoutEntry.rootParent, report: &report)
        }
        env.changed([.myFiles])
        return report
    }

    private func adopt(account: String, driveFolder: String, layoutParent: String, report: inout RestoreReport) throws {
        for item in try store.driveChildren(account: account, parent: driveFolder) {
            if item.isFolder {
                let folder: LayoutEntry
                if let existing = try store.entry(parent: layoutParent, name: item.name), existing.isFolder {
                    folder = existing
                } else {
                    folder = LayoutEntry(id: item.entryTag ?? UUID().uuidString, parentId: layoutParent, name: item.name, isFolder: true)
                    try store.save(folder)
                    report.foldersRestored += 1
                }
                try store.setMirrorFolder(entry: folder.id, account: account, folder: item.fileId)
                try adopt(account: account, driveFolder: item.fileId, layoutParent: folder.id, report: &report)
            } else {
                if !(try store.entries(account: account, file: item.fileId)).isEmpty { report.alreadyPresent += 1; continue }
                let name = try env.layout.uniqueName(parent: layoutParent,
                    FinderNaming.finderName(driveName: item.name, mime: item.mimeType, fileId: item.fileId, duplicateRank: 0))
                try store.save(LayoutEntry(id: item.entryTag ?? UUID().uuidString, parentId: layoutParent, name: name,
                                           isFolder: false, accountId: account, fileId: item.fileId))
                report.filesRestored += 1
            }
        }
    }
}
