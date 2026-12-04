import Foundation
import os

/// Values shared by the companion app and the Finder extension. Signing-specific values
/// (app group, keychain group, Google client) come from each bundle's Info.plist, which
/// Xcode fills in from Config/Signing.xcconfig and Config/Google.xcconfig.
public enum AppConfig {
    public static let maxAccounts = 20
    public static let domainIdentifier = "MyCloudStorage"
    public static let domainDisplayName = "My Cloud Storage"
    public static let myFilesName = "My Files"
    public static let accountsName = "Accounts"
    /// Folder created in each Google Drive that mirrors the My Files layout.
    public static let driveMirrorFolderName = "My Cloud Storage"

    public static var appGroupIdentifier: String {
        info("MCSAppGroup") ?? "group.com.mycloudstorage"
    }

    public static var keychainAccessGroup: String? { info("MCSKeychainGroup") }

    public static var googleClientID: String? { info("GoogleClientID") }
    public static var googleClientSecret: String? { info("GoogleClientSecret") }

    /// Tests and command-line tools can point the shared container somewhere else.
    nonisolated(unsafe) public static var containerOverride: URL?

    public static var containerURL: URL {
        if let o = containerOverride { return o }
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return url
        }
        // Fallback for unsigned command-line runs.
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyCloudStorage", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    public static var databaseURL: URL { containerURL.appendingPathComponent("MyCloudStorage.sqlite") }

    /// Local copies of files waiting to upload. Kept until Google confirms receipt.
    public static var stagingDirectory: URL {
        let url = containerURL.appendingPathComponent("Staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func info(_ key: String) -> String? {
        guard let v = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !v.isEmpty, !v.hasPrefix("$(") else { return nil }
        return v
    }
}

/// Logging that never records file contents or credentials. File names and emails are
/// marked private, so they are redacted in logs collected from other machines.
public enum Log {
    public static let core = Logger(subsystem: "com.mycloudstorage", category: "core")
    public static let drive = Logger(subsystem: "com.mycloudstorage", category: "drive")
    public static let sync = Logger(subsystem: "com.mycloudstorage", category: "sync")
    public static let transfer = Logger(subsystem: "com.mycloudstorage", category: "transfer")
    public static let fileProvider = Logger(subsystem: "com.mycloudstorage", category: "fileprovider")
}
