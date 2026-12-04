import Foundation

public enum CoreError: LocalizedError, Equatable {
    case notConfigured(String)
    case offline
    case needsReconnect(accountId: String)
    case rateLimited
    case notFound
    case googleQuotaExceeded
    case noSpace(size: Int64, shortfall: Int64)
    case accountLimitReached
    case accountDisconnected
    case http(status: Int, reason: String)
    case invalidResponse
    case drivePermissionNotGranted
    case conflict
    case excludedFromSync
    case notAllowed(String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let what): return "Setup is incomplete: \(what)."
        case .offline: return "No internet connection. The change is kept on this Mac and will sync when the connection returns."
        case .needsReconnect: return "This Google account needs to be reconnected."
        case .rateLimited: return "Google is temporarily limiting requests. The app will retry automatically."
        case .notFound: return "The file no longer exists in Google Drive."
        case .googleQuotaExceeded: return "Google reports that the account is out of storage."
        case .noSpace(let size, let shortfall):
            return "No eligible account has room for this \(ByteFormat.string(size)) file. Short by \(ByteFormat.string(shortfall))."
        case .accountLimitReached: return "\(AppConfig.maxAccounts) of \(AppConfig.maxAccounts) accounts are already connected."
        case .accountDisconnected: return "The account that holds this file is disconnected."
        case .http(let status, let reason): return "Google Drive returned an error (\(status)): \(reason)"
        case .invalidResponse: return "Google Drive returned an unexpected response."
        case .drivePermissionNotGranted:
            return "Google Drive access was not granted. Sign in again and leave the Google Drive checkbox selected."
        case .conflict: return "The file changed in Google Drive and on this Mac."
        case .excludedFromSync: return "Temporary file; not synced."
        case .notAllowed(let why): return why
        case .verificationFailed(let why): return "Verification failed: \(why)"
        }
    }
}

public enum ByteFormat {
    public static func string(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        if bytes == Int64.max { return "Unlimited" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}
