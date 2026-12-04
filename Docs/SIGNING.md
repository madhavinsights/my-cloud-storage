# Signing and entitlements

A File Provider extension only loads when the app and the extension are code-signed with a real team. "Sign to Run Locally" is not enough.

## Team and identifiers

Create `Config/Signing.local.xcconfig` with your two values. Git ignores this file, so your team ID stays out of the repository; it overrides the placeholders in `Config/Signing.xcconfig`:

```
DEVELOPMENT_TEAM = ABCDE12345
MCS_BUNDLE_PREFIX = com.yourname.mycloudstorage
```

The settings:

| Setting | Example | Used for |
|---|---|---|
| `DEVELOPMENT_TEAM` | `ABCDE12345` | Your team ID (Xcode › Settings › Accounts, or developer.apple.com › Membership) |
| `MCS_BUNDLE_PREFIX` | `com.yourname.mycloudstorage` | App bundle ID |
| derived `MCS_EXTENSION_BUNDLE_ID` | `…mycloudstorage.FileProvider` | Extension bundle ID (must start with the app's ID) |
| derived `MCS_APP_GROUP` | `ABCDE12345.com.yourname.mycloudstorage` | Shared container: database and staged uploads |
| derived `MCS_KEYCHAIN_GROUP` | `ABCDE12345.com.yourname.mycloudstorage.tokens` | Google tokens, readable by the app and the extension |

The app group uses the macOS team-prefixed form, which needs no registration in the developer portal for development builds. If you prefer a `group.` identifier, register it in the portal and change `MCS_APP_GROUP`.

A free "Personal Team" can sign for local runs. Some File Provider features and app groups behave more reliably with a paid Apple Developer Program team. Distribution outside your own Mac (Developer ID plus notarization) requires a paid team.

## Entitlements

`App/MyCloudStorage.entitlements`:

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | Required for File Provider host apps |
| `com.apple.security.network.client` | Google Drive API and OAuth token calls |
| `com.apple.security.network.server` | Temporary loopback listener on 127.0.0.1 for the Google sign-in redirect |
| `com.apple.security.files.user-selected.read-write` | Save panels: layout backups, exports, saving local copies before disconnecting |
| `com.apple.security.application-groups` | Shared database and staging folder with the extension |
| `keychain-access-groups` | Shared Google tokens with the extension |

`Extension/FileProvider.entitlements`: app sandbox, network client, the same app group and the same keychain group. The extension does not need the server or user-selected-files entitlements.

## Info.plist keys that must match

- `Extension/Info.plist` › `NSExtension` › `NSExtensionFileProviderDocumentGroup` = the app group.
- `MCSAppGroup` and `MCSKeychainGroup` in both Info.plists, read by `AppConfig` at runtime.
- `NSFileProviderDecorations` identifiers must start with the extension's bundle ID. The code uses `<extension bundle ID>.needsAttention`.

These values come from the xcconfig. Do not hard-code them.

## Hardened runtime and notarization

Hardened runtime is on for both targets. To distribute outside the App Store: Product › Archive › Distribute App › Developer ID, and notarize. The app uses no private APIs and loads no plugins.

## First run checks

- If Finder does not show the location, open System Settings › General › Login Items & Extensions › File Providers and turn on My Cloud Storage.
- `pluginkit -m -p com.apple.fileprovider-nonui` should list the extension's bundle ID.
- If the app says "Finder location unavailable", the most common cause is a signing mismatch between the app and the extension (different teams, or the app group missing from one of them).
