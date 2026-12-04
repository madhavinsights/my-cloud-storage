import Foundation
import Security

public struct TokenSet: Codable, Sendable {
    public var refreshToken: String
    public var accessToken: String
    public var expiresAt: Date
    public var scope: String

    public init(refreshToken: String, accessToken: String, expiresAt: Date, scope: String) {
        self.refreshToken = refreshToken; self.accessToken = accessToken
        self.expiresAt = expiresAt; self.scope = scope
    }
}

/// Where tokens live. The real implementation is the macOS Keychain (data-protection
/// keychain, shared with the Finder extension through a keychain access group).
public protocol TokenStoring: Sendable {
    func load(accountId: String) throws -> TokenSet?
    func save(_ tokens: TokenSet, accountId: String) throws
    func delete(accountId: String) throws
}

public final class KeychainTokenStore: TokenStoring, @unchecked Sendable {
    private let service = "com.mycloudstorage.google-oauth"
    private let accessGroup: String?

    public init(accessGroup: String? = AppConfig.keychainAccessGroup) {
        self.accessGroup = accessGroup
    }

    private func baseQuery(_ accountId: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountId,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func load(accountId: String) throws -> TokenSet? {
        var q = baseQuery(accountId)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(TokenSet.self, from: data)
    }

    public func save(_ tokens: TokenSet, accountId: String) throws {
        let data = try JSONEncoder().encode(tokens)
        let q = baseQuery(accountId)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(accountId: String) throws {
        let status = SecItemDelete(baseQuery(accountId) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

public struct KeychainError: LocalizedError {
    public let status: OSStatus
    public var errorDescription: String? {
        "Keychain error \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "unknown")"
    }
}

/// In-memory token store for tests.
public final class MemoryTokenStore: TokenStoring, @unchecked Sendable {
    private var tokens: [String: TokenSet] = [:]
    private let lock = NSLock()
    public init() {}
    public func load(accountId: String) throws -> TokenSet? { lock.withLock { tokens[accountId] } }
    public func save(_ t: TokenSet, accountId: String) throws { lock.withLock { tokens[accountId] = t } }
    public func delete(accountId: String) throws { lock.withLock { tokens[accountId] = nil } }
}

/// Refreshes an account's access token when it is about to expire. If Google says the
/// refresh token is no longer valid, the account is marked "needs reconnection" and the
/// other accounts keep working.
public actor AccountTokenSource: AccessTokenSource {
    private let accountId: String
    private let store: TokenStoring
    private let oauth: GoogleOAuth
    private let onNeedsReconnect: @Sendable (String) -> Void
    private var refreshTask: Task<TokenSet, Error>?

    public init(accountId: String, store: TokenStoring, oauth: GoogleOAuth,
                onNeedsReconnect: @escaping @Sendable (String) -> Void) {
        self.accountId = accountId; self.store = store; self.oauth = oauth; self.onNeedsReconnect = onNeedsReconnect
    }

    public func accessToken(forceRefresh: Bool) async throws -> String {
        guard let current = try store.load(accountId: accountId) else {
            onNeedsReconnect(accountId)
            throw CoreError.needsReconnect(accountId: accountId)
        }
        if !forceRefresh && current.expiresAt.timeIntervalSinceNow > 120 { return current.accessToken }
        if let refreshTask { return try await refreshTask.value.accessToken }
        let task = Task { [oauth, store, accountId] () throws -> TokenSet in
            var fresh = try await oauth.refresh(refreshToken: current.refreshToken)
            if fresh.refreshToken.isEmpty { fresh.refreshToken = current.refreshToken }
            try store.save(fresh, accountId: accountId)
            return fresh
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value.accessToken
        } catch CoreError.needsReconnect {
            onNeedsReconnect(accountId)
            throw CoreError.needsReconnect(accountId: accountId)
        }
    }
}
