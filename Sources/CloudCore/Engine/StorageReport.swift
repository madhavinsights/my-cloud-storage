import Foundation

public struct StorageAccountRow: Identifiable, Hashable, Sendable {
    public var id: String { account.id }
    public var account: Account
    public var limit: Int64?
    public var used: Int64
    public var drive: Int64
    public var otherGoogle: Int64
    public var trash: Int64
    public var free: Int64?
    public var reserved: Int64
    public var promised: Int64
    public var available: Int64
    public var eligibleForAutomatic: Bool
    public var ineligibleReason: String?

    public var fractionUsed: Double {
        guard let limit, limit > 0 else { return 0 }
        return min(1, Double(used) / Double(limit))
    }
    public var isNearlyFull: Bool { fractionUsed >= 0.9 }
}

public struct FolderUsage: Identifiable, Hashable, Sendable {
    public var id: String { "\(accountId):\(fileId)" }
    public var accountId: String
    public var fileId: String
    public var name: String
    public var path: String
    public var size: Int64
}

/// Answers: how much can I use today, the largest file I can save, which account is nearly
/// full, and what would free the most space.
public struct StorageReport: Sendable {
    public var rows: [StorageAccountRow]
    public var usableToday: Int64
    public var largestSingleFile: Int64
    public var largestFiles: [(item: DriveItem, account: Account)]
    public var largestFolders: [FolderUsage]
    public var byCategory: [(category: FileCategory, bytes: Int64)]
    public var trashTotal: Int64

    public static func build(store: Store, topN: Int = 25) throws -> StorageReport {
        let accounts = try store.accounts()
        let promised = try store.promisedBytesByAccount()
        let automaticCaps = Placement.capacities(accounts: accounts, promised: promised, automatic: true)
        let explicitCaps = Placement.capacities(accounts: accounts, promised: promised, automatic: false)
        let rows: [StorageAccountRow] = accounts.enumerated().map { i, a in
            let q = a.quota
            return StorageAccountRow(account: a, limit: q?.limit, used: q?.usage ?? 0, drive: q?.usageInDrive ?? 0,
                                     otherGoogle: q?.otherGoogleStorage ?? 0, trash: q?.usageInDriveTrash ?? 0,
                                     free: q?.free, reserved: a.reserveBytes, promised: promised[a.id] ?? 0,
                                     available: explicitCaps[i].eligible ? explicitCaps[i].available : 0,
                                     eligibleForAutomatic: automaticCaps[i].eligible,
                                     ineligibleReason: automaticCaps[i].ineligibleReason)
        }
        let summary = Placement.summary(automaticCaps)
        let byId = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let ids = accounts.map(\.id)
        guard !ids.isEmpty else {
            return StorageReport(rows: [], usableToday: 0, largestSingleFile: 0, largestFiles: [], largestFolders: [],
                                 byCategory: [], trashTotal: 0)
        }
        let inList = "(\(ids.map { _ in "?" }.joined(separator: ",")))"

        let largest = try store.db.query("""
            SELECT * FROM drive_items WHERE trashed=0 AND owned_by_me=1 AND size IS NOT NULL AND account_id IN \(inList)
            ORDER BY size DESC LIMIT \(topN)
            """, ids).map(Store.item).compactMap { item in byId[item.accountId].map { (item, $0) } }

        // Folder totals: add each owned file's size to every folder above it.
        var folderTotals: [String: Int64] = [:]
        var parents: [String: String] = [:]
        var names: [String: String] = [:]
        var categories: [FileCategory: Int64] = [:]
        for r in try store.db.query("SELECT account_id, file_id, parent_id, name, mime, size, owned_by_me FROM drive_items WHERE trashed=0 AND account_id IN \(inList)", ids) {
            let a = r.string("account_id")!, f = r.string("file_id")!
            let key = "\(a):\(f)"
            if let p = r.string("parent_id") { parents[key] = "\(a):\(p)" }
            if r.string("mime") == GoogleMime.folder { names[key] = r.string("name") }
            guard r.bool("owned_by_me"), let size = r.int("size"), size > 0 else { continue }
            categories[FileCategory.of(name: r.string("name") ?? "", mime: r.string("mime") ?? ""), default: 0] += size
            var current = parents[key]
            var depth = 0
            while let c = current, depth < 64 {
                folderTotals[c, default: 0] += size
                current = parents[c]
                depth += 1
            }
        }
        // parents[] may have been filled after a child was processed; do a second pass for accuracy.
        if folderTotals.isEmpty == false {
            folderTotals.removeAll()
            for r in try store.db.query("SELECT account_id, file_id, size FROM drive_items WHERE trashed=0 AND owned_by_me=1 AND size > 0 AND account_id IN \(inList)", ids) {
                var current = parents["\(r.string("account_id")!):\(r.string("file_id")!)"]
                var depth = 0
                while let c = current, depth < 64 {
                    folderTotals[c, default: 0] += r.int("size") ?? 0
                    current = parents[c]
                    depth += 1
                }
            }
        }
        let folders: [FolderUsage] = folderTotals.compactMap { key, size in
            guard let name = names[key] else { return nil }   // skips My Drive root
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            var path: [String] = [name]
            var current = parents[key]
            while let c = current, let n = names[c], path.count < 64 { path.insert(n, at: 0); current = parents[c] }
            return FolderUsage(accountId: parts[0], fileId: parts[1], name: name, path: path.joined(separator: "/"), size: size)
        }.sorted { $0.size > $1.size }

        return StorageReport(rows: rows, usableToday: summary.usable, largestSingleFile: summary.largestFile,
                             largestFiles: largest, largestFolders: Array(folders.prefix(topN)),
                             byCategory: categories.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 },
                             trashTotal: rows.reduce(0) { $0 + $1.trash })
    }
}

/// Space used on this Mac by downloaded copies (separate from cloud usage).
public enum LocalUsage {
    /// Sums allocated sizes under the Finder location. Cloud-only (dataless) files take no space.
    public static func bytesOnDisk(at root: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                     options: [.skipsPackageDescendants]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e {
            if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
                total += Int64(v.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }
}
