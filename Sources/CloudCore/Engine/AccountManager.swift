import Foundation

/// Connecting, reconnecting, configuring and disconnecting Google accounts (up to 20).
public final class AccountManager: @unchecked Sendable {
    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    init(env: CoreEnvironment) { self.env = env }

    private var store: Store { env.store }

    public func slotSummary() throws -> String {
        "\(try store.occupiedSlots()) of \(AppConfig.maxAccounts) accounts connected"
    }

    /// Signs in through the system browser, then registers the account.
    public func signIn(loginHint: String? = nil, openURL: @escaping @Sendable (URL) -> Void) async throws -> (Account, reconnected: Bool) {
        guard let oauth = env.oauth else { throw CoreError.notConfigured("Google client ID missing") }
        let tokens = try await oauth.authorize(loginHint: loginHint, openURL: openURL)
        let about = try await DriveClient(accountId: "", tokens: StaticTokenSource(token: tokens.accessToken)).about()
        do {
            return try register(about: about, tokens: tokens)
        } catch CoreError.accountLimitReached {
            await oauth.revoke(token: tokens.refreshToken)
            throw CoreError.accountLimitReached
        }
    }

    /// Adds a new account or reconnects an existing one (matched by Google's permission ID,
    /// which does not change when the email address changes). Reconnecting never uses a
    /// second slot. The 21st account is declined without touching the other 20.
    @discardableResult
    public func register(about: DriveAbout, tokens: TokenSet) throws -> (Account, reconnected: Bool) {
        let result: (Account, Bool) = try store.db.transaction {
            if var existing = try store.account(permissionId: about.user.permissionId) {
                if existing.status == .disconnected, try store.occupiedSlots() >= AppConfig.maxAccounts {
                    throw CoreError.accountLimitReached
                }
                let wasDisconnected = existing.status == .disconnected
                existing.status = .connected
                existing.email = about.user.emailAddress
                existing.quota = about.quota
                if wasDisconnected { existing.indexState = .notStarted; existing.changesToken = nil }
                try store.save(existing)
                return (existing, true)
            }
            guard try store.occupiedSlots() < AppConfig.maxAccounts else { throw CoreError.accountLimitReached }
            let order = Int(try store.db.scalarInt("SELECT COALESCE(MAX(sort_order), 0) + 1 FROM accounts"))
            let a = Account(permissionId: about.user.permissionId, email: about.user.emailAddress,
                            nickname: "", autoUpload: true, reserveBytes: 0, status: .connected,
                            quota: about.quota, sortOrder: order)
            try store.save(a)
            return (a, false)
        }
        try env.tokens.save(tokens, accountId: result.0.id)
        env.forgetClient(result.0.id)
        // Uploads that stopped because the account needed reconnection can continue.
        for var u in try store.uploads(states: [.needsReconnect]) where u.accountId == result.0.id {
            u.state = .waiting
            try store.save(u)
        }
        env.changed([.accounts, .account(result.0.id)])
        return result
    }

    public func setNickname(_ id: String, _ nickname: String) throws {
        try store.updateAccount(id) { $0.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines) }
        env.changed([.accounts, .account(id)])
    }

    public func setAutoUpload(_ id: String, _ on: Bool) throws {
        try store.updateAccount(id) { $0.autoUpload = on }
    }

    public func setReserve(_ id: String, bytes: Int64) throws {
        try store.updateAccount(id) { $0.reserveBytes = max(0, bytes) }
    }

    // MARK: Quotas

    @discardableResult
    public func refreshQuota(_ id: String) async throws -> Quota {
        let about = try await env.drive(id).about()
        try store.updateAccount(id) { a in
            a.quota = about.quota
            a.email = about.user.emailAddress
        }
        return about.quota
    }

    /// Re-reads Google's numbers for accounts whose figures are older than `maxAge`. Errors for
    /// one account never block the others.
    public func refreshQuotasIfStale(maxAge: TimeInterval = 120, accountIds: [String]? = nil) async {
        let accounts = ((try? store.accounts()) ?? []).filter { a in
            a.status == .connected && (accountIds == nil || accountIds!.contains(a.id))
                && (a.quota == nil || Date().timeIntervalSince(a.quota!.updated) > maxAge)
        }
        await withTaskGroup(of: Void.self) { group in
            for a in accounts {
                group.addTask { _ = try? await self.refreshQuota(a.id) }
            }
        }
    }

    // MARK: Disconnect

    public struct UnsyncedWork: Sendable {
        public var uploads: [PendingUpload]
        public var transfers: [TransferJob]
        public var isEmpty: Bool { uploads.isEmpty && transfers.isEmpty }
    }

    /// Edits and moves that have not reached Google yet for this account.
    public func unsyncedWork(_ id: String) throws -> UnsyncedWork {
        let uploads = try store.unfinishedUploads().filter { u in
            if u.accountId == id { return true }
            if case .account(let a, _) = u.target, a == id { return true }
            return false
        }
        let transfers = try store.transfers(states: [.queued, .running, .verified, .needsReview, .failed])
            .filter { $0.sourceAccountId == id || $0.destAccountId == id }
        return UnsyncedWork(uploads: uploads, transfers: transfers)
    }

    /// Copies the local data of unfinished uploads to `folder` (e.g. Desktop) before disconnecting.
    public func saveLocalCopies(of uploads: [PendingUpload], to folder: URL) throws -> [URL] {
        var saved: [URL] = []
        for u in uploads where FileManager.default.fileExists(atPath: u.stagingPath) {
            var dest = folder.appendingPathComponent(u.name)
            var n = 2
            while FileManager.default.fileExists(atPath: dest.path) {
                dest = folder.appendingPathComponent(FinderNaming.numbered(u.name, n)); n += 1
            }
            try FileManager.default.copyItem(at: u.stagingURL, to: dest)
            saved.append(dest)
        }
        return saved
    }

    /// Disconnects the account on this Mac. Files in Google Drive are not touched. My Files
    /// entries stay (shown as needing attention) so reconnecting restores them.
    public func disconnect(_ id: String, revokeAtGoogle: Bool) async throws {
        let work = try unsyncedWork(id)
        for var u in work.uploads {
            u.state = .cancelled
            u.promisedBytes = 0
            try store.save(u)
            try? FileManager.default.removeItem(at: u.stagingURL)
        }
        for var t in work.transfers {
            t.state = .cancelled
            t.message = "Cancelled because an account was disconnected."
            try store.save(t)
        }
        if revokeAtGoogle, let tokens = try env.tokens.load(accountId: id) {
            await env.oauth?.revoke(token: tokens.refreshToken)
        }
        try env.tokens.delete(accountId: id)
        env.forgetClient(id)
        let driveIds = try store.driveItems(account: id).map { NodeID.drive(account: id, file: $0.fileId) }
        try store.updateAccount(id) { a in
            a.status = .disconnected
            a.changesToken = nil
            a.indexState = .notStarted
            a.indexedCount = 0
        }
        try store.deleteDriveItems(account: id)
        env.changed(driveIds + [.account(id)], deleted: true)
        env.changed([.accounts] + (try store.entries(account: id)).map { .entry($0.id) })
    }
}
