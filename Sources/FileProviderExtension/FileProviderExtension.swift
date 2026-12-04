import AppKit
import FileProvider
import UniformTypeIdentifiers
#if canImport(CloudCore)
import CloudCore
#endif

/// The Finder location "My Cloud Storage" (replicated File Provider).
///
///     My Cloud Storage
///     ├── My Files      ← combined folder; the app chooses which account stores each file
///     └── Accounts
///         ├── Main Gmail     ← each account's My Drive; saving here uses that account
///         └── Teaching …
///
/// The system keeps a local copy of what the user opens, calls `createItem`/`modifyItem`
/// for saves, and retries automatically when a call fails with a retryable error (offline,
/// out of space, signed out). Closing the companion app does not stop any of this.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    let domain: NSFileProviderDomain
    private let envResult: Result<CoreEnvironment, Error>
    private let signalQueue = DispatchQueue(label: "fp.signal")
    private var signalPending = false

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.envResult = Result { try CoreEnvironment.shared() }
        super.init()
        if case .success(let env) = envResult {
            env.onChange = { [weak self] in self?.signalSoon() }
        }
    }

    func invalidate() {}

    private func env() throws -> CoreEnvironment { try envResult.get() }

    /// Coalesces bursts of changes into one working-set signal.
    private func signalSoon() {
        signalQueue.async {
            guard !self.signalPending else { return }
            self.signalPending = true
            self.signalQueue.asyncAfter(deadline: .now() + 0.3) {
                self.signalPending = false
                NSFileProviderManager(for: self.domain)?.signalEnumerator(for: .workingSet) { _ in }
            }
        }
    }

    // MARK: Items

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        do {
            guard let id = FileProviderItem.nodeID(identifier), let node = try env().nodes.node(id) else {
                throw NSFileProviderError(.noSuchItem)
            }
            completionHandler(FileProviderItem(node), nil)
        } catch {
            completionHandler(nil, Self.fileProviderError(error))
        }
        return Progress()
    }

    // MARK: Download (open a cloud-only file)

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        Task {
            do {
                let env = try env()
                guard let id = FileProviderItem.nodeID(itemIdentifier), let node = try env.nodes.node(id) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let temp = try self.temporaryFile(named: node.filename)

                // Not uploaded yet: serve the local copy kept in staging.
                if case .entry(let e) = id, let staged = try env.uploads.stagedCopy(entry: e) {
                    try FileManager.default.copyItem(at: staged, to: temp)
                    progress.completedUnitCount = 100
                    completionHandler(temp, FileProviderItem(node), nil)
                    return
                }
                guard let account = node.accountId, let file = node.fileId else { throw NSFileProviderError(.noSuchItem) }
                if node.isGoogleNative {
                    // Small link file; the companion app opens it in the browser.
                    let link: [String: String] = ["url": node.webLink ?? "https://drive.google.com/open?id=\(file)",
                                                  "fileId": file,
                                                  "account": (try env.store.account(account))?.email ?? ""]
                    try JSONSerialization.data(withJSONObject: link, options: [.prettyPrinted]).write(to: temp)
                } else {
                    try await env.drive(account).download(file, to: temp, progress: progress)
                }
                progress.completedUnitCount = 100
                completionHandler(temp, FileProviderItem(node), nil)
            } catch {
                completionHandler(nil, nil, Self.fileProviderError(error))
            }
        }
        return progress
    }

    // MARK: Create (save a new file / folder / drag in)

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let name = itemTemplate.filename
        if FinderNaming.isExcluded(name) {
            completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
            return progress
        }
        Task {
            do {
                let env = try env()
                guard let parent = FileProviderItem.nodeID(itemTemplate.parentItemIdentifier) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let isFolder = itemTemplate.contentType?.conforms(to: .folder) ?? false
                if itemTemplate.contentType?.conforms(to: .symbolicLink) == true {
                    throw CoreError.notAllowed("Aliases and symbolic links aren't synced.")
                }
                let node = try await self.create(env: env, name: name, isFolder: isFolder, parent: parent,
                                                 contents: url, template: itemTemplate,
                                                 mayAlreadyExist: options.contains(.mayAlreadyExist), progress: progress)
                completionHandler(FileProviderItem(node), [], false, nil)
            } catch {
                completionHandler(nil, [], false, Self.fileProviderError(error))
            }
        }
        return progress
    }

    private func create(env: CoreEnvironment, name: String, isFolder: Bool, parent: NodeID, contents: URL?,
                        template: NSFileProviderItem, mayAlreadyExist: Bool, progress: Progress) async throws -> Node {
        let mime = template.contentType?.preferredMIMEType ?? "application/octet-stream"
        switch parent {
        case .myFiles, .entry:
            let layoutParent: String
            if case .entry(let e) = parent { layoutParent = e } else { layoutParent = LayoutEntry.rootParent }
            if mayAlreadyExist, let existing = try env.store.entry(parent: layoutParent, name: name),
               existing.isFolder == isFolder, let node = try env.nodes.node(.entry(existing.id)) {
                return node
            }
            if isFolder {
                let e = try env.layout.createFolder(parent: layoutParent, name: name)
                return try env.nodes.node(.entry(e.id))!
            }
            let source = try contents ?? emptyFile()
            let u = try env.uploads.prepareCreate(contents: source, name: name, mimeType: mime,
                                                  target: .myFiles(layoutParentId: layoutParent))
            _ = try await env.uploads.process(u.id, progress: progress)
            guard let entryId = u.entryId, let node = try env.nodes.node(.entry(entryId)) else { throw CoreError.invalidResponse }
            return node

        case .account(let a), .drive(let a, _):
            guard let account = try env.store.account(a), account.status == .connected else {
                throw CoreError.needsReconnect(accountId: a)
            }
            var driveParent: String
            if case .drive(_, let folder) = parent { driveParent = folder } else {
                if account.myDriveRootId == nil {
                    let root = try await env.drive(a).getFile("root").id
                    try env.store.updateAccount(a) { $0.myDriveRootId = root }
                }
                driveParent = try env.store.account(a)!.myDriveRootId!
            }
            if mayAlreadyExist, let existing = try env.store.driveChildren(account: a, parent: driveParent)
                .first(where: { FinderNaming.finderName(driveName: $0.name, mime: $0.mimeType, fileId: $0.fileId, duplicateRank: 0) == name }),
               let node = try env.nodes.node(.drive(account: a, file: existing.fileId)) {
                return node
            }
            let driveName = FinderNaming.driveName(finderName: name, mime: mime)
            if isFolder {
                let f = try await env.drive(a).createFolder(name: driveName, parent: driveParent, appProperties: [:])
                try env.store.upsert([f.toItem(accountId: a)])
                env.changed([.drive(account: a, file: f.id)])
                return try env.nodes.node(.drive(account: a, file: f.id))!
            }
            let source = try contents ?? emptyFile()
            let u = try env.uploads.prepareCreate(contents: source, name: name, mimeType: mime,
                                                  target: .account(accountId: a, driveParentId: driveParent))
            let file = try await env.uploads.process(u.id, progress: progress)
            // If the user redirected a full account's upload elsewhere, the file appears there.
            let finalAccount = try env.store.upload(u.id)?.accountId ?? a
            guard let node = try env.nodes.node(.drive(account: finalAccount, file: file.id)) else { throw CoreError.invalidResponse }
            return node

        case .root, .accounts:
            throw CoreError.notAllowed("Save into My Files or into one of the account folders.")
        }
    }

    // MARK: Modify (save edits, rename, move)

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        Task {
            do {
                let env = try env()
                guard let id = FileProviderItem.nodeID(item.itemIdentifier) else { throw NSFileProviderError(.noSuchItem) }
                var refetch = false

                if changedFields.contains(.parentItemIdentifier) || changedFields.contains(.filename) {
                    let newParent = changedFields.contains(.parentItemIdentifier)
                        ? FileProviderItem.nodeID(item.parentItemIdentifier) : nil
                    try await self.moveOrRename(env: env, id: id, newName: changedFields.contains(.filename) ? item.filename : nil,
                                                newParent: newParent)
                }
                if changedFields.contains(.contents), let newContents {
                    refetch = try await self.saveContents(env: env, id: id, contents: newContents,
                                                          baseVersion: version, progress: progress)
                }
                guard let node = try env.nodes.node(id) else { throw NSFileProviderError(.noSuchItem) }
                // Other fields (tags, dates, extended attributes) are kept locally only.
                completionHandler(FileProviderItem(node), [], refetch, nil)
            } catch {
                completionHandler(nil, [], false, Self.fileProviderError(error))
            }
        }
        return progress
    }

    private func moveOrRename(env: CoreEnvironment, id: NodeID, newName: String?, newParent: NodeID?) async throws {
        switch id {
        case .entry(let e):
            if let newParent {
                switch newParent {
                case .myFiles: try await env.layout.move(e, to: LayoutEntry.rootParent)
                case .entry(let p): try await env.layout.move(e, to: p)
                case .account(let dest), .drive(let dest, _):
                    // Dragging a My Files file onto an account = "Move storage account". Needs confirmation.
                    guard let entry = try env.store.entry(e), let a = entry.accountId, let f = entry.fileId, a != dest else { break }
                    try env.transfers.request(account: a, file: f, to: dest, entryId: e)
                    openApp("mycloudstorage://transfers")
                default: throw CoreError.notAllowed("Items can only be placed inside My Files or an account folder.")
                }
            }
            if let newName { try await env.layout.rename(e, to: newName) }

        case .drive(let a, let f):
            if let newParent {
                switch newParent {
                case .myFiles:
                    _ = try env.layout.addExisting(account: a, file: f)      // reference, no second copy
                case .entry(let p):
                    _ = try env.layout.addExisting(account: a, file: f, parent: p)
                case .account(let dest) where dest != a:
                    try env.transfers.request(account: a, file: f, to: dest, entryId: nil)
                    openApp("mycloudstorage://transfers")
                case .drive(let dest, _) where dest != a:
                    try env.transfers.request(account: a, file: f, to: dest, entryId: nil)
                    openApp("mycloudstorage://transfers")
                case .account, .drive:
                    // Same account: a normal Drive move (metadata only).
                    guard let item = try env.store.driveItem(account: a, file: f) else { throw CoreError.notFound }
                    var target: String
                    if case .drive(_, let folder) = newParent { target = folder } else {
                        target = try env.store.account(a)?.myDriveRootId ?? "root"
                    }
                    let updated = try await env.drive(a).update(f, name: newName.map { FinderNaming.driveName(finderName: $0, mime: item.mimeType) },
                                                                addParents: [target], removeParents: item.parentId.map { [$0] } ?? [],
                                                                trashed: nil, appProperties: nil)
                    try env.store.upsert([updated.toItem(accountId: a)])
                    env.changed(env.nodeIDs(account: a, file: f))
                    return
                default:
                    throw CoreError.notAllowed("Items can only be placed inside My Files or an account folder.")
                }
            }
            if let newName, let item = try env.store.driveItem(account: a, file: f) {
                let updated = try await env.drive(a).update(f, name: FinderNaming.driveName(finderName: newName, mime: item.mimeType),
                                                            addParents: [], removeParents: [], trashed: nil, appProperties: nil)
                try env.store.upsert([updated.toItem(accountId: a)])
                env.changed(env.nodeIDs(account: a, file: f))
            }

        case .account(let a):
            if let newName { try env.accounts.setNickname(a, newName) }

        case .root, .myFiles, .accounts:
            throw CoreError.notAllowed("This folder can't be renamed or moved.")
        }
    }

    /// Uploads new contents to the *same* Drive file (no duplicates). If the cloud file also
    /// changed since this Mac's version, both are kept: the Mac's edits are saved as a
    /// "(conflict …)" copy next to it, and Finder gets the cloud version. Returns true when
    /// Finder should re-download.
    private func saveContents(env: CoreEnvironment, id: NodeID, contents: URL, baseVersion: NSFileProviderItemVersion,
                              progress: Progress) async throws -> Bool {
        guard let node = try env.nodes.node(id) else { throw NSFileProviderError(.noSuchItem) }
        let base = String(decoding: baseVersion.contentVersion, as: UTF8.self)

        // Edited again before the first upload finished: replace the staged copy.
        if case .entry(let e) = id, let pending = try env.store.unfinishedUpload(entry: e), pending.kind == .create {
            let u = try env.uploads.prepareCreate(contents: contents, name: pending.name, mimeType: pending.mimeType, target: pending.target)
            _ = try await env.uploads.process(u.id, progress: progress)
            return false
        }
        guard let account = node.accountId, let file = node.fileId else { throw NSFileProviderError(.noSuchItem) }
        if node.isGoogleNative { throw CoreError.notAllowed("Google Docs, Sheets and Slides are edited in the browser.") }

        let remote = try await env.drive(account).getFile(file)
        let remoteItem = remote.toItem(accountId: account)
        if remoteItem.contentVersion != base && !base.hasPrefix("pending:") && base != "0" {
            try env.store.upsert([remoteItem])
            try await saveConflictCopy(env: env, id: id, node: node, contents: contents, progress: progress)
            env.changed(env.nodeIDs(account: account, file: file))
            return true
        }
        let u = try env.uploads.prepareUpdate(contents: contents, account: account, file: file,
                                              mimeType: remote.mimeType)
        _ = try await env.uploads.process(u.id, progress: progress)
        return false
    }

    private func saveConflictCopy(env: CoreEnvironment, id: NodeID, node: Node, contents: URL, progress: Progress) async throws {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let host = Host.current().localizedName ?? "Mac"
        let ext = (node.filename as NSString).pathExtension
        let stem = (node.filename as NSString).deletingPathExtension
        let name = "\(stem) (conflict from \(host) \(f.string(from: Date())))" + (ext.isEmpty ? "" : ".\(ext)")
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        switch id {
        case .entry(let e):
            let parent = try env.store.entry(e)?.parentId ?? LayoutEntry.rootParent
            let u = try env.uploads.prepareCreate(contents: contents, name: name, mimeType: mime, target: .myFiles(layoutParentId: parent))
            if let acct = node.accountId { try env.uploads.chooseAccount(u.id, account: acct) }
            _ = try await env.uploads.process(u.id, progress: progress)
        case .drive(let a, let f):
            let parent = try env.store.driveItem(account: a, file: f)?.parentId ?? "root"
            let u = try env.uploads.prepareCreate(contents: contents, name: name, mimeType: mime,
                                                  target: .account(accountId: a, driveParentId: parent))
            _ = try await env.uploads.process(u.id, progress: progress)
        default: break
        }
    }

    // MARK: Delete

    /// My Files: removes the entry only ("Remove from My Files"); the cloud file stays.
    /// Account folders: moves the Drive file to Google Drive's Trash (never deletes permanently).
    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        Task {
            do {
                let env = try env()
                guard let id = FileProviderItem.nodeID(identifier) else { throw NSFileProviderError(.noSuchItem) }
                switch id {
                case .entry(let e):
                    try env.layout.remove(e)
                case .drive(let a, let f):
                    try await self.trashCloudFile(env: env, account: a, file: f)
                case .root, .myFiles, .accounts, .account:
                    throw NSFileProviderError(.deletionRejected)
                }
                completionHandler(nil)
            } catch {
                completionHandler(Self.fileProviderError(error))
            }
        }
        return Progress()
    }

    private func trashCloudFile(env: CoreEnvironment, account: String, file: String) async throws {
        do {
            _ = try await env.drive(account).update(file, name: nil, addParents: [], removeParents: [], trashed: true, appProperties: nil)
        } catch CoreError.notFound {}
        try env.store.deleteDriveItem(account: account, file: file)
        for var e in try env.store.entries(account: account, file: file) {
            e.missingReason = "This file was moved to the Trash in Google Drive."
            try env.store.save(e)
            env.changed([.entry(e.id)])
        }
        env.changed([.drive(account: account, file: file)], deleted: true)
    }

    // MARK: Enumeration

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer { throw NSFileProviderError(.noSuchItem) }
        return FileProviderEnumerator(container: containerItemIdentifier, env: try env())
    }

    // MARK: Finder actions (right-click menu)

    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        Task {
            do {
                let env = try env()
                let ids = itemIdentifiers.compactMap(FileProviderItem.nodeID)
                switch actionIdentifier.rawValue {
                case "com.mycloudstorage.action.trashCloudFile":
                    for case .entry(let e) in ids {
                        guard let entry = try env.store.entry(e), let a = entry.accountId, let f = entry.fileId else { continue }
                        try await trashCloudFile(env: env, account: a, file: f)
                        try env.layout.remove(e)
                    }
                case "com.mycloudstorage.action.addToMyFiles":
                    for case .drive(let a, let f) in ids { _ = try env.layout.addExisting(account: a, file: f) }
                case "com.mycloudstorage.action.moveAccount":
                    openApp("mycloudstorage://move?items=" + ids.map(\.raw).joined(separator: ",").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)
                case "com.mycloudstorage.action.export":
                    openApp("mycloudstorage://export?items=" + ids.map(\.raw).joined(separator: ",").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)
                case "com.mycloudstorage.action.showInApp":
                    openApp("mycloudstorage://reveal?items=" + ids.map(\.raw).joined(separator: ",").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)
                default:
                    break
                }
                completionHandler(nil)
            } catch {
                completionHandler(Self.fileProviderError(error))
            }
        }
        return Progress()
    }

    // MARK: Helpers

    private func openApp(_ url: String) {
        guard let u = URL(string: url) else { return }
        DispatchQueue.main.async { NSWorkspace.shared.open(u) }
    }

    private func temporaryFile(named name: String) throws -> URL {
        let dir = try NSFileProviderManager(for: domain)?.temporaryDirectoryURL()
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent(UUID().uuidString + "-" + name.replacingOccurrences(of: "/", with: "_"))
    }

    private func emptyFile() throws -> URL {
        let url = try temporaryFile(named: "empty")
        try Data().write(to: url)
        return url
    }

    /// Maps app errors to File Provider errors so Finder shows the right state and the system
    /// retries when it makes sense (offline, out of space, signed out).
    static func fileProviderError(_ error: Error) -> Error {
        if error is NSFileProviderError { return error }
        switch error {
        case CoreError.offline, CoreError.rateLimited:
            return NSFileProviderError(.serverUnreachable)
        case CoreError.needsReconnect, CoreError.accountDisconnected:
            return NSFileProviderError(.notAuthenticated)
        case CoreError.noSpace, CoreError.googleQuotaExceeded:
            return NSFileProviderError(.insufficientQuota)
        case CoreError.notFound:
            return NSFileProviderError(.noSuchItem)
        case CoreError.excludedFromSync:
            return NSFileProviderError(.excludedFromSync)
        case let e as CocoaError where e.code == .fileWriteOutOfSpace:
            return e   // this Mac's disk is full; the system shows it and retries later
        default:
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            Log.fileProvider.error("operation failed: \(message, privacy: .public)")
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                           userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
