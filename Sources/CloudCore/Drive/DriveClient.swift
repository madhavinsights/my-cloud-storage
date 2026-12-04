import Foundation

/// Supplies a valid access token for one account, refreshing when needed.
public protocol AccessTokenSource: Sendable {
    func accessToken(forceRefresh: Bool) async throws -> String
}

/// Google Drive REST v3 over HTTPS. Retries transient failures (rate limits, 5xx, brief
/// network loss) with exponential backoff, and maps errors to `CoreError`.
public final class DriveClient: DriveAPI, @unchecked Sendable {
    public static let fileFields = "id,name,mimeType,size,md5Checksum,modifiedTime,createdTime,parents,ownedByMe,owners(emailAddress,permissionId),webViewLink,headRevisionId,trashed,appProperties"

    private let accountId: String
    private let tokens: AccessTokenSource
    private let session: URLSession
    private let api = URL(string: "https://www.googleapis.com/drive/v3")!
    private let uploadAPI = URL(string: "https://www.googleapis.com/upload/drive/v3")!

    public init(accountId: String, tokens: AccessTokenSource, session: URLSession = .shared) {
        self.accountId = accountId
        self.tokens = tokens
        self.session = session
    }

    // MARK: Metadata

    public func about() async throws -> DriveAbout {
        try await json(get("about", ["fields": "user(emailAddress,permissionId,displayName),storageQuota"]))
    }

    public func getFile(_ id: String) async throws -> DriveFile {
        try await json(get("files/\(id)", ["fields": Self.fileFields, "supportsAllDrives": "true"]))
    }

    public func listFiles(query: String, pageToken: String?, pageSize: Int) async throws -> DriveFileList {
        var q = ["q": query, "fields": "nextPageToken,files(\(Self.fileFields))", "pageSize": String(pageSize),
                 "spaces": "drive", "corpora": "user"]
        if let pageToken { q["pageToken"] = pageToken }
        return try await json(get("files", q))
    }

    public func startPageToken() async throws -> String {
        struct R: Decodable { var startPageToken: String }
        let r: R = try await json(get("changes/startPageToken", [:]))
        return r.startPageToken
    }

    public func changes(pageToken: String) async throws -> DriveChangeList {
        try await json(get("changes", ["pageToken": pageToken, "pageSize": "1000", "spaces": "drive",
                                       "includeRemoved": "true",
                                       "fields": "nextPageToken,newStartPageToken,changes(fileId,removed,file(\(Self.fileFields)))"]))
    }

    public func createFolder(name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile {
        let body: [String: Any] = ["name": name, "mimeType": GoogleMime.folder, "parents": [parent], "appProperties": appProperties]
        return try await json(request("POST", api.appendingPathComponent("files"), ["fields": Self.fileFields], body: body))
    }

    public func update(_ id: String, name: String?, addParents: [String], removeParents: [String], trashed: Bool?,
                       appProperties: [String: String]?) async throws -> DriveFile {
        var q = ["fields": Self.fileFields]
        if !addParents.isEmpty { q["addParents"] = addParents.joined(separator: ",") }
        if !removeParents.isEmpty { q["removeParents"] = removeParents.joined(separator: ",") }
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let trashed { body["trashed"] = trashed }
        if let appProperties { body["appProperties"] = appProperties }
        return try await json(request("PATCH", api.appendingPathComponent("files/\(id)"), q, body: body))
    }

    public func copy(_ id: String, name: String, parent: String, appProperties: [String: String]) async throws -> DriveFile {
        let body: [String: Any] = ["name": name, "parents": [parent], "appProperties": appProperties]
        return try await json(request("POST", api.appendingPathComponent("files/\(id)/copy"), ["fields": Self.fileFields], body: body))
    }

    // MARK: Content

    public func download(_ id: String, to url: URL, progress: Progress?) async throws {
        let req = try await authorized(URLRequest(url: build(api.appendingPathComponent("files/\(id)"), ["alt": "media"])))
        try await downloadFile(req, to: url, progress: progress)
    }

    public func export(_ id: String, mimeType: String, to url: URL) async throws {
        let req = try await authorized(URLRequest(url: build(api.appendingPathComponent("files/\(id)/export"), ["mimeType": mimeType])))
        try await downloadFile(req, to: url, progress: nil)
    }

    private func downloadFile(_ req: URLRequest, to url: URL, progress: Progress?) async throws {
        var attempt = 0
        while true {
            do {
                let (tmp, response) = try await session.download(for: req)
                let http = response as! HTTPURLResponse
                if http.statusCode == 200 {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.moveItem(at: tmp, to: url)
                    progress?.completedUnitCount = progress?.totalUnitCount ?? 0
                    return
                }
                let data = (try? Data(contentsOf: tmp)) ?? Data()
                try? FileManager.default.removeItem(at: tmp)
                try throwIfNotRetryable(status: http.statusCode, data: data, attempt: attempt)
            } catch let e as URLError {
                try throwIfNotRetryable(urlError: e, attempt: attempt)
            }
            attempt += 1
            try await backoff(attempt)
        }
    }

    // MARK: Resumable uploads

    public func startUpload(existingFileId: String?, name: String?, parent: String?, mimeType: String, size: Int64,
                            appProperties: [String: String]) async throws -> URL {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let parent, existingFileId == nil { body["parents"] = [parent] }
        if !appProperties.isEmpty { body["appProperties"] = appProperties }
        if existingFileId == nil { body["mimeType"] = mimeType }
        let url = existingFileId.map { uploadAPI.appendingPathComponent("files/\($0)") } ?? uploadAPI.appendingPathComponent("files")
        var req = URLRequest(url: build(url, ["uploadType": "resumable", "fields": Self.fileFields]))
        req.httpMethod = existingFileId == nil ? "POST" : "PATCH"
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue(mimeType, forHTTPHeaderField: "X-Upload-Content-Type")
        req.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, http) = try await send(req)
        guard let loc = http.value(forHTTPHeaderField: "Location"), let session = URL(string: loc) else {
            throw CoreError.invalidResponse
        }
        return session
    }

    public func uploadStatus(session sessionURL: URL, size: Int64) async throws -> UploadStatus {
        var req = URLRequest(url: sessionURL)
        req.httpMethod = "PUT"
        req.setValue("bytes */\(size)", forHTTPHeaderField: "Content-Range")
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        return try await sendUpload(req, body: Data())
    }

    public func uploadChunk(session sessionURL: URL, data: Data, offset: Int64, total: Int64) async throws -> UploadStatus {
        var req = URLRequest(url: sessionURL)
        req.httpMethod = "PUT"
        if data.isEmpty {
            req.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
        } else {
            req.setValue("bytes \(offset)-\(offset + Int64(data.count) - 1)/\(total)", forHTTPHeaderField: "Content-Range")
        }
        req.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        return try await sendUpload(req, body: data)
    }

    private func sendUpload(_ req: URLRequest, body: Data) async throws -> UploadStatus {
        let authed = try await authorized(req)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: authed, from: body)
        } catch let e as URLError {
            try throwIfNotRetryable(urlError: e, attempt: 99)
            throw CoreError.offline
        }
        let http = response as! HTTPURLResponse
        switch http.statusCode {
        case 200, 201:
            return .complete(try JSONDecoder().decode(DriveFile.self, from: data))
        case 308:
            // "Range: bytes=0-12345" → next offset 12346. No header → nothing received yet.
            if let range = http.value(forHTTPHeaderField: "Range"), let last = range.split(separator: "-").last,
               let end = Int64(last) {
                return .incomplete(offset: end + 1)
            }
            return .incomplete(offset: 0)
        case 404, 410:
            throw CoreError.notFound  // session expired; caller starts a new one
        default:
            try throwIfNotRetryable(status: http.statusCode, data: data, attempt: 99)
            throw CoreError.http(status: http.statusCode, reason: "upload")
        }
    }

    // MARK: Permissions / ownership transfer

    public func listPermissions(_ fileId: String) async throws -> [DrivePermission] {
        struct R: Decodable { var permissions: [DrivePermission] }
        let r: R = try await json(get("files/\(fileId)/permissions", ["fields": "permissions(id,emailAddress,role,type,pendingOwner)"]))
        return r.permissions
    }

    public func createPermission(fileId: String, email: String, role: String, pendingOwner: Bool) async throws -> DrivePermission {
        var body: [String: Any] = ["type": "user", "role": role, "emailAddress": email]
        if pendingOwner { body["pendingOwner"] = true }
        // Google requires a notification email for ownership requests; plain shares are silent.
        let q = ["sendNotificationEmail": pendingOwner ? "true" : "false", "fields": "id,emailAddress,role,type,pendingOwner"]
        return try await json(request("POST", api.appendingPathComponent("files/\(fileId)/permissions"), q, body: body))
    }

    /// Called with the *recipient's* credentials to accept a pending ownership request.
    public func acceptOwnership(fileId: String, permissionId: String) async throws {
        let _: DrivePermission = try await json(request(
            "PATCH", api.appendingPathComponent("files/\(fileId)/permissions/\(permissionId)"),
            ["transferOwnership": "true", "fields": "id,emailAddress,role,type,pendingOwner"], body: ["role": "owner"]))
    }

    public func deletePermission(fileId: String, permissionId: String) async throws {
        _ = try await send(request("DELETE", api.appendingPathComponent("files/\(fileId)/permissions/\(permissionId)"), [:], body: nil))
    }

    // MARK: Plumbing

    private func build(_ url: URL, _ query: [String: String]) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        // '+' must be encoded in query values (Drive queries may contain it).
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    private func get(_ path: String, _ query: [String: String]) -> URLRequest {
        URLRequest(url: build(api.appendingPathComponent(path), query))
    }

    private func request(_ method: String, _ url: URL, _ query: [String: String], body: [String: Any]?) throws -> URLRequest {
        var req = URLRequest(url: build(url, query))
        req.httpMethod = method
        if let body {
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func authorized(_ req: URLRequest, forceRefresh: Bool = false) async throws -> URLRequest {
        var r = req
        let token = try await tokens.accessToken(forceRefresh: forceRefresh)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }

    private func json<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, _) = try await send(req)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw CoreError.invalidResponse }
    }

    @discardableResult
    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        var refreshed = false
        while true {
            do {
                let (data, response) = try await session.data(for: try await authorized(req, forceRefresh: refreshed && attempt == 0))
                let http = response as! HTTPURLResponse
                if (200..<300).contains(http.statusCode) { return (data, http) }
                if http.statusCode == 401 && !refreshed {
                    refreshed = true
                    _ = try await tokens.accessToken(forceRefresh: true)
                    continue
                }
                try throwIfNotRetryable(status: http.statusCode, data: data, attempt: attempt)
            } catch let e as URLError {
                try throwIfNotRetryable(urlError: e, attempt: attempt)
            }
            attempt += 1
            try await backoff(attempt)
        }
    }

    private static let maxAttempts = 6

    private func throwIfNotRetryable(status: Int, data: Data, attempt: Int) throws {
        let reason = Self.errorReason(data)
        Log.drive.error("Drive HTTP \(status) reason=\(reason, privacy: .public)")
        switch status {
        case 401: throw CoreError.needsReconnect(accountId: accountId)
        case 404: throw CoreError.notFound
        case 403 where reason == "storageQuotaExceeded" || reason == "quotaExceeded":
            throw CoreError.googleQuotaExceeded
        case 403 where reason == "rateLimitExceeded" || reason == "userRateLimitExceeded", 429, 500, 502, 503, 504:
            if attempt >= Self.maxAttempts { throw CoreError.rateLimited }
        default:
            throw CoreError.http(status: status, reason: reason)
        }
    }

    private func throwIfNotRetryable(urlError e: URLError, attempt: Int) throws {
        switch e.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            if attempt >= 2 { throw CoreError.offline }
        case .cancelled:
            throw CancellationError()
        default:
            throw CoreError.http(status: -1, reason: e.localizedDescription)
        }
    }

    private func backoff(_ attempt: Int) async throws {
        let seconds = min(32.0, pow(2.0, Double(attempt))) + Double.random(in: 0...1)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    static func errorReason(_ data: Data) -> String {
        struct E: Decodable {
            struct Inner: Decodable {
                struct Item: Decodable { var reason: String? }
                var errors: [Item]?
                var message: String?
            }
            var error: Inner?
        }
        guard let e = try? JSONDecoder().decode(E.self, from: data) else { return "unknown" }
        return e.error?.errors?.first?.reason ?? e.error?.message ?? "unknown"
    }
}
