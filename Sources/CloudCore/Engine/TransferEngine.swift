import Foundation

/// What a move between accounts will do, shown to the user before it starts.
public struct TransferPlan: Sendable {
    public var source: Account
    public var dest: Account
    public var item: DriveItem
    public var fileCount: Int
    public var totalSize: Int64
    public var method: TransferMethod
    public var linkContinues: Bool
    public var notes: [String]
    public var destAvailable: Int64
    public var entryId: String?

    public var fits: Bool { destAvailable >= totalSize }
}

/// Moves files between Google accounts without ever losing the original.
///
/// Ownership transfer (both accounts personal Gmail, file owned by the source):
///   source asks to make dest the owner → dest accepts → dest files it in the destination
///   folder → verify dest is owner and the folder is right. Same file, same link.
///
/// Copy (anything else):
///   share read-only with dest → dest copies (tagged with the job ID) → verify owner, folder,
///   type, size and MD5 → verify the original didn't change meanwhile → only then move the
///   original to Trash. Trash is never emptied automatically.
///
/// Every step is saved before the next begins. If the app quits mid-move, `run` resumes; the
/// tag on the copy means an existing copy is found instead of making a second one.
public final class TransferEngine: @unchecked Sendable {
    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    init(env: CoreEnvironment) { self.env = env }
    private var store: Store { env.store }

    // MARK: Planning

    public func plan(account: String, file: String, to destId: String, entryId: String? = nil) throws -> TransferPlan {
        guard let source = try store.account(account), let dest = try store.account(destId) else { throw CoreError.notFound }
        guard source.id != dest.id else { throw CoreError.notAllowed("The file is already stored in \(dest.displayName).") }
        guard dest.status == .connected else { throw CoreError.notAllowed("\(dest.displayName) needs to be reconnected first.") }
        guard source.status == .connected else { throw CoreError.notAllowed("\(source.displayName) needs to be reconnected first.") }
        guard let item = try store.driveItem(account: account, file: file) else { throw CoreError.notFound }
        guard item.ownedByMe else {
            throw CoreError.notAllowed("“\(item.name)” is owned by someone else, so it doesn't use \(source.displayName)'s storage and can't be moved.")
        }
        let files = item.isFolder ? try descendantFiles(account: account, folder: file) : [item]
        let total = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let ownership = source.isConsumerAccount && dest.isConsumerAccount && files.allSatisfy(\.ownedByMe)
        var notes: [String] = []
        if ownership {
            notes.append("Ownership is transferred: the \(item.isFolder ? "files keep their" : "file keeps its") Google Drive link, sharing, comments and version history.")
            notes.append("\(source.email) stays an editor. Google may email \(dest.email) about the ownership request; the app accepts it automatically.")
        } else {
            notes.append("A copy is made in \(dest.email). The copy has a new Google Drive link; people with the old link lose access once the original is deleted from Trash.")
            notes.append("Sharing settings, comments, suggestions and version history stay with the original and are not copied.")
            notes.append("Google Docs, Sheets and Slides stay in Google format.")
        }
        notes.append("The original is moved to Trash only after the result is verified. Trash still counts toward \(source.email)'s storage until it is emptied in Google Drive.")
        let promised = try store.promisedBytesByAccount()
        let cap = Placement.capacities(accounts: [dest], promised: promised, automatic: false).first!
        return TransferPlan(source: source, dest: dest, item: item, fileCount: files.count, totalSize: total,
                            method: ownership ? .ownership : .copy, linkContinues: ownership, notes: notes,
                            destAvailable: cap.eligible ? cap.available : 0, entryId: entryId)
    }

    /// Starts a confirmed plan.
    @discardableResult
    public func enqueue(_ plan: TransferPlan, destFolderId: String? = nil) throws -> TransferJob {
        guard plan.fits else {
            throw CoreError.noSpace(size: plan.totalSize, shortfall: plan.totalSize - plan.destAvailable)
        }
        var job = TransferJob(sourceAccountId: plan.source.id, sourceFileId: plan.item.fileId, destAccountId: plan.dest.id,
                              destFolderId: destFolderId, entryId: plan.entryId, name: plan.item.name,
                              size: plan.totalSize, isFolder: plan.item.isFolder, mimeType: plan.item.mimeType,
                              method: plan.method, state: .queued)
        job.sourceUsageBefore = plan.source.quota?.usage
        try store.save(job)
        return job
    }

    /// A move requested from Finder waits here until the user confirms it in the app.
    @discardableResult
    public func request(account: String, file: String, to dest: String, entryId: String?) throws -> TransferJob {
        let p = try plan(account: account, file: file, to: dest, entryId: entryId)
        var job = try enqueue(p)
        job.state = .awaitingConfirmation
        try store.save(job)
        return job
    }

    public func confirm(_ jobId: String) throws {
        guard var job = try store.transfer(jobId), job.state == .awaitingConfirmation else { return }
        job.state = .queued
        try store.save(job)
    }

    public func cancel(_ jobId: String) throws {
        guard var job = try store.transfer(jobId) else { return }
        guard job.state == .awaitingConfirmation || job.state == .queued || job.state == .needsReview || job.state == .failed else {
            throw CoreError.notAllowed("A move that is running can't be cancelled; it will finish or stop safely.")
        }
        job.state = .cancelled
        job.message = "Cancelled. The original was not changed."
        try store.save(job)
        if let p = job.tempPermissionId, job.method == .copy, let drive = try? env.drive(job.sourceAccountId) {
            let fileId = job.sourceFileId
            Task { try? await drive.deletePermission(fileId: fileId, permissionId: p) }
        }
    }

    /// Retries only the parts that haven't finished.
    public func retry(_ jobId: String) async {
        guard var job = try? store.transfer(jobId) else { return }
        for var child in (try? store.transfers(parent: jobId)) ?? [] where !child.state.isFinished {
            child.state = .queued
            try? store.save(child)
        }
        job.state = .queued
        try? store.save(job)
        await run(jobId)
    }

    /// Resumes jobs left unfinished by a quit, crash, sleep or network loss.
    public func resumeUnfinished() async {
        // `.failed` = stopped by a network drop, sleep or rate limit; safe to continue from the saved step.
        for job in (try? store.transfers(states: [.queued, .running, .verified, .failed])) ?? [] where job.parentJobId == nil {
            await run(job.id)
        }
    }

    // MARK: Running

    public func run(_ jobId: String) async {
        guard var job = try? store.transfer(jobId),
              [.queued, .running, .verified, .failed].contains(job.state) else { return }
        job.state = job.state == .verified ? .verified : .running
        try? store.save(job)
        do {
            if job.isFolder { try await runFolder(&job) } else { try await runFile(&job) }
        } catch {
            job.message = describe(error)
            switch error {
            case CoreError.offline, CoreError.rateLimited, is CancellationError:
                job.state = .failed   // resumable as-is
                job.message = (job.message ?? "") + " The move will continue from where it stopped."
            case CoreError.verificationFailed:
                job.state = .needsReview
            default:
                job.state = .needsReview
            }
            try? store.save(job)
            Log.transfer.error("Transfer stopped: \(job.message ?? "", privacy: .public)")
        }
    }

    private func runFile(_ job: inout TransferJob) async throws {
        guard let source = try store.account(job.sourceAccountId), let dest = try store.account(job.destAccountId) else {
            throw CoreError.accountDisconnected
        }
        let src = try env.drive(source.id)
        let dst = try env.drive(dest.id)

        if job.step == .start && job.sourceMD5 == nil && job.sourceModified == nil {
            let f = try await src.getFile(job.sourceFileId)
            job.sourceMD5 = f.md5Checksum
            job.sourceModified = f.modifiedDate
            job.sourceHeadRevision = f.headRevisionId
            job.name = f.name
            job.mimeType = f.mimeType
            try store.save(job)
        }
        if job.destFolderId == nil {
            job.destFolderId = try await destinationFolder(for: job, dest: dest, src: src)
            try store.save(job)
        }
        let destFolder = job.destFolderId!

        switch job.method {
        case .ownership:
            if job.step == .start {
                let perm = try await src.createPermission(fileId: job.sourceFileId, email: dest.email, role: "writer", pendingOwner: true)
                job.tempPermissionId = perm.id
                job.step = .ownershipRequested
                try store.save(job)
            }
            if job.step == .ownershipRequested {
                try await dst.acceptOwnership(fileId: job.sourceFileId, permissionId: dest.permissionId)
                job.step = .ownershipAccepted
                try store.save(job)
            }
            if job.step == .ownershipAccepted {
                let f = try await dst.getFile(job.sourceFileId)
                let oldParents = (f.parents ?? []).filter { $0 != destFolder }
                _ = try await dst.update(job.sourceFileId, name: nil, addParents: [destFolder], removeParents: [],
                                         trashed: nil, appProperties: nil)
                for p in oldParents {
                    // The source account (now an editor) takes it out of its old folder; best effort.
                    _ = try? await src.update(job.sourceFileId, name: nil, addParents: [], removeParents: [p],
                                              trashed: nil, appProperties: nil)
                }
                job.step = .placed
                try store.save(job)
            }
            if job.step == .placed {
                let f = try await dst.getFile(job.sourceFileId)
                let isOwner = f.ownedByMe == true || (f.owners ?? []).contains { $0.permissionId == dest.permissionId }
                guard isOwner else { throw CoreError.verificationFailed("\(dest.email) is not the owner yet") }
                guard (f.parents ?? []).contains(destFolder) else {
                    throw CoreError.verificationFailed("the file is not in the destination folder")
                }
                job.destFileId = f.id
                job.step = .verified
                job.state = .done
                job.message = "Transfer verified. Same file and link; now owned by \(dest.email)."
                try store.save(job)
                try relink(job: job, destFile: f)
            }

        case .copy:
            if job.step == .start || job.step == .shared {
                if let existing = try await dst.findByAppProperty(AppProperty.transfer, job.id).first {
                    job.destFileId = existing.id   // created before an interruption: don't copy again
                    job.step = .copied
                    try store.save(job)
                }
            }
            if job.step == .start {
                let perm = try await src.createPermission(fileId: job.sourceFileId, email: dest.email, role: "reader", pendingOwner: false)
                job.tempPermissionId = perm.id
                job.step = .shared
                try store.save(job)
            }
            if job.step == .shared {
                let copy = try await dst.copy(job.sourceFileId, name: job.name, parent: destFolder,
                                              appProperties: [AppProperty.transfer: job.id])
                job.destFileId = copy.id
                job.step = .copied
                try store.save(job)
            }
            if job.step == .copied {
                guard let destFileId = job.destFileId else { throw CoreError.invalidResponse }
                let d = try await dst.getFile(destFileId)
                let s = try await src.getFile(job.sourceFileId)
                if let problem = verifyCopy(dest: d, source: s, destAccount: dest, destFolder: destFolder) {
                    job.state = .needsReview
                    job.message = "Copy kept but not trusted: \(problem). The original was not moved to Trash."
                    try store.save(job)
                    return
                }
                let unchanged = s.md5Checksum == job.sourceMD5 && s.headRevisionId == job.sourceHeadRevision
                    && s.modifiedDate.map { abs($0.timeIntervalSince(job.sourceModified ?? $0)) < 1 } ?? true
                if !unchanged {
                    job.state = .needsReview
                    job.message = "The original changed while it was being copied. Both versions were kept; the original was not moved to Trash."
                    try store.save(job)
                    return
                }
                job.step = .verified
                job.state = .verified
                try store.save(job)
            }
            if job.step == .verified {
                if let p = job.tempPermissionId {
                    try? await src.deletePermission(fileId: job.sourceFileId, permissionId: p)
                }
                _ = try await src.update(job.sourceFileId, name: nil, addParents: [], removeParents: [], trashed: true, appProperties: nil)
                job.step = .trashed
                job.state = .originalTrashed
                job.message = "Transfer verified. Original in Trash of \(source.email)."
                try store.save(job)
                let d = try await dst.getFile(job.destFileId!)
                try relink(job: job, destFile: d)
            }
        }
        let finishedId = job.id
        Task { await self.checkStorageRecovered(finishedId) }
    }

    private func runFolder(_ job: inout TransferJob) async throws {
        guard let source = try store.account(job.sourceAccountId), let dest = try store.account(job.destAccountId) else {
            throw CoreError.accountDisconnected
        }
        let src = try env.drive(source.id)
        let dst = try env.drive(dest.id)
        if job.destFileId == nil {
            if job.destFolderId == nil {
                job.destFolderId = try await destinationFolder(for: job, dest: dest, src: src)
            }
            let folder: DriveFile
            if let existing = try await dst.findByAppProperty(AppProperty.transfer, job.id).first {
                folder = existing
            } else {
                folder = try await dst.createFolder(name: job.name, parent: job.destFolderId!,
                                                    appProperties: [AppProperty.transfer: job.id])
            }
            try store.upsert([folder.toItem(accountId: dest.id)])
            job.destFileId = folder.id
            try store.save(job)
        }
        var children = try store.transfers(parent: job.id)
        if children.isEmpty {
            for child in try store.driveChildren(account: source.id, parent: job.sourceFileId) where child.ownedByMe {
                var c = TransferJob(parentJobId: job.id, sourceAccountId: source.id, sourceFileId: child.fileId,
                                    destAccountId: dest.id, destFolderId: job.destFileId, name: child.name,
                                    size: child.size, isFolder: child.isFolder, mimeType: child.mimeType,
                                    method: job.method, state: .queued)
                c.sourceUsageBefore = source.quota?.usage
                try store.save(c)
            }
            children = try store.transfers(parent: job.id)
        }
        for child in children where !child.state.isFinished && child.state != .cancelled {
            await run(child.id)
        }
        children = try store.transfers(parent: job.id)
        let failed = children.filter { !$0.state.isFinished }
        if failed.isEmpty {
            let remaining = try await src.listFiles(query: "'\(job.sourceFileId)' in parents and trashed=false",
                                                    pageToken: nil, pageSize: 1).files
            if remaining.isEmpty {
                _ = try await src.update(job.sourceFileId, name: nil, addParents: [], removeParents: [], trashed: true, appProperties: nil)
                try store.deleteDriveItem(account: source.id, file: job.sourceFileId)
                env.changed([.drive(account: source.id, file: job.sourceFileId)], deleted: true)
            }
            job.state = .done
            job.message = "All \(children.count) items moved and verified." + (remaining.isEmpty ? " The empty source folder is in Trash." : "")
        } else {
            let names = failed.prefix(10).map(\.name).joined(separator: ", ")
            job.state = .needsReview
            job.message = "\(failed.count) of \(children.count) items did not move: \(names)\(failed.count > 10 ? ", …" : ""). The source folder was kept. Retry moves only these."
        }
        try store.save(job)
    }

    // MARK: Helpers

    private func verifyCopy(dest d: DriveFile, source s: DriveFile, destAccount: Account, destFolder: String) -> String? {
        let owner = d.ownedByMe == true || (d.owners ?? []).contains { $0.permissionId == destAccount.permissionId }
        if !owner { return "\(destAccount.email) is not the owner of the copy" }
        if !(d.parents ?? []).contains(destFolder) { return "the copy is not in the destination folder" }
        if d.mimeType != s.mimeType { return "the file type changed (\(s.mimeType) → \(d.mimeType))" }
        if let sMD5 = s.md5Checksum {
            if d.md5Checksum != sMD5 { return "checksums differ" }
            if d.sizeBytes != s.sizeBytes { return "sizes differ" }
        }
        return nil
    }

    /// Where the moved file goes in the destination account:
    /// - a My Files file → the matching mirror folder (its My Files path is unchanged)
    /// - otherwise → the same folder path it had in the source account.
    private func destinationFolder(for job: TransferJob, dest: Account, src: DriveAPI) async throws -> String {
        if let entryId = job.entryId, let entry = try store.entry(entryId) {
            return try await env.layout.ensureMirrorFolder(layoutFolder: entry.parentId, account: dest.id)
        }
        let dst = try env.drive(dest.id)
        var rootId = dest.myDriveRootId
        if rootId == nil {
            rootId = try await dst.getFile("root").id
            let found = rootId
            try store.updateAccount(dest.id) { $0.myDriveRootId = found }
        }
        var names: [String] = []
        let sourceRoot = try store.account(job.sourceAccountId)?.myDriveRootId
        var parent = try store.driveItem(account: job.sourceAccountId, file: job.sourceFileId)?.parentId
        while let p = parent, p != sourceRoot, let folder = try store.driveItem(account: job.sourceAccountId, file: p) {
            names.insert(folder.name, at: 0)
            parent = folder.parentId
            if names.count > 64 { break }
        }
        var current = rootId!
        for name in names {
            let q = "'\(current)' in parents and name='\(DriveQuery.escape(name))' and mimeType='\(GoogleMime.folder)' and trashed=false"
            if let f = try await dst.listFiles(query: q, pageToken: nil, pageSize: 1).files.first {
                current = f.id
            } else {
                let f = try await dst.createFolder(name: name, parent: current, appProperties: [:])
                try store.upsert([f.toItem(accountId: dest.id)])
                current = f.id
            }
        }
        return current
    }

    /// Points the index and My Files entries at the file's new home.
    private func relink(job: TransferJob, destFile: DriveFile) throws {
        let item = destFile.toItem(accountId: job.destAccountId)
        var ids: [NodeID] = []
        try store.db.transaction {
            try store.upsert([item])
            try store.deleteDriveItem(account: job.sourceAccountId, file: job.sourceFileId)
            for var e in try store.entries(account: job.sourceAccountId, file: job.sourceFileId) {
                e.accountId = job.destAccountId
                e.fileId = destFile.id
                e.missingReason = nil
                try store.save(e)
                ids.append(.entry(e.id))
            }
        }
        env.changed([.drive(account: job.sourceAccountId, file: job.sourceFileId)], deleted: true)
        env.changed(ids + [.drive(account: job.destAccountId, file: destFile.id)])
    }

    /// Google's totals can take a while to update, and Trash counts until emptied. This reports
    /// "Storage recovered" only once the source account's usage has actually dropped.
    public func checkStorageRecovered(_ jobId: String) async {
        guard var job = try? store.transfer(jobId), !job.storageRecovered,
              let before = job.sourceUsageBefore, let size = job.size, size > 0 else { return }
        guard let quota = try? await env.accounts.refreshQuota(job.sourceAccountId) else { return }
        if quota.usage <= before - size / 2 {
            job.storageRecovered = true
            try? store.save(job)
        }
    }

    private func descendantFiles(account: String, folder: String) throws -> [DriveItem] {
        var out: [DriveItem] = []
        var stack = [folder]
        while let f = stack.popLast() {
            for c in try store.driveChildren(account: account, parent: f) {
                if c.isFolder { stack.append(c.fileId) } else { out.append(c) }
            }
        }
        return out
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
