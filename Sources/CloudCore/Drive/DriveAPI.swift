import Foundation

// MARK: Wire types (Drive REST v3)

public struct DriveFile: Decodable, Sendable, Hashable {
    public struct Owner: Decodable, Sendable, Hashable {
        public var emailAddress: String?
        public var permissionId: String?
        public init(emailAddress: String?, permissionId: String?) {
            self.emailAddress = emailAddress; self.permissionId = permissionId
        }
    }

    public var id: String
    public var name: String
    public var mimeType: String
    public var size: String?
    public var md5Checksum: String?
    public var modifiedTime: String?
    public var createdTime: String?
    public var parents: [String]?
    public var ownedByMe: Bool?
    public var owners: [Owner]?
    public var webViewLink: String?
    public var headRevisionId: String?
    public var trashed: Bool?
    public var appProperties: [String: String]?

    public init(id: String, name: String, mimeType: String, size: Int64? = nil, md5Checksum: String? = nil,
                modifiedTime: Date? = nil, parents: [String]? = nil, ownedByMe: Bool? = true,
                owners: [Owner]? = nil, trashed: Bool? = false, appProperties: [String: String]? = nil,
                headRevisionId: String? = nil) {
        self.id = id; self.name = name; self.mimeType = mimeType; self.size = size.map { String($0) }
        self.md5Checksum = md5Checksum; self.modifiedTime = modifiedTime.map(DriveDate.format)
        self.createdTime = self.modifiedTime; self.parents = parents; self.ownedByMe = ownedByMe
        self.owners = owners; self.webViewLink = nil; self.headRevisionId = headRevisionId
        self.trashed = trashed; self.appProperties = appProperties
    }

    public var sizeBytes: Int64? { size.flatMap { Int64($0) } }
    public var modifiedDate: Date? { modifiedTime.flatMap(DriveDate.parse) }

    public func toItem(accountId: String) -> DriveItem {
        DriveItem(accountId: accountId, fileId: id, name: name, mimeType: mimeType, size: sizeBytes,
                  md5: md5Checksum, modified: modifiedDate, created: createdTime.flatMap(DriveDate.parse),
                  parentId: parents?.first, ownedByMe: ownedByMe ?? false,
                  ownerEmail: owners?.first?.emailAddress, trashed: trashed ?? false, webLink: webViewLink,
                  headRevision: headRevisionId, entryTag: appProperties?[AppProperty.entry],
                  transferTag: appProperties?[AppProperty.transfer], uploadTag: appProperties?[AppProperty.upload])
    }
}

/// Small tags the app writes on Drive files (Drive limits each key+value to 124 bytes).
public enum AppProperty {
    public static let entry = "mcs_entry"        // My Files entry id
    public static let upload = "mcs_upload"      // upload id: finds an upload Google already received
    public static let transfer = "mcs_transfer"  // transfer job id: finds a copy already created
    public static let mirrorRoot = "mcs_root"    // marks the "My Cloud Storage" folder in each Drive
}

public struct DriveFileList: Decodable, Sendable {
    public var files: [DriveFile]
    public var nextPageToken: String?
    public init(files: [DriveFile], nextPageToken: String?) { self.files = files; self.nextPageToken = nextPageToken }
}

public struct DriveChangeList: Decodable, Sendable {
    public struct Change: Decodable, Sendable {
        public var fileId: String?
        public var removed: Bool?
        public var file: DriveFile?
        public init(fileId: String?, removed: Bool?, file: DriveFile?) {
            self.fileId = fileId; self.removed = removed; self.file = file
        }
    }
    public var changes: [Change]
    public var nextPageToken: String?
    public var newStartPageToken: String?
    public init(changes: [Change], nextPageToken: String?, newStartPageToken: String?) {
        self.changes = changes; self.nextPageToken = nextPageToken; self.newStartPageToken = newStartPageToken
    }
}

public struct DriveAbout: Decodable, Sendable {
    public struct User: Decodable, Sendable {
        public var emailAddress: String
        public var permissionId: String
        public var displayName: String?
        public init(emailAddress: String, permissionId: String, displayName: String?) {
            self.emailAddress = emailAddress; self.permissionId = permissionId; self.displayName = displayName
        }
    }
    public struct StorageQuota: Decodable, Sendable {
        public var limit: String?
        public var usage: String?
        public var usageInDrive: String?
        public var usageInDriveTrash: String?
        public init(limit: Int64?, usage: Int64, usageInDrive: Int64, usageInDriveTrash: Int64) {
            self.limit = limit.map { String($0) }; self.usage = String(usage)
            self.usageInDrive = String(usageInDrive); self.usageInDriveTrash = String(usageInDriveTrash)
        }
    }
    public var user: User
    public var storageQuota: StorageQuota
    public init(user: User, storageQuota: StorageQuota) { self.user = user; self.storageQuota = storageQuota }

    public var quota: Quota {
        Quota(limit: storageQuota.limit.flatMap { Int64($0) }, usage: storageQuota.usage.flatMap { Int64($0) } ?? 0,
              usageInDrive: storageQuota.usageInDrive.flatMap { Int64($0) } ?? 0,
              usageInDriveTrash: storageQuota.usageInDriveTrash.flatMap { Int64($0) } ?? 0, updated: Date())
    }
}

public struct DrivePermission: Decodable, Sendable, Hashable {
    public var id: String
    public var emailAddress: String?
    public var role: String?
    public var type: String?
    public var pendingOwner: Bool?
    public init(id: String, emailAddress: String?, role: String?, type: String?, pendingOwner: Bool?) {
        self.id = id; self.emailAddress = emailAddress; self.role = role; self.type = type; self.pendingOwner = pendingOwner
    }
}

public enum UploadStatus: Sendable {
    case complete(DriveFile)
    case incomplete(offset: Int64)
}

public enum DriveDate {
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    public static func parse(_ s: String) -> Date? { fractional.date(from: s) ?? plain.date(from: s) }
    public static func format(_ d: Date) -> String { fractional.string(from: d) }
}

/// Everything the sync engines need from Google Drive. `DriveClient` implements it over
/// HTTPS; the unit tests use an in-memory fake.
public protocol DriveAPI: AnyObject, Sendable {
    func about() async throws -> DriveAbout
    func getFile(_ id: String) async throws -> DriveFile
    func listFiles(query: String, pageToken: String?, pageSize: Int) async throws -> DriveFileList
    func startPageToken() async throws -> String
    func changes(pageToken: String) async throws -> DriveChangeList
    func createFolder(name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile
    func update(_ id: String, name: String?, addParents: [String], removeParents: [String], trashed: Bool?,
                appProperties: [String: String]?) async throws -> DriveFile
    func copy(_ id: String, name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile
    func download(_ id: String, to url: URL, progress: Progress?) async throws
    func export(_ id: String, mimeType: String, to url: URL) async throws
    func startUpload(existingFileId: String?, name: String?, parent: String?, mimeType: String, size: Int64,
                     appProperties: [String: String]) async throws -> URL
    func uploadStatus(session: URL, size: Int64) async throws -> UploadStatus
    func uploadChunk(session: URL, data: Data, offset: Int64, total: Int64) async throws -> UploadStatus
    func listPermissions(_ fileId: String) async throws -> [DrivePermission]
    func createPermission(fileId: String, email: String, role: String, pendingOwner: Bool) async throws -> DrivePermission
    func acceptOwnership(fileId: String, permissionId: String) async throws
    func deletePermission(fileId: String, permissionId: String) async throws
}

public extension DriveAPI {
    /// Lists every page of a query.
    func listAll(query: String) async throws -> [DriveFile] {
        var token: String?
        var out: [DriveFile] = []
        repeat {
            let page = try await listFiles(query: query, pageToken: token, pageSize: 1000)
            out += page.files
            token = page.nextPageToken
        } while token != nil
        return out
    }

    func findByAppProperty(_ key: String, _ value: String) async throws -> [DriveFile] {
        try await listFiles(query: "appProperties has { key='\(key)' and value='\(DriveQuery.escape(value))' } and trashed=false",
                            pageToken: nil, pageSize: 10).files
    }
}

public enum DriveQuery {
    public static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }
}
