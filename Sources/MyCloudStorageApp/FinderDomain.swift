import AppKit
import FileProvider
#if canImport(CloudCore)
import CloudCore
#endif

/// Registers the "My Cloud Storage" Finder location and maps app items to Finder URLs.
enum FinderDomain {
    static let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(AppConfig.domainIdentifier),
                                             displayName: AppConfig.domainDisplayName)

    static var manager: NSFileProviderManager? { NSFileProviderManager(for: domain) }

    static func register() async throws {
        try await NSFileProviderManager.add(domain)
    }

    /// Removes and re-adds the location (keeps files in Google Drive; local downloads are re-fetched on demand).
    static func reset() async throws {
        try? await NSFileProviderManager.remove(domain)
        try await NSFileProviderManager.add(domain)
    }

    static func signal() {
        manager?.signalEnumerator(for: .workingSet) { _ in }
    }

    /// Lets Finder retry saves that were blocked by "no space" or "signed out" once the user fixed it.
    static func errorsResolved() {
        guard let m = manager else { return }
        for code in [NSFileProviderError.Code.insufficientQuota, .notAuthenticated, .serverUnreachable] {
            m.signalErrorResolved(NSFileProviderError(code)) { _ in }
        }
    }

    static func identifier(_ id: NodeID) -> NSFileProviderItemIdentifier {
        id == .root ? .rootContainer : NSFileProviderItemIdentifier(id.raw)
    }

    static func url(for id: NodeID) async throws -> URL {
        guard let m = manager else { throw CoreError.notConfigured("Finder location not registered") }
        return try await m.getUserVisibleURL(for: identifier(id))
    }

    static func reveal(_ id: NodeID) async {
        if let url = try? await url(for: id) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if let root = try? await url(for: .root) {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        }
    }

    static func open(_ id: NodeID) async throws {
        let url = try await url(for: id)
        NSWorkspace.shared.open(url)
    }
}
