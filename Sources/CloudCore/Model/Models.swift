import Foundation

public enum AccountStatus: String, Codable, Sendable {
    case connected, needsReconnect, disconnected
}

public enum IndexState: String, Codable, Sendable {
    case notStarted, indexing, ready, failed
}

/// Google's reported quota (Drive API `about.storageQuota`). Personal storage is shared by
/// Drive, Gmail and Photos; the API only splits out Drive, so the rest is "Other Google storage".
public struct Quota: Codable, Hashable, Sendable {
    public var limit: Int64?            // nil = unlimited
    public var usage: Int64             // whole account
    public var usageInDrive: Int64
    public var usageInDriveTrash: Int64
    public var updated: Date

    public init(limit: Int64?, usage: Int64, usageInDrive: Int64, usageInDriveTrash: Int64, updated: Date = Date()) {
        self.limit = limit
        self.usage = usage
        self.usageInDrive = usageInDrive
        self.usageInDriveTrash = usageInDriveTrash
        self.updated = updated
    }

    /// nil means unlimited.
    public var free: Int64? { limit.map { max(0, $0 - usage) } }
    public var otherGoogleStorage: Int64 { max(0, usage - usageInDrive) }
}

public struct Account: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var permissionId: String     // Google's stable user id in Drive
    public var email: String
    public var nickname: String
    public var autoUpload: Bool
    public var reserveBytes: Int64
    public var status: AccountStatus
    public var quota: Quota?
    public var myDriveRootId: String?
    public var mirrorRootId: String?
    public var changesToken: String?
    public var indexState: IndexState
    public var indexedCount: Int
    public var indexError: String?
    public var addedAt: Date
    public var sortOrder: Int

    public init(id: String = UUID().uuidString, permissionId: String, email: String, nickname: String = "",
                autoUpload: Bool = true, reserveBytes: Int64 = 0, status: AccountStatus = .connected,
                quota: Quota? = nil, myDriveRootId: String? = nil, mirrorRootId: String? = nil,
                changesToken: String? = nil, indexState: IndexState = .notStarted, indexedCount: Int = 0,
                indexError: String? = nil, addedAt: Date = Date(), sortOrder: Int = 0) {
        self.id = id; self.permissionId = permissionId; self.email = email; self.nickname = nickname
        self.autoUpload = autoUpload; self.reserveBytes = reserveBytes; self.status = status
        self.quota = quota; self.myDriveRootId = myDriveRootId; self.mirrorRootId = mirrorRootId
        self.changesToken = changesToken; self.indexState = indexState; self.indexedCount = indexedCount
        self.indexError = indexError; self.addedAt = addedAt; self.sortOrder = sortOrder
    }

    public var displayName: String { nickname.trimmingCharacters(in: .whitespaces).isEmpty ? email : nickname }
    /// Counts toward the 20-account limit.
    public var occupiesSlot: Bool { status != .disconnected }
    public var isConsumerAccount: Bool {
        let domain = email.split(separator: "@").last.map { $0.lowercased() } ?? ""
        return domain == "gmail.com" || domain == "googlemail.com"
    }
}

public enum GoogleMime {
    public static let folder = "application/vnd.google-apps.folder"
    public static let document = "application/vnd.google-apps.document"
    public static let spreadsheet = "application/vnd.google-apps.spreadsheet"
    public static let presentation = "application/vnd.google-apps.presentation"
    public static let drawing = "application/vnd.google-apps.drawing"
    public static let form = "application/vnd.google-apps.form"
    public static let shortcut = "application/vnd.google-apps.shortcut"

    public static func isGoogleNative(_ mime: String) -> Bool {
        mime.hasPrefix("application/vnd.google-apps.") && mime != folder
    }

    /// Finder shows native Google files as small link files that the companion app opens
    /// in the browser.
    public static func linkExtension(for mime: String) -> String {
        switch mime {
        case document: return "gdoc"
        case spreadsheet: return "gsheet"
        case presentation: return "gslides"
        case drawing: return "gdraw"
        case form: return "gform"
        default: return "glink"
        }
    }

    public static let linkExtensions: Set<String> = ["gdoc", "gsheet", "gslides", "gdraw", "gform", "glink"]

    public struct ExportFormat: Hashable, Sendable {
        public let label: String
        public let mimeType: String
        public let fileExtension: String
    }

    public static func exportFormats(for mime: String) -> [ExportFormat] {
        let pdf = ExportFormat(label: "PDF", mimeType: "application/pdf", fileExtension: "pdf")
        switch mime {
        case document:
            return [ExportFormat(label: "Word", mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", fileExtension: "docx"), pdf]
        case spreadsheet:
            return [ExportFormat(label: "Excel", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", fileExtension: "xlsx"), pdf]
        case presentation:
            return [ExportFormat(label: "PowerPoint", mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation", fileExtension: "pptx"), pdf]
        case drawing:
            return [ExportFormat(label: "PNG", mimeType: "image/png", fileExtension: "png"), pdf]
        default:
            return [pdf]
        }
    }
}

public struct DriveItem: Hashable, Codable, Sendable {
    public var accountId: String
    public var fileId: String
    public var name: String
    public var mimeType: String
    public var size: Int64?
    public var md5: String?
    public var modified: Date?
    public var created: Date?
    public var parentId: String?
    public var ownedByMe: Bool
    public var ownerEmail: String?
    public var trashed: Bool
    public var webLink: String?
    public var headRevision: String?
    public var entryTag: String?
    public var transferTag: String?
    public var uploadTag: String?

    public init(accountId: String, fileId: String, name: String, mimeType: String, size: Int64? = nil,
                md5: String? = nil, modified: Date? = nil, created: Date? = nil, parentId: String? = nil,
                ownedByMe: Bool = true, ownerEmail: String? = nil, trashed: Bool = false, webLink: String? = nil,
                headRevision: String? = nil, entryTag: String? = nil, transferTag: String? = nil, uploadTag: String? = nil) {
        self.accountId = accountId; self.fileId = fileId; self.name = name; self.mimeType = mimeType
        self.size = size; self.md5 = md5; self.modified = modified; self.created = created
        self.parentId = parentId; self.ownedByMe = ownedByMe; self.ownerEmail = ownerEmail
        self.trashed = trashed; self.webLink = webLink; self.headRevision = headRevision
        self.entryTag = entryTag; self.transferTag = transferTag; self.uploadTag = uploadTag
    }

    public var isFolder: Bool { mimeType == GoogleMime.folder }
    public var isGoogleNative: Bool { GoogleMime.isGoogleNative(mimeType) }
    public var contentVersion: String {
        md5 ?? headRevision ?? modified.map { String($0.timeIntervalSince1970) } ?? "0"
    }
    public var driveURL: URL? {
        if let webLink, let u = URL(string: webLink) { return u }
        return URL(string: isFolder ? "https://drive.google.com/drive/folders/\(fileId)"
                                    : "https://drive.google.com/file/d/\(fileId)/view")
    }
}

/// An entry in the combined "My Files" folder. Folders exist only in this layout (and as
/// mirror folders inside each Drive that holds one of their files). Files point at one
/// Google account + Drive file ID.
public struct LayoutEntry: Identifiable, Hashable, Codable, Sendable {
    public static let rootParent = "root"

    public var id: String
    public var parentId: String
    public var name: String
    public var isFolder: Bool
    public var accountId: String?
    public var fileId: String?
    public var created: Date
    public var modified: Date
    /// Set when the linked cloud file was trashed or deleted outside the app.
    public var missingReason: String?

    public init(id: String = UUID().uuidString, parentId: String = LayoutEntry.rootParent, name: String,
                isFolder: Bool, accountId: String? = nil, fileId: String? = nil,
                created: Date = Date(), modified: Date = Date(), missingReason: String? = nil) {
        self.id = id; self.parentId = parentId; self.name = name; self.isFolder = isFolder
        self.accountId = accountId; self.fileId = fileId; self.created = created; self.modified = modified
        self.missingReason = missingReason
    }
}

public enum UploadState: String, Codable, Sendable {
    case waiting, uploading, needsSpace, needsReconnect, failed, done, cancelled
    public var isActive: Bool { self == .waiting || self == .uploading }
    public var isUnfinished: Bool { self != .done && self != .cancelled }
}

public struct PendingUpload: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case create, update }
    public enum Target: Hashable, Codable, Sendable {
        /// Saved into My Files: the app chooses the account.
        case myFiles(layoutParentId: String)
        /// Saved into a specific account folder.
        case account(accountId: String, driveParentId: String)
    }

    public var id: String
    public var kind: Kind
    public var target: Target
    public var entryId: String?
    public var accountId: String?
    /// True when the user chose the account (after a "no space" prompt); automatic
    /// placement no longer moves it.
    public var pinnedAccount: Bool = false
    public var fileId: String?
    public var name: String
    public var mimeType: String
    public var size: Int64
    /// For content updates: the size of the version being replaced.
    public var previousSize: Int64 = 0
    public var stagingPath: String
    public var localMD5: String?
    public var sessionURL: String?
    public var state: UploadState
    public var promisedBytes: Int64
    public var shortfall: Int64
    public var lastError: String?
    public var created: Date
    public var updated: Date

    public init(id: String = UUID().uuidString, kind: Kind, target: Target, entryId: String? = nil,
                accountId: String? = nil, fileId: String? = nil, name: String, mimeType: String,
                size: Int64, stagingPath: String, localMD5: String? = nil) {
        self.id = id; self.kind = kind; self.target = target; self.entryId = entryId
        self.accountId = accountId; self.fileId = fileId; self.name = name; self.mimeType = mimeType
        self.size = size; self.stagingPath = stagingPath; self.localMD5 = localMD5
        self.sessionURL = nil; self.state = .waiting; self.promisedBytes = 0; self.shortfall = 0
        self.lastError = nil; self.created = Date(); self.updated = Date()
    }

    public var stagingURL: URL { URL(fileURLWithPath: stagingPath) }
}

public enum TransferMethod: String, Codable, Sendable { case ownership, copy }

public enum TransferState: String, Codable, Sendable {
    case awaitingConfirmation, queued, running, verified, originalTrashed, done, needsReview, failed, cancelled
    public var isFinished: Bool { [.originalTrashed, .done, .cancelled].contains(self) }
    public var isUnfinished: Bool { !isFinished && self != .awaitingConfirmation }
}

public enum TransferStep: String, Codable, Sendable {
    case start, shared, ownershipRequested, ownershipAccepted, copied, placed, verified, trashed
}

public struct TransferJob: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var parentJobId: String?
    public var sourceAccountId: String
    public var sourceFileId: String
    public var destAccountId: String
    public var destFolderId: String?
    public var entryId: String?
    public var name: String
    public var size: Int64?
    public var isFolder: Bool
    public var mimeType: String
    public var method: TransferMethod
    public var state: TransferState
    public var step: TransferStep
    public var destFileId: String?
    public var sourceMD5: String?
    public var sourceModified: Date?
    public var sourceHeadRevision: String?
    public var tempPermissionId: String?
    public var message: String?
    public var storageRecovered: Bool
    public var sourceUsageBefore: Int64?
    public var created: Date
    public var updated: Date

    public init(id: String = UUID().uuidString, parentJobId: String? = nil, sourceAccountId: String,
                sourceFileId: String, destAccountId: String, destFolderId: String? = nil, entryId: String? = nil,
                name: String, size: Int64?, isFolder: Bool, mimeType: String, method: TransferMethod,
                state: TransferState = .awaitingConfirmation) {
        self.id = id; self.parentJobId = parentJobId; self.sourceAccountId = sourceAccountId
        self.sourceFileId = sourceFileId; self.destAccountId = destAccountId; self.destFolderId = destFolderId
        self.entryId = entryId; self.name = name; self.size = size; self.isFolder = isFolder
        self.mimeType = mimeType; self.method = method; self.state = state; self.step = .start
        self.storageRecovered = false; self.created = Date(); self.updated = Date()
    }
}

public enum FileCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case folder, document, spreadsheet, presentation, pdf, image, video, audio, archive, googleNative, other
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .folder: return "Folders"
        case .document: return "Documents"
        case .spreadsheet: return "Spreadsheets"
        case .presentation: return "Presentations"
        case .pdf: return "PDFs"
        case .image: return "Images"
        case .video: return "Videos"
        case .audio: return "Audio"
        case .archive: return "Archives"
        case .googleNative: return "Google Docs, Sheets & Slides"
        case .other: return "Other"
        }
    }

    public static func of(name: String, mime: String) -> FileCategory {
        if mime == GoogleMime.folder { return .folder }
        if GoogleMime.isGoogleNative(mime) { return .googleNative }
        let ext = (name as NSString).pathExtension.lowercased()
        if mime == "application/pdf" || ext == "pdf" { return .pdf }
        if mime.hasPrefix("image/") { return .image }
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .audio }
        switch ext {
        case "doc", "docx", "pages", "rtf", "txt", "md", "odt": return .document
        case "xls", "xlsx", "numbers", "csv", "ods": return .spreadsheet
        case "ppt", "pptx", "key", "odp": return .presentation
        case "zip", "rar", "7z", "tar", "gz", "dmg": return .archive
        case "mov", "mp4", "m4v", "avi", "mkv": return .video
        case "jpg", "jpeg", "png", "heic", "gif", "tiff": return .image
        case "mp3", "m4a", "wav", "aac", "flac": return .audio
        default: return .other
        }
    }

    /// SQL fragment used by search filters.
    var sqlPredicate: String {
        func ext(_ list: [String]) -> String { list.map { "name_lc LIKE '%.\($0)'" }.joined(separator: " OR ") }
        switch self {
        case .folder: return "mime = '\(GoogleMime.folder)'"
        case .googleNative: return "(mime LIKE 'application/vnd.google-apps.%' AND mime <> '\(GoogleMime.folder)')"
        case .pdf: return "(mime = 'application/pdf' OR name_lc LIKE '%.pdf')"
        case .image: return "(mime LIKE 'image/%')"
        case .video: return "(mime LIKE 'video/%')"
        case .audio: return "(mime LIKE 'audio/%')"
        case .document: return "(\(ext(["doc", "docx", "pages", "rtf", "txt", "md", "odt"])))"
        case .spreadsheet: return "(\(ext(["xls", "xlsx", "numbers", "csv", "ods"])))"
        case .presentation: return "(\(ext(["ppt", "pptx", "key", "odp"])))"
        case .archive: return "(\(ext(["zip", "rar", "7z", "tar", "gz", "dmg"])))"
        case .other: return "1=1"
        }
    }
}
