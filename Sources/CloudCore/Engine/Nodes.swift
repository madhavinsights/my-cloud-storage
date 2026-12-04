import Foundation

/// Identity of every item shown in Finder. The raw string is the File Provider item identifier.
///
///     root            My Cloud Storage
///     myfiles         My Cloud Storage/My Files
///     accounts        My Cloud Storage/Accounts
///     acct:<id>       My Cloud Storage/Accounts/<nickname>
///     mf:<entry>      an entry in My Files (folder or file)
///     d:<id>:<file>   a Drive file or folder inside an account folder
///
/// A file in My Files and the same file under Accounts have different identifiers but refer
/// to the same Google account + Drive file ID, so there is only one cloud copy.
public enum NodeID: Hashable, Sendable {
    case root, myFiles, accounts
    case account(String)
    case entry(String)
    case drive(account: String, file: String)

    public init?(raw: String) {
        switch raw {
        case "root": self = .root
        case "myfiles": self = .myFiles
        case "accounts": self = .accounts
        default:
            if raw.hasPrefix("acct:") { self = .account(String(raw.dropFirst(5))); return }
            if raw.hasPrefix("mf:") { self = .entry(String(raw.dropFirst(3))); return }
            if raw.hasPrefix("d:") {
                let parts = raw.dropFirst(2).split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return nil }
                self = .drive(account: parts[0], file: parts[1]); return
            }
            return nil
        }
    }

    public var raw: String {
        switch self {
        case .root: return "root"
        case .myFiles: return "myfiles"
        case .accounts: return "accounts"
        case .account(let a): return "acct:\(a)"
        case .entry(let e): return "mf:\(e)"
        case .drive(let a, let f): return "d:\(a):\(f)"
        }
    }
}

public enum NodeKind: String, Sendable {
    case root, myFiles, accounts, account, layoutFolder, layoutFile, driveFolder, driveFile
}

public struct Node: Sendable, Hashable {
    public var id: NodeID
    public var parent: NodeID
    public var filename: String
    public var kind: NodeKind
    public var size: Int64?
    public var created: Date?
    public var modified: Date?
    public var contentVersion: String
    public var metadataVersion: String
    public var mimeType: String?
    public var accountId: String?
    public var fileId: String?
    public var entryId: String?
    public var isGoogleNative: Bool = false
    public var webLink: String?
    /// Non-nil → shown as "Needs attention" with this reason.
    public var attention: String?
    public var isUploading: Bool = false
    public var canWrite: Bool = false
    public var canRenameOrMove: Bool = false
    public var canAddChildren: Bool = false
    public var canDelete: Bool = false

    public var isFolder: Bool {
        switch kind {
        case .layoutFile, .driveFile: return false
        default: return true
        }
    }
}

public enum FinderNaming {
    /// Finder name for a Drive file: "/" is not allowed in file names (Finder shows ":" as "/"),
    /// native Google files get a link extension, and duplicate names in one Drive folder get a
    /// short ID suffix so each one is distinct in Finder.
    public static func finderName(driveName: String, mime: String, fileId: String, duplicateRank: Int) -> String {
        var base = driveName.replacingOccurrences(of: "/", with: ":")
        if base.isEmpty { base = "Untitled" }
        if duplicateRank > 0 {
            let suffix = " (\(fileId.suffix(6)))"
            let ext = (base as NSString).pathExtension
            if !ext.isEmpty && !GoogleMime.isGoogleNative(mime) && mime != GoogleMime.folder {
                base = (base as NSString).deletingPathExtension + suffix + "." + ext
            } else {
                base += suffix
            }
        }
        if GoogleMime.isGoogleNative(mime) { base += "." + GoogleMime.linkExtension(for: mime) }
        return base
    }

    /// Reverses `finderName` for renames.
    public static func driveName(finderName: String, mime: String) -> String {
        var name = finderName
        if GoogleMime.isGoogleNative(mime) {
            let ext = (name as NSString).pathExtension.lowercased()
            if GoogleMime.linkExtensions.contains(ext) { name = (name as NSString).deletingPathExtension }
        }
        return name.replacingOccurrences(of: ":", with: "/")
    }

    /// Office, LibreOffice and Finder temporary files are kept local.
    public static func isExcluded(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower == ".ds_store" || lower.hasPrefix("~$") || lower.hasPrefix(".~lock.")
            || lower.hasPrefix("._") || lower.hasSuffix(".tmp") || lower == "icon\r"
            || lower.hasPrefix(".sb-") || lower.hasSuffix(".swp")
    }

    /// "Report.pdf" → "Report 2.pdf" → "Report 3.pdf" …
    public static func numbered(_ name: String, _ n: Int) -> String {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
    }
}

/// Turns database rows into Finder nodes. Shared by the extension (item/enumeration) and the
/// app (reveal in Finder, status).
public final class NodeResolver: @unchecked Sendable {
    private let store: Store

    public init(store: Store) { self.store = store }

    public func node(_ id: NodeID) throws -> Node? {
        switch id {
        case .root:
            return Node(id: .root, parent: .root, filename: AppConfig.domainDisplayName, kind: .root,
                        contentVersion: "1", metadataVersion: "1")
        case .myFiles:
            return Node(id: .myFiles, parent: .root, filename: AppConfig.myFilesName, kind: .myFiles,
                        contentVersion: "1", metadataVersion: "1", canAddChildren: true)
        case .accounts:
            return Node(id: .accounts, parent: .root, filename: AppConfig.accountsName, kind: .accounts,
                        contentVersion: "1", metadataVersion: "1")
        case .account(let a):
            guard let acct = try store.account(a), acct.status != .disconnected else { return nil }
            return accountNode(acct, all: try store.accounts())
        case .entry(let e):
            guard let entry = try store.entry(e) else { return nil }
            return try entryNode(entry)
        case .drive(let a, let f):
            guard let acct = try store.account(a), acct.status != .disconnected,
                  let item = try store.driveItem(account: a, file: f), !item.trashed else { return nil }
            return try driveNode(item, account: acct)
        }
    }

    public func children(_ id: NodeID) throws -> [Node] {
        switch id {
        case .root:
            return [try node(.myFiles)!, try node(.accounts)!]
        case .myFiles:
            return try store.entries(parent: LayoutEntry.rootParent).map(entryNode)
        case .entry(let e):
            return try store.entries(parent: e).map(entryNode)
        case .accounts:
            let all = try store.accounts()
            return all.map { accountNode($0, all: all) }
        case .account(let a):
            guard let acct = try store.account(a), acct.status != .disconnected, let root = acct.myDriveRootId else { return [] }
            return try store.driveChildren(account: a, parent: root).map { try driveNode($0, account: acct) }
        case .drive(let a, let f):
            guard let acct = try store.account(a), acct.status != .disconnected else { return [] }
            return try store.driveChildren(account: a, parent: f).map { try driveNode($0, account: acct) }
        }
    }

    // MARK: Builders

    func accountNode(_ a: Account, all: [Account]) -> Node {
        var name = a.displayName.replacingOccurrences(of: "/", with: ":")
        let clashes = all.filter { $0.displayName.lowercased() == a.displayName.lowercased() }.count > 1
        if clashes && !a.nickname.isEmpty { name += " (\(a.email))" }
        var n = Node(id: .account(a.id), parent: .accounts, filename: name, kind: .account,
                     contentVersion: "1", metadataVersion: "\(name)|\(a.status.rawValue)")
        n.accountId = a.id
        n.canAddChildren = a.status == .connected
        if a.status == .needsReconnect { n.attention = "Reconnect \(a.email) in My Cloud Storage" }
        return n
    }

    func entryNode(_ e: LayoutEntry) throws -> Node {
        let parent: NodeID = e.parentId == LayoutEntry.rootParent ? .myFiles : .entry(e.parentId)
        if e.isFolder {
            var n = Node(id: .entry(e.id), parent: parent, filename: e.name, kind: .layoutFolder,
                         created: e.created, modified: e.modified, contentVersion: "1",
                         metadataVersion: "\(e.name)|\(e.parentId)")
            n.entryId = e.id
            n.canRenameOrMove = true; n.canAddChildren = true; n.canDelete = true
            return n
        }
        let item = try e.accountId.flatMap { a in try e.fileId.flatMap { try store.driveItem(account: a, file: $0) } }
        let account = try e.accountId.flatMap { try store.account($0) }
        let upload = try store.unfinishedUpload(entry: e.id)
        var n = Node(id: .entry(e.id), parent: parent, filename: e.name, kind: .layoutFile,
                     size: item?.size ?? upload?.size, created: item?.created ?? e.created,
                     modified: item?.modified ?? e.modified,
                     contentVersion: item?.contentVersion ?? upload.map { "pending:\($0.id)" } ?? "0",
                     metadataVersion: "\(e.name)|\(e.parentId)|\(e.missingReason ?? "")|\(upload?.state.rawValue ?? "")")
        n.entryId = e.id
        n.accountId = e.accountId
        n.fileId = e.fileId
        n.mimeType = item?.mimeType
        n.isGoogleNative = item?.isGoogleNative ?? false
        n.webLink = item?.driveURL?.absoluteString
        n.isUploading = upload?.state.isActive ?? false
        n.canRenameOrMove = true
        n.canDelete = true
        n.canWrite = !(item?.isGoogleNative ?? false) && account?.status == .connected
        n.attention = e.missingReason ?? attention(for: upload) ?? accountAttention(account)
        return n
    }

    func driveNode(_ item: DriveItem, account: Account) throws -> Node {
        let parent: NodeID
        if let p = item.parentId, p != account.myDriveRootId, try store.driveItem(account: account.id, file: p) != nil {
            parent = .drive(account: account.id, file: p)
        } else {
            parent = .account(account.id)
        }
        let rank = try store.duplicateRank(of: item)
        let name = FinderNaming.finderName(driveName: item.name, mime: item.mimeType, fileId: item.fileId, duplicateRank: rank)
        var n = Node(id: .drive(account: account.id, file: item.fileId), parent: parent, filename: name,
                     kind: item.isFolder ? .driveFolder : .driveFile, size: item.isFolder ? nil : item.size,
                     created: item.created, modified: item.modified, contentVersion: item.contentVersion,
                     metadataVersion: "\(name)|\(parent.raw)|\(account.status.rawValue)")
        n.accountId = account.id
        n.fileId = item.fileId
        n.mimeType = item.mimeType
        n.isGoogleNative = item.isGoogleNative
        n.webLink = item.driveURL?.absoluteString
        let connected = account.status == .connected
        n.canRenameOrMove = connected
        n.canDelete = connected
        n.canAddChildren = connected && item.isFolder
        n.canWrite = connected && !item.isGoogleNative && !item.isFolder
        n.attention = accountAttention(account)
        return n
    }

    private func attention(for upload: PendingUpload?) -> String? {
        guard let upload else { return nil }
        switch upload.state {
        case .needsSpace:
            return "Not uploaded: no eligible account has room (short by \(ByteFormat.string(upload.shortfall))). Open My Cloud Storage to choose an account."
        case .needsReconnect: return "Not uploaded: the account needs reconnection."
        case .failed: return "Upload failed: \(upload.lastError ?? "unknown error")."
        default: return nil
        }
    }

    private func accountAttention(_ account: Account?) -> String? {
        guard let account else { return nil }
        switch account.status {
        case .needsReconnect: return "Reconnect \(account.email) to sync this file."
        case .disconnected: return "The account \(account.email) is disconnected."
        case .connected: return nil
        }
    }
}
