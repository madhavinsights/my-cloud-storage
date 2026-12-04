import Foundation

public enum OwnerFilter: Hashable, Sendable {
    case any, me, others
    case email(String)
}

public struct SearchFilters: Hashable, Sendable {
    public var accountIds: Set<String> = []          // empty = all accounts
    public var category: FileCategory?
    public var minSize: Int64?
    public var maxSize: Int64?
    public var modifiedAfter: Date?
    public var modifiedBefore: Date?
    public var owner: OwnerFilter = .any
    /// Also return files inside folders whose names match (e.g. "TechAxis").
    public var includeFolderContents = true
    public init() {}
}

public struct SearchResult: Identifiable, Hashable, Sendable {
    public var id: String { "\(item.accountId):\(item.fileId)" }
    public var item: DriveItem
    public var accountNickname: String
    public var accountEmail: String
    /// e.g. "My Drive/Teaching/TechAxis"
    public var drivePath: String
    /// e.g. ["My Files/Teaching/TechAxis/December"]
    public var myFilesPaths: [String]
    public var myFilesEntryIds: [String]
    /// Set when the file matched because a folder above it matched.
    public var matchedFolder: String?
    public var rank: Int

    /// Finder item to reveal: the My Files entry when there is one, else the account view.
    public var revealNode: NodeID {
        if let e = myFilesEntryIds.first { return .entry(e) }
        return .drive(account: item.accountId, file: item.fileId)
    }
}

public struct SearchCoverage: Sendable, Equatable {
    public var total: Int
    public var checked: [String]
    public var indexing: [String]
    public var needsReconnect: [String]
    public var failed: [String]

    public var isComplete: Bool { indexing.isEmpty && needsReconnect.isEmpty && failed.isEmpty }

    /// "No matches across all 20 accounts" vs. "No matches in the 17 accounts checked; …".
    public var noMatchesMessage: String {
        if isComplete {
            return "No matches across all \(total) account\(total == 1 ? "" : "s")"
        }
        var parts: [String] = []
        if !indexing.isEmpty { parts.append("\(indexing.count) \(indexing.count == 1 ? "is" : "are") still indexing") }
        if !needsReconnect.isEmpty { parts.append("\(needsReconnect.count) need\(needsReconnect.count == 1 ? "s" : "") reconnection") }
        if !failed.isEmpty { parts.append("\(failed.count) could not be indexed") }
        let list = parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " and " + parts.last! : parts.first ?? ""
        return "No matches in the \(checked.count) account\(checked.count == 1 ? "" : "s") checked; \(list)"
    }

    /// Shown under results when some accounts weren't searched completely.
    public var partialNote: String? {
        guard !isComplete else { return nil }
        return noMatchesMessage.replacingOccurrences(of: "No matches in", with: "Searched").replacingOccurrences(of: " checked;", with: " fully;")
    }
}

/// Filename and folder-name search across every connected account, from the local index.
public final class SearchEngine: @unchecked Sendable {
    private let store: Store
    public init(store: Store) { self.store = store }

    public func coverage(filters: SearchFilters = SearchFilters()) throws -> SearchCoverage {
        let accounts = try store.accounts().filter { filters.accountIds.isEmpty || filters.accountIds.contains($0.id) }
        var c = SearchCoverage(total: accounts.count, checked: [], indexing: [], needsReconnect: [], failed: [])
        for a in accounts {
            if a.status == .needsReconnect { c.needsReconnect.append(a.displayName) }
            else if a.indexState == .ready { c.checked.append(a.displayName) }
            else if a.indexState == .failed { c.failed.append(a.displayName) }
            else { c.indexing.append(a.displayName) }
        }
        return c
    }

    public func search(_ text: String, filters: SearchFilters = SearchFilters(), limit: Int = 500) throws -> (results: [SearchResult], coverage: SearchCoverage) {
        let coverage = try coverage(filters: filters)
        let terms = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        let accounts = try store.accounts()
        let byId = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let allowed = accounts.filter { filters.accountIds.isEmpty || filters.accountIds.contains($0.id) }.map(\.id)
        guard !allowed.isEmpty else { return ([], coverage) }

        var (sql, args) = filterSQL(filters, accounts: allowed)
        for t in terms {
            sql += " AND name_lc LIKE ? ESCAPE '\\'"
            args.append("%\(escapeLike(t))%")
        }
        sql += " ORDER BY modified DESC LIMIT \(limit)"
        let direct = try store.db.query("SELECT * FROM drive_items WHERE " + sql, args).map(Store.item)

        var results: [String: (DriveItem, String?, Int)] = [:]
        let phrase = terms.joined(separator: " ")
        for item in direct {
            let lc = item.name.lowercased()
            let rank = lc == phrase || (lc as NSString).deletingPathExtension == phrase ? 0 : (lc.hasPrefix(terms.first ?? "") ? 1 : 2)
            results["\(item.accountId):\(item.fileId)"] = (item, nil, rank)
        }

        if filters.includeFolderContents && !terms.isEmpty {
            // Files inside Drive folders that match.
            let folders = try store.db.query("""
                SELECT * FROM drive_items WHERE trashed=0 AND mime=? AND account_id IN (\(allowed.map { _ in "?" }.joined(separator: ",")))
                \(terms.map { _ in " AND name_lc LIKE ? ESCAPE '\\'" }.joined()) LIMIT 200
                """, [GoogleMime.folder] + allowed + terms.map { "%\(escapeLike($0))%" }).map(Store.item)
            for folder in folders {
                for item in try descendants(account: folder.accountId, folder: folder.fileId, cap: limit) where matches(item, filters) {
                    let key = "\(item.accountId):\(item.fileId)"
                    if results[key] == nil { results[key] = (item, folder.name, 3) }
                }
            }
            // Files inside My Files folders that match (a My Files folder can span accounts).
            let layoutFolders = try store.db.query("""
                SELECT * FROM layout_entries WHERE is_folder=1 \(terms.map { _ in " AND name_lc LIKE ? ESCAPE '\\'" }.joined()) LIMIT 200
                """, terms.map { "%\(escapeLike($0))%" }).map(Store.entry)
            for folder in layoutFolders {
                var stack = [folder.id]
                while let f = stack.popLast(), results.count < limit {
                    for e in try store.entries(parent: f) {
                        if e.isFolder { stack.append(e.id); continue }
                        guard let a = e.accountId, let fid = e.fileId, allowed.contains(a),
                              let item = try store.driveItem(account: a, file: fid), matches(item, filters) else { continue }
                        let key = "\(a):\(fid)"
                        if results[key] == nil { results[key] = (item, folder.name, 3) }
                    }
                }
            }
        }

        var pathCache: [String: String] = [:]
        var out: [SearchResult] = []
        for (_, (item, matchedFolder, rank)) in results {
            guard let account = byId[item.accountId] else { continue }
            let entries = try store.entries(account: item.accountId, file: item.fileId)
            let mfPaths = try entries.map { e in
                (["My Files"] + (try store.entryPath(e.id)).dropLast()).joined(separator: "/")
            }
            out.append(SearchResult(item: item, accountNickname: account.displayName, accountEmail: account.email,
                                    drivePath: try drivePath(item, account: account, cache: &pathCache),
                                    myFilesPaths: mfPaths, myFilesEntryIds: entries.map(\.id),
                                    matchedFolder: matchedFolder, rank: rank))
        }
        out.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return ($0.item.modified ?? .distantPast) > ($1.item.modified ?? .distantPast)
        }
        return (Array(out.prefix(limit)), coverage)
    }

    // MARK: Helpers

    private func filterSQL(_ f: SearchFilters, accounts: [String]) -> (String, [Any?]) {
        var sql = "trashed=0 AND account_id IN (\(accounts.map { _ in "?" }.joined(separator: ",")))"
        var args: [Any?] = accounts
        if let c = f.category { sql += " AND \(c.sqlPredicate)" }
        if let v = f.minSize { sql += " AND size >= ?"; args.append(v) }
        if let v = f.maxSize { sql += " AND size <= ?"; args.append(v) }
        if let v = f.modifiedAfter { sql += " AND modified >= ?"; args.append(v) }
        if let v = f.modifiedBefore { sql += " AND modified <= ?"; args.append(v) }
        switch f.owner {
        case .any: break
        case .me: sql += " AND owned_by_me=1"
        case .others: sql += " AND owned_by_me=0"
        case .email(let e): sql += " AND lower(owner_email) LIKE ?"; args.append("%\(e.lowercased())%")
        }
        return (sql, args)
    }

    private func matches(_ item: DriveItem, _ f: SearchFilters) -> Bool {
        if let c = f.category, c != .other, FileCategory.of(name: item.name, mime: item.mimeType) != c { return false }
        if let v = f.minSize, (item.size ?? 0) < v { return false }
        if let v = f.maxSize, (item.size ?? 0) > v { return false }
        if let v = f.modifiedAfter, (item.modified ?? .distantPast) < v { return false }
        if let v = f.modifiedBefore, (item.modified ?? .distantFuture) > v { return false }
        switch f.owner {
        case .any: return true
        case .me: return item.ownedByMe
        case .others: return !item.ownedByMe
        case .email(let e): return item.ownerEmail?.lowercased().contains(e.lowercased()) ?? false
        }
    }

    private func descendants(account: String, folder: String, cap: Int) throws -> [DriveItem] {
        var out: [DriveItem] = []
        var stack = [folder]
        while let f = stack.popLast(), out.count < cap {
            for c in try store.driveChildren(account: account, parent: f) {
                if c.isFolder { stack.append(c.fileId) } else { out.append(c) }
            }
        }
        return out
    }

    func drivePath(_ item: DriveItem, account: Account, cache: inout [String: String]) throws -> String {
        guard let parent = item.parentId else { return item.ownedByMe ? "My Drive" : "Shared with me" }
        let key = "\(account.id):\(parent)"
        if let cached = cache[key] { return cached }
        var parts: [String] = []
        var current: String? = parent
        var root = "Shared with me"
        while let c = current, parts.count < 64 {
            if c == account.myDriveRootId { root = "My Drive"; break }
            guard let p = try store.driveItem(account: account.id, file: c) else { break }
            parts.insert(p.name, at: 0)
            current = p.parentId
        }
        let path = ([root] + parts).joined(separator: "/")
        cache[key] = path
        return path
    }

    private func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
