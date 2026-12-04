import Foundation

/// Wires together the store, credentials and engines. One per process (app or extension).
public final class CoreEnvironment: @unchecked Sendable {
    public let store: Store
    public let tokens: TokenStoring
    public let oauth: GoogleOAuth?
    public let nodes: NodeResolver

    /// Override to inject fake Drive clients (tests).
    public var driveFactory: ((String) -> DriveAPI)?
    /// Called after the change log grows, so the process can ask Finder to refresh.
    public var onChange: (@Sendable () -> Void)?
    /// Called when an account needs reconnection.
    public var onNeedsReconnect: (@Sendable (String) -> Void)?

    private var clients: [String: DriveAPI] = [:]
    private let lock = NSLock()

    public lazy var accounts = AccountManager(env: self)
    public lazy var layout = LayoutService(env: self)
    public lazy var indexer = Indexer(env: self)
    public lazy var uploads = UploadEngine(env: self)
    public lazy var transfers = TransferEngine(env: self)
    public lazy var search = SearchEngine(store: store)
    public lazy var backup = LayoutBackupService(env: self)

    public init(store: Store, tokens: TokenStoring, oauth: GoogleOAuth?) {
        self.store = store
        self.tokens = tokens
        self.oauth = oauth
        self.nodes = NodeResolver(store: store)
    }

    nonisolated(unsafe) private static var _shared: CoreEnvironment?
    private static let sharedLock = NSLock()

    /// The process-wide environment backed by the app-group database and Keychain.
    public static func shared() throws -> CoreEnvironment {
        try sharedLock.withLock {
            if let s = _shared { return s }
            let env = CoreEnvironment(store: try Store.openShared(), tokens: KeychainTokenStore(),
                                      oauth: try? GoogleOAuth.fromBundle())
            _shared = env
            return env
        }
    }

    public func drive(_ accountId: String) throws -> DriveAPI {
        if let f = driveFactory { return f(accountId) }
        return try lock.withLock {
            if let c = clients[accountId] { return c }
            guard let oauth else { throw CoreError.notConfigured("Google client ID missing") }
            let source = AccountTokenSource(accountId: accountId, store: tokens, oauth: oauth) { [weak self] id in
                self?.markNeedsReconnect(id)
            }
            let c = DriveClient(accountId: accountId, tokens: source)
            clients[accountId] = c
            return c
        }
    }

    func forgetClient(_ accountId: String) {
        lock.withLock { clients[accountId] = nil }
    }

    /// Records Finder-visible changes and notifies listeners.
    public func changed(_ ids: [NodeID], deleted: Bool = false) {
        guard !ids.isEmpty else { return }
        do { try store.logChange(ids.map(\.raw), deleted: deleted) } catch {
            Log.core.error("change log write failed: \(String(describing: error), privacy: .public)")
        }
        onChange?()
    }

    /// Identifiers of every Finder item that shows this Drive file.
    public func nodeIDs(account: String, file: String) -> [NodeID] {
        var ids: [NodeID] = [.drive(account: account, file: file)]
        ids += ((try? store.entries(account: account, file: file)) ?? []).map { .entry($0.id) }
        return ids
    }

    public func markNeedsReconnect(_ accountId: String) {
        guard !accountId.isEmpty else { return }
        _ = try? store.updateAccount(accountId) { a in
            if a.status == .connected { a.status = .needsReconnect }
        }
        for var u in (try? store.uploads(states: [.waiting, .uploading])) ?? [] where u.accountId == accountId {
            u.state = .needsReconnect
            try? store.save(u)
        }
        changed([.account(accountId), .accounts])
        onNeedsReconnect?(accountId)
    }
}

/// Fixed access token (used once while identifying a newly signed-in account).
public struct StaticTokenSource: AccessTokenSource {
    let token: String
    public init(token: String) { self.token = token }
    public func accessToken(forceRefresh: Bool) async throws -> String { token }
}
