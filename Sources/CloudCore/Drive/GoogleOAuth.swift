import CryptoKit
import Foundation
import Network

/// Google's OAuth 2.0 flow for installed desktop apps: the system browser opens Google's
/// sign-in page, Google redirects to a one-time listener on 127.0.0.1, and the code is
/// exchanged with PKCE. Credentials never pass through any server other than Google's.
///
/// Scope `drive` is required to manage files that already exist in My Drive
/// (`drive.file` only covers files the app created or the user picked). The app does not
/// request Gmail or Google Photos scopes, so it cannot read mail or photo libraries.
public final class GoogleOAuth: @unchecked Sendable {
    public static let driveScope = "https://www.googleapis.com/auth/drive"
    public static let scopes = ["openid", "email", driveScope]

    public let clientID: String
    private let clientSecret: String?
    private let session: URLSession

    public init(clientID: String, clientSecret: String?, session: URLSession = .shared) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.session = session
    }

    public static func fromBundle() throws -> GoogleOAuth {
        guard let id = AppConfig.googleClientID else {
            throw CoreError.notConfigured("GOOGLE_CLIENT_ID is not set in Config/Google.xcconfig")
        }
        return GoogleOAuth(clientID: id, clientSecret: AppConfig.googleClientSecret)
    }

    /// Runs the full sign-in. `openURL` should open the system browser (NSWorkspace).
    public func authorize(loginHint: String? = nil, openURL: @escaping @Sendable (URL) -> Void) async throws -> TokenSet {
        let verifier = Self.randomURLSafe(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
        let state = Self.randomURLSafe(24)
        let listener = try LoopbackListener()
        let port = try await listener.start()
        let redirect = "http://127.0.0.1:\(port)"

        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            // Always show the account chooser so a second account can be added, and always
            // return a refresh token.
            URLQueryItem(name: "prompt", value: "consent select_account"),
        ]
        if let loginHint { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        c.queryItems = items
        openURL(c.url!)

        let params = try await listener.waitForRedirect(timeout: 300)
        guard params["state"] == state else { throw CoreError.notAllowed("Sign-in response did not match the request.") }
        if let error = params["error"] {
            throw CoreError.notAllowed(error == "access_denied" ? "Sign-in was cancelled." : "Google sign-in failed: \(error)")
        }
        guard let code = params["code"] else { throw CoreError.invalidResponse }

        var form = ["code": code, "client_id": clientID, "redirect_uri": redirect,
                    "grant_type": "authorization_code", "code_verifier": verifier]
        if let clientSecret { form["client_secret"] = clientSecret }
        let tokens = try await tokenRequest(form)
        guard tokens.scope.split(separator: " ").contains(Substring(Self.driveScope)) else {
            throw CoreError.drivePermissionNotGranted
        }
        guard !tokens.refreshToken.isEmpty else { throw CoreError.invalidResponse }
        return tokens
    }

    public func refresh(refreshToken: String) async throws -> TokenSet {
        var form = ["refresh_token": refreshToken, "client_id": clientID, "grant_type": "refresh_token"]
        if let clientSecret { form["client_secret"] = clientSecret }
        return try await tokenRequest(form)
    }

    public func revoke(token: String) async {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formBody(["token": token])
        _ = try? await session.data(for: req)
    }

    private func tokenRequest(_ form: [String: String]) async throws -> TokenSet {
        struct R: Decodable {
            var access_token: String?
            var refresh_token: String?
            var expires_in: Double?
            var scope: String?
            var error: String?
        }
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formBody(form)
        let data: Data
        do { (data, _) = try await session.data(for: req) } catch { throw CoreError.offline }
        guard let r = try? JSONDecoder().decode(R.self, from: data) else { throw CoreError.invalidResponse }
        if r.error == "invalid_grant" { throw CoreError.needsReconnect(accountId: "") }
        guard let access = r.access_token else { throw CoreError.notAllowed("Google token error: \(r.error ?? "unknown")") }
        return TokenSet(refreshToken: r.refresh_token ?? "", accessToken: access,
                        expiresAt: Date().addingTimeInterval(r.expires_in ?? 3600), scope: r.scope ?? "")
    }

    private static func formBody(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").utf8)
    }

    static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return data.base64URLEncoded()
    }
}

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One-shot HTTP listener on 127.0.0.1 that captures Google's redirect.
final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "oauth.loopback")
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var finished = false

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            // State callbacks all run on `queue`, so this flag is only touched serially.
            final class Flag: @unchecked Sendable { var done = false }
            let resumed = Flag()
            listener.stateUpdateHandler = { [weak self] state in
                guard !resumed.done else { return }
                switch state {
                case .ready:
                    resumed.done = true
                    cont.resume(returning: self?.listener.port?.rawValue ?? 0)
                case .failed(let e):
                    resumed.done = true
                    cont.resume(throwing: e)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            listener.start(queue: queue)
        }
    }

    func waitForRedirect(timeout: TimeInterval) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                self.continuation = cont
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.finish(.failure(CoreError.notAllowed("Sign-in timed out.")))
                }
            }
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { return }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = text.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2, let comps = URLComponents(string: String(parts[1])),
                  let items = comps.queryItems, !items.isEmpty else {
                conn.send(content: Self.response("Waiting for Google…"), completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            var params: [String: String] = [:]
            for i in items { params[i.name] = i.value ?? "" }
            let ok = params["code"] != nil
            let html = ok ? "Signed in. You can close this tab and return to My Cloud Storage."
                          : "Sign-in did not finish. Return to My Cloud Storage and try again."
            conn.send(content: Self.response(html), completion: .contentProcessed { _ in conn.cancel() })
            self.finish(.success(params))
        }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        guard !finished, let continuation else { return }
        finished = true
        self.continuation = nil
        listener.cancel()
        continuation.resume(with: result)
    }

    private static func response(_ message: String) -> Data {
        let body = "<html><head><meta charset='utf-8'><title>My Cloud Storage</title></head><body style='font:16px -apple-system;margin:4em'>\(message)</body></html>"
        return Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
    }
}
