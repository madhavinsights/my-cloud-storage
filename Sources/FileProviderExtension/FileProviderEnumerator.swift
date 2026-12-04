import FileProvider
#if canImport(CloudCore)
import CloudCore
#endif

/// Lists folder contents and reports changes.
///
/// Changes come from the shared change log (written by both the app and the extension), so
/// the sync anchor is simply the log's sequence number. On macOS the system asks the
/// working-set enumerator for changes after `signalEnumerator(for: .workingSet)`.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let env: CoreEnvironment
    private static let pageSize = 500

    init(container: NSFileProviderItemIdentifier, env: CoreEnvironment) {
        self.container = container
        self.env = env
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if container == .workingSet {
            // Everything reaches the system through change enumeration; nothing to list up front.
            observer.finishEnumerating(upTo: nil)
            return
        }
        guard let id = FileProviderItem.nodeID(container) else {
            observer.finishEnumeratingWithError(NSFileProviderError(.noSuchItem)); return
        }
        do {
            switch id {
            case .account(let a), .drive(let a, _):
                try env.store.markContainerSeen(id.raw, account: a)
                if let acct = try env.store.account(a), acct.indexState == .notStarted || acct.indexState == .failed {
                    // Keep Finder useful even when the app isn't running.
                    Task.detached { [env] in await env.indexer.fullIndex(a) }
                }
            default: break
            }
            let children = try env.nodes.children(id)
            let offset = Self.offset(from: page)
            let slice = children.dropFirst(offset).prefix(Self.pageSize)
            observer.didEnumerate(slice.map(FileProviderItem.init))
            let next = offset + slice.count
            observer.finishEnumerating(upTo: next < children.count ? NSFileProviderPage(Data("o:\(next)".utf8)) : nil)
        } catch {
            observer.finishEnumeratingWithError(FileProviderExtension.fileProviderError(error))
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        // Pick up edits made directly in Google Drive (throttled).
        Task.detached { [env] in await env.indexer.syncAll(minInterval: 30) }
        do {
            guard let anchor = Self.anchorValue(syncAnchor) else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired)); return
            }
            let oldest = try env.store.oldestChangeAnchor()
            if anchor < oldest - 1 {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired)); return
            }
            let page = try env.store.changes(after: anchor)
            var updated: [NSFileProviderItem] = []
            var deleted: [NSFileProviderItemIdentifier] = page.deleted.map { raw in
                raw == "root" ? .rootContainer : NSFileProviderItemIdentifier(raw)
            }
            for raw in page.updated {
                guard let id = NodeID(raw: raw) else { continue }
                if let node = try env.nodes.node(id) {
                    updated.append(FileProviderItem(node))
                } else if id != .root {
                    deleted.append(FileProviderItem.fpIdentifier(id))
                }
            }
            if !updated.isEmpty { observer.didUpdate(updated) }
            if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
            observer.finishEnumeratingChanges(upTo: Self.anchor(page.newAnchor), moreComing: page.more)
        } catch {
            observer.finishEnumeratingWithError(FileProviderExtension.fileProviderError(error))
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Self.anchor((try? env.store.currentChangeAnchor()) ?? 0))
    }

    // MARK: Encoding

    static func anchor(_ value: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(String(value).utf8))
    }

    static func anchorValue(_ anchor: NSFileProviderSyncAnchor) -> Int64? {
        Int64(String(decoding: anchor.rawValue, as: UTF8.self))
    }

    static func offset(from page: NSFileProviderPage) -> Int {
        let s = String(decoding: page.rawValue, as: UTF8.self)
        guard s.hasPrefix("o:") else { return 0 }   // system "initial page" values start at 0
        return Int(s.dropFirst(2)) ?? 0
    }
}
