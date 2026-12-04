import CryptoKit
import Foundation
@testable import CloudCore

/// In-memory Google Drive shared by several fake accounts. It models what the engines rely
/// on: ownership, sharing, parents, appProperties, resumable uploads, copy, Trash, quotas
/// and the changes feed. Used for simulated-account tests only.
final class FakeWorld: @unchecked Sendable {
    struct File {
        var id: String
        var name: String
        var mime: String
        var data: Data
        var parents: [String]
        var owner: String              // permissionId
        var readers: Set<String> = []
        var writers: Set<String> = []
        var pendingOwner: String?
        var trashed = false
        var appProperties: [String: String] = [:]
        var modified = Date()
        var revision = 1
        var isGoogleNative: Bool { GoogleMime.isGoogleNative(mime) }
        var md5: String? {
            mime == GoogleMime.folder || isGoogleNative ? nil
                : Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct User { var email: String; var permissionId: String; var limit: Int64?; var otherUsage: Int64 = 0 }

    let lock = NSRecursiveLock()
    var files: [String: File] = [:]
    var users: [String: User] = [:]        // by permissionId
    var changeLog: [(seq: Int, fileId: String)] = []
    var seq = 0
    var nextId = 0
    var sessions: [String: (meta: [String: Any], existing: String?, owner: String, data: Data, total: Int64)] = [:]

    /// Fault injection.
    var failCopyAfterCreate = false        // copy is created, then the call "crashes"
    var failCopyForNames: Set<String> = []
    var failNextChunk = false
    var calls: [String] = []

    func addUser(email: String, limit: Int64?, otherUsage: Int64 = 0) -> User {
        lock.lock(); defer { lock.unlock() }
        let perm = "perm-\(email)"
        let u = User(email: email, permissionId: perm, limit: limit, otherUsage: otherUsage)
        users[perm] = u
        files["root-\(perm)"] = File(id: "root-\(perm)", name: "My Drive", mime: GoogleMime.folder, data: Data(), parents: [], owner: perm)
        return u
    }

    func newId() -> String { nextId += 1; return "f\(nextId)" }

    func touch(_ id: String) { seq += 1; changeLog.append((seq, id)) }

    @discardableResult
    func addFile(owner: String, name: String, parent: String? = nil, size: Int = 10, mime: String = "application/octet-stream") -> File {
        lock.lock(); defer { lock.unlock() }
        let f = File(id: newId(), name: name, mime: mime, data: Data(repeating: 7, count: size),
                     parents: [parent ?? "root-\(owner)"], owner: owner)
        files[f.id] = f
        touch(f.id)
        return f
    }

    func usage(_ perm: String) -> Int64 {
        files.values.filter { $0.owner == perm && !$0.isGoogleNative && $0.mime != GoogleMime.folder }
            .reduce(0) { $0 + Int64($1.data.count) } + (users[perm]?.otherUsage ?? 0)
    }

    func visible(_ f: File, to perm: String) -> Bool {
        f.owner == perm || f.readers.contains(perm) || f.writers.contains(perm)
    }

    func liveFiles(named name: String) -> [File] {
        lock.withLock { files.values.filter { $0.name == name && !$0.trashed } }
    }
}

final class FakeDrive: DriveAPI, @unchecked Sendable {
    let world: FakeWorld
    let me: String

    init(world: FakeWorld, permissionId: String) { self.world = world; self.me = permissionId }

    private func wire(_ f: FakeWorld.File) -> DriveFile {
        let owner = world.users[f.owner]
        var d = DriveFile(id: f.id, name: f.name, mimeType: f.mime,
                          size: f.mime == GoogleMime.folder || f.isGoogleNative ? nil : Int64(f.data.count),
                          md5Checksum: f.md5, modifiedTime: f.modified, parents: f.parents, ownedByMe: f.owner == me,
                          owners: [.init(emailAddress: owner?.email, permissionId: f.owner)], trashed: f.trashed,
                          appProperties: f.appProperties.isEmpty ? nil : f.appProperties, headRevisionId: "r\(f.revision)")
        d.webViewLink = "https://drive.google.com/file/d/\(f.id)/view"
        return d
    }

    private func get(_ id: String) throws -> FakeWorld.File {
        let id = id == "root" ? "root-\(me)" : id
        guard let f = world.files[id], world.visible(f, to: me) else { throw CoreError.notFound }
        return f
    }

    func about() async throws -> DriveAbout {
        try world.lock.withLock {
            guard let u = world.users[me] else { throw CoreError.notFound }
            let usage = world.usage(me)
            let trash = world.files.values.filter { $0.owner == me && $0.trashed }.reduce(Int64(0)) { $0 + Int64($1.data.count) }
            return DriveAbout(user: .init(emailAddress: u.email, permissionId: me, displayName: nil),
                              storageQuota: .init(limit: u.limit, usage: usage, usageInDrive: usage - u.otherUsage, usageInDriveTrash: trash))
        }
    }

    func getFile(_ id: String) async throws -> DriveFile {
        try world.lock.withLock { wire(try get(id)) }
    }

    func listFiles(query: String, pageToken: String?, pageSize: Int) async throws -> DriveFileList {
        world.lock.withLock {
            world.calls.append("list:\(query)")
            var out = world.files.values.filter { world.visible($0, to: me) && !$0.id.hasPrefix("root-") }
            if query.contains("trashed=false") { out = out.filter { !$0.trashed } }
            if let r = query.range(of: #"key='([^']+)' and value='([^']+)'"#, options: .regularExpression) {
                let parts = String(query[r]).components(separatedBy: "'")
                out = out.filter { $0.appProperties[parts[1]] == parts[3] }
            }
            if let r = query.range(of: #"^'([^']+)' in parents"#, options: .regularExpression) {
                var parent = String(query[r]).components(separatedBy: "'")[1]
                if parent == "root" { parent = "root-\(me)" }
                out = out.filter { $0.parents.contains(parent) }
            }
            if let r = query.range(of: #"name='([^']*)'"#, options: .regularExpression) {
                let name = String(query[r]).components(separatedBy: "'")[1]
                out = out.filter { $0.name == name }
            }
            if query.contains("mimeType='\(GoogleMime.folder)'") { out = out.filter { $0.mime == GoogleMime.folder } }
            out.sort { $0.id < $1.id }
            let start = Int(pageToken ?? "0") ?? 0
            let page = Array(out.dropFirst(start).prefix(pageSize))
            let next = start + page.count < out.count ? String(start + page.count) : nil
            return DriveFileList(files: page.map(wire), nextPageToken: next)
        }
    }

    func startPageToken() async throws -> String { world.lock.withLock { String(world.seq) } }

    func changes(pageToken: String) async throws -> DriveChangeList {
        world.lock.withLock {
            let since = Int(pageToken) ?? 0
            let ids = Set(world.changeLog.filter { $0.seq > since }.map(\.fileId))
            let changes = ids.sorted().map { id -> DriveChangeList.Change in
                if let f = world.files[id], world.visible(f, to: me) {
                    return .init(fileId: id, removed: false, file: wire(f))
                }
                return .init(fileId: id, removed: true, file: nil)
            }
            return DriveChangeList(changes: changes, nextPageToken: nil, newStartPageToken: String(world.seq))
        }
    }

    func createFolder(name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile {
        world.lock.withLock {
            let p = parent == "root" ? "root-\(me)" : parent
            var f = FakeWorld.File(id: world.newId(), name: name, mime: GoogleMime.folder, data: Data(), parents: [p], owner: me)
            f.appProperties = appProperties
            world.files[f.id] = f
            world.touch(f.id)
            return wire(f)
        }
    }

    func update(_ id: String, name: String?, addParents: [String], removeParents: [String], trashed: Bool?,
                appProperties: [String: String]?) async throws -> DriveFile {
        try world.lock.withLock {
            var f = try get(id)
            guard f.owner == me || f.writers.contains(me) else { throw CoreError.http(status: 403, reason: "insufficientFilePermissions") }
            if let name { f.name = name }
            if let trashed { f.trashed = trashed }
            if let appProperties { f.appProperties.merge(appProperties) { $1 } }
            f.parents.removeAll { removeParents.contains($0) }
            f.parents += addParents.filter { !f.parents.contains($0) }
            world.files[f.id] = f
            world.touch(f.id)
            return wire(f)
        }
    }

    func copy(_ id: String, name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile {
        try world.lock.withLock {
            let src = try get(id)
            if world.failCopyForNames.contains(src.name) { throw CoreError.http(status: 500, reason: "backendError") }
            var f = FakeWorld.File(id: world.newId(), name: name, mime: src.mime, data: src.data, parents: [parent], owner: me)
            f.appProperties = appProperties
            world.files[f.id] = f
            world.touch(f.id)
            if world.failCopyAfterCreate {
                world.failCopyAfterCreate = false
                throw CoreError.offline   // the copy exists in Drive but the app never heard back
            }
            return wire(f)
        }
    }

    func download(_ id: String, to url: URL, progress: Progress?) async throws {
        let data = try world.lock.withLock { try get(id).data }
        try data.write(to: url)
    }

    func export(_ id: String, mimeType: String, to url: URL) async throws {
        try Data("exported".utf8).write(to: url)
    }

    func startUpload(existingFileId: String?, name: String?, parent: String?, mimeType: String, size: Int64,
                     appProperties: [String: String]) async throws -> URL {
        world.lock.withLock {
            let sid = "s\(world.sessions.count + 1)"
            var meta: [String: Any] = ["mime": mimeType, "props": appProperties]
            if let name { meta["name"] = name }
            if let parent { meta["parent"] = parent == "root" ? "root-\(me)" : parent }
            world.sessions[sid] = (meta, existingFileId, me, Data(), size)
            return URL(string: "fake://upload/\(sid)")!
        }
    }

    func uploadStatus(session: URL, size: Int64) async throws -> UploadStatus {
        try world.lock.withLock {
            guard let s = world.sessions[session.lastPathComponent] else { throw CoreError.notFound }
            if let done = s.meta["done"] as? String { return .complete(wire(world.files[done]!)) }
            return .incomplete(offset: Int64(s.data.count))
        }
    }

    func uploadChunk(session: URL, data: Data, offset: Int64, total: Int64) async throws -> UploadStatus {
        try world.lock.withLock {
            let sid = session.lastPathComponent
            guard var s = world.sessions[sid] else { throw CoreError.notFound }
            if world.failNextChunk { world.failNextChunk = false; throw CoreError.offline }
            guard offset == Int64(s.data.count) else { return .incomplete(offset: Int64(s.data.count)) }
            s.data.append(data)
            if Int64(s.data.count) < s.total { world.sessions[sid] = s; return .incomplete(offset: Int64(s.data.count)) }
            let props = s.meta["props"] as? [String: String] ?? [:]
            let file: FakeWorld.File
            if let existing = s.existing {
                var f = world.files[existing]!
                f.data = s.data; f.revision += 1; f.modified = Date()
                f.appProperties.merge(props) { $1 }
                world.files[existing] = f
                file = f
            } else {
                let size = Int64(s.data.count)
                if let limit = world.users[me]?.limit, world.usage(me) + size > limit {
                    throw CoreError.googleQuotaExceeded
                }
                var f = FakeWorld.File(id: world.newId(), name: s.meta["name"] as? String ?? "Untitled",
                                       mime: s.meta["mime"] as? String ?? "", data: s.data,
                                       parents: [s.meta["parent"] as? String ?? "root-\(me)"], owner: me)
                f.appProperties = props
                world.files[f.id] = f
                file = f
            }
            world.touch(file.id)
            s.meta["done"] = file.id
            world.sessions[sid] = s
            return .complete(wire(file))
        }
    }

    func listPermissions(_ fileId: String) async throws -> [DrivePermission] {
        try world.lock.withLock {
            let f = try get(fileId)
            return [DrivePermission(id: f.owner, emailAddress: world.users[f.owner]?.email, role: "owner", type: "user", pendingOwner: nil)]
        }
    }

    func createPermission(fileId: String, email: String, role: String, pendingOwner: Bool) async throws -> DrivePermission {
        try world.lock.withLock {
            var f = try get(fileId)
            guard f.owner == me else { throw CoreError.http(status: 403, reason: "forbidden") }
            guard let u = world.users.values.first(where: { $0.email == email }) else { throw CoreError.notFound }
            if role == "writer" { f.writers.insert(u.permissionId) } else { f.readers.insert(u.permissionId) }
            if pendingOwner { f.pendingOwner = u.permissionId }
            world.files[fileId] = f
            world.touch(fileId)
            return DrivePermission(id: u.permissionId, emailAddress: email, role: role, type: "user", pendingOwner: pendingOwner)
        }
    }

    func acceptOwnership(fileId: String, permissionId: String) async throws {
        try world.lock.withLock {
            var f = try get(fileId)
            guard f.pendingOwner == me, permissionId == me else { throw CoreError.http(status: 403, reason: "pendingOwnerRequired") }
            f.writers.insert(f.owner)
            f.writers.remove(me)
            f.owner = me
            f.pendingOwner = nil
            world.files[fileId] = f
            world.touch(fileId)
        }
    }

    func deletePermission(fileId: String, permissionId: String) async throws {
        try world.lock.withLock {
            var f = try get(fileId)
            f.readers.remove(permissionId)
            f.writers.remove(permissionId)
            world.files[fileId] = f
            world.touch(fileId)
        }
    }
}

/// Test harness: an in-memory store wired to fake accounts.
final class Harness: @unchecked Sendable {
    let world = FakeWorld()
    let env: CoreEnvironment
    let tmp: URL
    private var drives: [String: FakeDrive] = [:]
    private let lock = NSLock()

    init() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcs-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        AppConfig.containerOverride = tmp
        env = CoreEnvironment(store: try Store.inMemory(), tokens: MemoryTokenStore(), oauth: nil)
        let world = self.world
        env.driveFactory = { [weak self] accountId in
            guard let self else { return FakeDrive(world: world, permissionId: "gone") }
            let perm = (try? self.env.store.account(accountId))?.permissionId ?? "unknown"
            return self.lock.withLock {
                if let d = self.drives[perm] { return d }
                let d = FakeDrive(world: self.world, permissionId: perm)
                self.drives[perm] = d
                return d
            }
        }
    }

    /// Connects a fake account (Google sign-in is replaced by registering its about() data).
    @discardableResult
    func connect(_ email: String, limitGB: Double?, otherUsageGB: Double = 0, nickname: String = "",
                 reserveGB: Double = 0, autoUpload: Bool = true) async throws -> Account {
        let u = world.addUser(email: email, limit: limitGB.map { gb($0) }, otherUsage: gb(otherUsageGB))
        let about = try await FakeDrive(world: world, permissionId: u.permissionId).about()
        let (a, _) = try env.accounts.register(about: about, tokens: TokenSet(refreshToken: "r", accessToken: "a", expiresAt: .distantFuture, scope: GoogleOAuth.driveScope))
        try env.accounts.setNickname(a.id, nickname)
        try env.accounts.setReserve(a.id, bytes: gb(reserveGB))
        try env.accounts.setAutoUpload(a.id, autoUpload)
        await env.indexer.fullIndex(a.id)
        return try env.store.account(a.id)!
    }

    func localFile(_ name: String, bytes: Int) throws -> URL {
        let url = tmp.appendingPathComponent(UUID().uuidString + "-" + name)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        return url
    }
}

func gb(_ v: Double) -> Int64 { Int64(v * 1_000_000_000) }
