import FileProvider
import UniformTypeIdentifiers
#if canImport(CloudCore)
import CloudCore
#endif

/// Bridges a CloudCore `Node` to the File Provider item protocol.
final class FileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    let node: Node

    init(_ node: Node) { self.node = node }

    static func fpIdentifier(_ id: NodeID) -> NSFileProviderItemIdentifier {
        id == .root ? .rootContainer : NSFileProviderItemIdentifier(id.raw)
    }

    static func nodeID(_ identifier: NSFileProviderItemIdentifier) -> NodeID? {
        if identifier == .rootContainer { return .root }
        return NodeID(raw: identifier.rawValue)
    }

    var itemIdentifier: NSFileProviderItemIdentifier { Self.fpIdentifier(node.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { Self.fpIdentifier(node.parent) }
    var filename: String { node.filename }

    var contentType: UTType {
        if node.isFolder { return .folder }
        let ext = (node.filename as NSString).pathExtension
        return UTType(filenameExtension: ext) ?? .data
    }

    var capabilities: NSFileProviderItemCapabilities {
        var c: NSFileProviderItemCapabilities = [.allowsReading]
        if node.isFolder {
            c.insert(.allowsContentEnumerating)
            if node.canAddChildren { c.insert(.allowsAddingSubItems) }
        } else {
            // "Remove Download" is available by default (content policy: download lazily).
            if node.canWrite { c.insert(.allowsWriting) }
        }
        if node.canRenameOrMove { c.formUnion([.allowsRenaming, .allowsReparenting]) }
        if node.canDelete { c.insert(.allowsDeleting) }
        if node.kind == .account { c.insert(.allowsRenaming) }   // renaming an account folder sets its nickname
        return c
    }

    var documentSize: NSNumber? { node.size.map { NSNumber(value: $0) } }
    var creationDate: Date? { node.created }
    var contentModificationDate: Date? { node.modified }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data(node.contentVersion.utf8),
                                  metadataVersion: Data(node.metadataVersion.utf8))
    }

    /// Used by Finder action activation rules (Info.plist).
    var userInfo: [AnyHashable: Any]? {
        ["kind": node.kind.rawValue, "native": node.isGoogleNative, "attention": node.attention != nil]
    }

    var decorations: [NSFileProviderItemDecorationIdentifier]? {
        let prefix = Bundle.main.bundleIdentifier ?? "com.mycloudstorage.app.FileProvider"
        var d: [NSFileProviderItemDecorationIdentifier] = []
        if node.attention != nil { d.append(NSFileProviderItemDecorationIdentifier("\(prefix).needsAttention")) }
        return d
    }
}
