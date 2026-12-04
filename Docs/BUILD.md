# Building My Cloud Storage

## Requirements

- macOS 15 or later.
- **Full Xcode 16 or later.** The Command Line Tools alone cannot build the app: they do not include the SwiftUI macro plugin or the tools that package and sign an app extension.
- An Apple Developer team (see [SIGNING.md](SIGNING.md)). File Provider extensions only load when they are signed.
- A Google Cloud OAuth client (see [GOOGLE_SETUP.md](GOOGLE_SETUP.md)).

## Steps

1. Copy the Google config and fill it in:
   ```bash
   cp Config/Google.example.xcconfig Config/Google.xcconfig
   ```
2. Create `Config/Signing.local.xcconfig` with `DEVELOPMENT_TEAM` and `MCS_BUNDLE_PREFIX` (see [SIGNING.md](SIGNING.md)). Git ignores it.
3. Open the project:
   ```bash
   open MyCloudStorage.xcodeproj
   ```
4. Select the **MyCloudStorage** scheme and **My Mac**, then Product › Run.
5. On first launch the app registers the Finder location. macOS may ask you to allow it in System Settings › General › Login Items & Extensions › File Providers. "My Cloud Storage" then appears under Locations in the Finder sidebar.

Build from Terminal instead:
```bash
xcodebuild -project MyCloudStorage.xcodeproj -scheme MyCloudStorage -configuration Debug build
```

## Make a DMG

After the requirements above are in place (Xcode, your team ID in `Config/Signing.local.xcconfig`, your client ID in `Config/Google.xcconfig`):

```bash
Scripts/make_dmg.sh
```

The script checks each requirement first and says exactly what is missing. It builds a Release archive, verifies the app and Finder extension signatures, and writes `build/MyCloudStorage.dmg` (drag the app to Applications).

- **Free Apple ID (Personal Team):** the DMG runs on this Mac only.
- **Installing a development-signed build:** macOS refuses it from the DMG ("This Mac could not verify the app"), because Gatekeeper only accepts Developer ID apps from a disk image. On the Mac that built it, copy it directly instead:
  ```bash
  ditto build/MyCloudStorage.xcarchive/Products/Applications/MyCloudStorage.app "/Applications/My Cloud Storage.app"
  ```
- **Paid Apple Developer Program with a Developer ID certificate:** the script exports with Developer ID. To notarize so other Macs open it without warnings, save credentials once with `xcrun notarytool store-credentials mcs`, then run `NOTARY_PROFILE=mcs Scripts/make_dmg.sh`.

## Project layout

The project has two targets. Both compile the `Sources/CloudCore` files directly, so there is no framework to embed or sign:

- **MyCloudStorage** (app): CloudCore + `Sources/MyCloudStorageApp`; embeds the extension in `Contents/PlugIns`.
- **MyCloudStorageFileProvider** (app extension): CloudCore + `Sources/FileProviderExtension`.

Both link `libsqlite3.tbd` from the SDK. There are no third-party dependencies.

After adding or removing Swift files, regenerate the project:
```bash
python3 Scripts/generate_xcodeproj.py
```
If you use XcodeGen, `xcodegen` with the included `project.yml` produces an equivalent project.

## Automated tests

The engine tests run with Swift Package Manager against a simulated Google Drive. They need no signing, network or Google account:
```bash
swift test
```
If you only have the Command Line Tools, leave out the SwiftUI app target (it needs Xcode's SwiftUI macro plugin) and add the testing plugin path:
```bash
MCS_SKIP_APP=1 swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```
`swift build` also type-checks the extension and the app as SwiftPM targets. The SwiftPM app product is only a compile check. Run the real app from Xcode, because a File Provider extension must be inside a signed app bundle.

## Debugging the extension

- Logs: Console.app, subsystem `com.mycloudstorage` (categories core, drive, sync, transfer, fileprovider). Logs record events and error codes. They never contain file contents or sign-in tokens.
- Reset the Finder location: in the app, open Backup & Settings › Re-create Finder Location. From Terminal you can also run `fileproviderctl dump` to inspect the domain state.
- The shared database is `~/Library/Group Containers/<app group>/MyCloudStorage.sqlite`. Files waiting to upload are in the `Staging` folder next to it.
