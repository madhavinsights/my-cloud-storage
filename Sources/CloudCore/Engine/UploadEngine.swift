import CryptoKit
import Foundation

/// Persistent, resumable uploads.
///
/// 1. `prepare…` copies the file into the app-group staging folder (an APFS clone, so it is
///    instant and uses no extra space until the original changes) and records the upload.
/// 2. `place` picks the account and *promises* the space inside a database transaction, so two
///    uploads (even from two processes) can never be promised the same free space.
/// 3. `run` re-checks Google's free space, uploads in resumable chunks, verifies the MD5 Google
///    reports, and only then deletes the staged copy.
///
/// After a crash or restart, `run` first asks Google whether the upload session already
/// finished, or whether a file tagged with this upload's ID exists, before uploading again.
public final class UploadEngine: @unchecked Sendable {
    public static let chunkSize = 16 * 1024 * 1024   // multiple of 256 KiB, as Drive requires

    // Strong on purpose: background tasks (e.g. storage checks) may outlive the caller.
    let env: CoreEnvironment
    init(env: CoreEnvironment) { self.env = env }
    private var store: Store { env.store }

    // MARK: Prepare

    public func prepareCreate(contents: URL, name: String, mimeType: String,
                              target: PendingUpload.Target) throws -> PendingUpload {
        var u: PendingUpload
        if let existing = try store.unfinishedUpload(target: target, name: name) {
            u = existing           // the system is retrying the same save
        } else {
            let id = UUID().uuidString
            var entryId: String?
            var accountId: String?
            switch target {
            case .myFiles: entryId = UUID().uuidString
            case .account(let a, _): accountId = a
            }
            u = PendingUpload(id: id, kind: .create, target: target, entryId: entryId, accountId: accountId,
                              name: name, mimeType: mimeType, size: 0,
                              stagingPath: AppConfig.stagingDirectory.appendingPathComponent(id).path)
        }
        try stage(contents, into: &u)
        if u.state != .uploading { u.state = .waiting }
        try store.save(u)
        return u
    }

    public func prepareUpdate(contents: URL, account: String, file: String, mimeType: String) throws -> PendingUpload {
        let target = PendingUpload.Target.account(accountId: account, driveParentId: "update:\(file)")
        var u: PendingUpload
        if let existing = try store.unfinishedUpload(target: target, name: file) {
            u = existing
            u.sessionURL = nil     // new contents → new session
        } else {
            let id = UUID().uuidString
            u = PendingUpload(id: id, kind: .update, target: target, accountId: account, fileId: file,
                              name: file, mimeType: mimeType, size: 0,
                              stagingPath: AppConfig.stagingDirectory.appendingPathComponent(id).path)
        }
        u.previousSize = (try store.driveItem(account: account, file: file))?.size ?? 0
        u.pinnedAccount = true
        try stage(contents, into: &u)
        u.state = .waiting
        try store.save(u)
        return u
    }

    private func stage(_ contents: URL, into u: inout PendingUpload) throws {
        let dest = u.stagingURL
        if contents.standardizedFileURL != dest.standardizedFileURL {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: contents, to: dest)   // APFS clone
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        u.size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        u.localMD5 = try Self.md5(of: dest)
        u.sessionURL = u.kind == .create ? u.sessionURL : nil
    }

    // MARK: Place

    /// Chooses an account (unless fixed) and reserves the space. Throws `CoreError.noSpace`
    /// with the exact shortfall when nothing fits; the upload and its local copy are kept.
    @discardableResult
    public func place(_ id: String) async throws -> PendingUpload {
        guard var u = try store.upload(id) else { throw CoreError.notFound }
        await env.accounts.refreshQuotasIfStale(maxAge: 60)
        let preferred: [String]
        let fixedAccount: String?
        switch u.target {
        case .account(let a, _): fixedAccount = a; preferred = []
        case .myFiles(let parent):
            fixedAccount = u.pinnedAccount ? u.accountId : nil
            preferred = try env.layout.preferredAccounts(forFolder: parent)
        }
        let need = u.kind == .update ? max(0, u.size - u.previousSize) : u.size

        let decision: PlacementDecision = try store.db.transaction {
            let accounts = try store.accounts()
            let promised = try store.promisedBytesByAccount(excluding: u.id)
            let d: PlacementDecision
            if let fixedAccount {
                let caps = Placement.capacities(accounts: accounts.filter { $0.id == fixedAccount },
                                                promised: promised, automatic: false)
                guard let cap = caps.first else { throw CoreError.accountDisconnected }
                if !cap.eligible && cap.ineligibleReason == "Needs reconnection" {
                    throw CoreError.needsReconnect(accountId: fixedAccount)
                }
                d = cap.eligible && cap.available >= need
                    ? .account(fixedAccount)
                    : .noFit(shortfall: need - (cap.eligible ? cap.available : 0), bestAccountId: fixedAccount)
            } else {
                let caps = Placement.capacities(accounts: accounts, promised: promised, automatic: true)
                d = Placement.choose(size: need, capacities: caps, preferred: preferred)
            }
            switch d {
            case .account(let a):
                u.accountId = a
                u.promisedBytes = need
                u.shortfall = 0
                u.state = .waiting
                u.lastError = nil
            case .noFit(let shortfall, _):
                if fixedAccount == nil { u.accountId = nil }
                u.promisedBytes = 0
                u.shortfall = shortfall
                u.state = .needsSpace
            }
            try store.save(u)
            return d
        }
        notify(u)
        if case .noFit(let shortfall, _) = decision { throw CoreError.noSpace(size: need, shortfall: shortfall) }
        return u
    }

    // MARK: Run

    /// Places (if needed) and uploads. Returns the Drive file Google confirmed.
    @discardableResult
    public func process(_ id: String, progress: Progress? = nil) async throws -> DriveFile {
        guard let u = try store.upload(id) else { throw CoreError.notFound }
        if u.accountId == nil || u.state == .needsSpace || u.promisedBytes == 0 && u.size > 0 && u.kind == .create && u.sessionURL == nil {
            try await place(id)
        }
        return try await run(id, progress: progress, replaceAttempts: 2)
    }

    private func run(_ id: String, progress: Progress?, replaceAttempts: Int) async throws -> DriveFile {
        guard var u = try store.upload(id), let accountId = u.accountId else { throw CoreError.notFound }
        guard let account = try store.account(accountId) else { throw CoreError.accountDisconnected }
        if account.status == .needsReconnect {
            u.state = .needsReconnect; try store.save(u); notify(u)
            throw CoreError.needsReconnect(accountId: accountId)
        }
        guard account.status == .connected else { throw CoreError.accountDisconnected }
        let drive = try env.drive(accountId)

        do {
            // Re-check space right before a new upload: Gmail, Photos or other apps may have used it.
            if u.sessionURL == nil && u.kind == .create {
                let quota = try await env.accounts.refreshQuota(accountId)
                let others = try store.promisedBytesByAccount(excluding: u.id)[accountId] ?? 0
                let available = quota.free.map { $0 - account.reserveBytes - others } ?? Int64.max
                if available < u.size {
                    if case .myFiles = u.target, !u.pinnedAccount, replaceAttempts > 0 {
                        u.accountId = nil; u.promisedBytes = 0
                        try store.save(u)
                        try await place(id)
                        return try await run(id, progress: progress, replaceAttempts: replaceAttempts - 1)
                    }
                    u.state = .needsSpace; u.shortfall = u.size - max(0, available); u.promisedBytes = 0
                    try store.save(u); notify(u)
                    throw CoreError.noSpace(size: u.size, shortfall: u.shortfall)
                }
            }

            u.state = .uploading
            try store.save(u)
            notify(u)
            progress?.totalUnitCount = max(1, u.size)

            var status: UploadStatus = .incomplete(offset: 0)
            if let s = u.sessionURL.flatMap(URL.init(string:)) {
                do { status = try await drive.uploadStatus(session: s, size: u.size) } catch CoreError.notFound {
                    u.sessionURL = nil
                }
            }
            if u.sessionURL == nil {
                if u.kind == .create, let found = try await drive.findByAppProperty(AppProperty.upload, u.id).first {
                    status = .complete(found)   // Google already has it (e.g. crash after upload finished)
                } else {
                    var props = [AppProperty.upload: u.id]
                    if let e = u.entryId { props[AppProperty.entry] = e }
                    let parent = u.kind == .create ? try await resolveParent(u, account: accountId) : nil
                    let session = try await drive.startUpload(
                        existingFileId: u.kind == .update ? u.fileId : nil,
                        name: u.kind == .create ? FinderNaming.driveName(finderName: u.name, mime: u.mimeType) : nil,
                        parent: parent, mimeType: u.mimeType, size: u.size, appProperties: props)
                    u.sessionURL = session.absoluteString
                    try store.save(u)
                    status = .incomplete(offset: 0)
                }
            }

            if case .incomplete = status, let session = u.sessionURL.flatMap(URL.init(string:)) {
                status = try await sendChunks(u, session: session, from: status, drive: drive, progress: progress)
            }
            guard case .complete(let file) = status else { throw CoreError.invalidResponse }

            if let local = u.localMD5, let remote = file.md5Checksum, local != remote {
                throw CoreError.verificationFailed("Google's checksum does not match the local file")
            }
            try finish(&u, file: file, account: accountId)
            progress?.completedUnitCount = progress?.totalUnitCount ?? 0
            return file
        } catch {
            if var latest = try? store.upload(id) {
                switch error {
                case CoreError.offline, CoreError.rateLimited, is CancellationError:
                    latest.state = .waiting
                case CoreError.needsReconnect:
                    latest.state = .needsReconnect
                case CoreError.googleQuotaExceeded:
                    latest.state = .needsSpace; latest.shortfall = max(latest.shortfall, 1); latest.promisedBytes = 0
                case CoreError.noSpace:
                    break
                default:
                    latest.state = .failed
                }
                latest.lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                try? store.save(latest)
                notify(latest)
            }
            if case CoreError.googleQuotaExceeded = error { throw CoreError.noSpace(size: u.size, shortfall: 0) }
            throw error
        }
    }

    private func sendChunks(_ u: PendingUpload, session: URL, from start: UploadStatus, drive: DriveAPI,
                            progress: Progress?) async throws -> UploadStatus {
        let handle = try FileHandle(forReadingFrom: u.stagingURL)
        defer { try? handle.close() }
        var status = start
        while case .incomplete(let offset) = status {
            try Task.checkCancellation()
            if progress?.isCancelled == true { throw CancellationError() }
            progress?.completedUnitCount = offset
            let length = Int(min(Int64(Self.chunkSize), max(0, u.size - offset)))
            try handle.seek(toOffset: UInt64(offset))
            let data = length > 0 ? (try handle.read(upToCount: length) ?? Data()) : Data()
            if length > 0 && data.isEmpty { throw CoreError.verificationFailed("the local copy is shorter than expected") }
            let next = try await drive.uploadChunk(session: session, data: data, offset: offset, total: u.size)
            if case .incomplete(let newOffset) = next, newOffset <= offset, length == 0 {
                throw CoreError.invalidResponse
            }
            status = next
        }
        return status
    }

    private func resolveParent(_ u: PendingUpload, account: String) async throws -> String {
        switch u.target {
        case .myFiles(let layoutParent):
            return try await env.layout.ensureMirrorFolder(layoutFolder: layoutParent, account: account)
        case .account(_, let parent):
            return parent
        }
    }

    private func finish(_ u: inout PendingUpload, file: DriveFile, account: String) throws {
        let item = file.toItem(accountId: account)
        var changed: [NodeID] = []
        try store.db.transaction {
            try store.upsert([item])
            if u.kind == .create, case .myFiles(let parent) = u.target, let entryId = u.entryId {
                var e = try store.entry(entryId) ?? LayoutEntry(id: entryId, parentId: parent, name: u.name, isFolder: false)
                if let clash = try store.entry(parent: parent, name: e.name), clash.id != entryId {
                    e.name = try env.layout.uniqueName(parent: parent, e.name)
                }
                e.accountId = account
                e.fileId = file.id
                e.missingReason = nil
                e.modified = Date()
                try store.save(e)
                changed += [.entry(entryId), env.layout.parentNode(parent)]
            }
            u.state = .done
            u.fileId = file.id
            u.promisedBytes = 0
            u.lastError = nil
            try store.save(u)
        }
        try? FileManager.default.removeItem(at: u.stagingURL)
        env.changed(changed + env.nodeIDs(account: account, file: file.id))
    }

    // MARK: User decisions

    /// "Choose an account" after a no-space prompt. The My Files path is unchanged.
    public func chooseAccount(_ uploadId: String, account: String) throws {
        guard var u = try store.upload(uploadId) else { throw CoreError.notFound }
        u.accountId = account
        u.pinnedAccount = true
        u.state = .waiting
        u.promisedBytes = 0
        u.sessionURL = nil
        if case .account(_, _) = u.target, u.kind == .create {
            // Saved into a specific account folder: the file lands at the top of the chosen account.
            u.target = .account(accountId: account, driveParentId: "root")
        }
        try store.save(u)
        notify(u)
    }

    /// Cancels an upload. If `saveCopyTo` is given, the local data is copied there first.
    public func cancel(_ uploadId: String, saveCopyTo folder: URL?) throws {
        guard var u = try store.upload(uploadId) else { return }
        if let folder { _ = try env.accounts.saveLocalCopies(of: [u], to: folder) }
        u.state = .cancelled
        u.promisedBytes = 0
        try store.save(u)
        try? FileManager.default.removeItem(at: u.stagingURL)
        notify(u)
    }

    /// Local copy of a file that hasn't finished uploading (served to apps that open it).
    public func stagedCopy(entry: String) throws -> URL? {
        guard let u = try store.unfinishedUpload(entry: entry),
              FileManager.default.fileExists(atPath: u.stagingPath) else { return nil }
        return u.stagingURL
    }

    private func notify(_ u: PendingUpload) {
        var ids: [NodeID] = []
        if let e = u.entryId, (try? store.entry(e)) != nil { ids.append(.entry(e)) }
        if let a = u.accountId, let f = u.fileId { ids += env.nodeIDs(account: a, file: f) }
        env.changed(ids)
    }

    // MARK: Checksums

    public static func md5(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
