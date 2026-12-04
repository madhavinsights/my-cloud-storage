#!/bin/bash
# Builds My Cloud Storage in Release and packages it as build/MyCloudStorage.dmg.
#
#   Scripts/make_dmg.sh
#
# Optional, for a DMG other Macs can open without warnings (paid Apple Developer team):
#   NOTARY_PROFILE=<name> Scripts/make_dmg.sh
# where <name> was saved once with: xcrun notarytool store-credentials <name>
#
# The script checks everything first and stops with a plain explanation if something is missing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BUILD="$ROOT/build"
ARCHIVE="$BUILD/MyCloudStorage.xcarchive"
STAGE="$BUILD/dmg"
DMG="$BUILD/MyCloudStorage.dmg"

fail() { echo; echo "Cannot build the DMG: $1" >&2; exit 1; }

# 1. Full Xcode, not just the Command Line Tools.
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ "$DEV_DIR" != *Xcode*.app* ]]; then
    if ls -d /Applications/Xcode*.app >/dev/null 2>&1; then
        fail "Xcode is installed but not selected. Run:
  sudo xcode-select -s /Applications/Xcode.app
  sudo xcodebuild -license accept
then run this script again."
    fi
    fail "Xcode is not installed (only the Command Line Tools are). Install Xcode from the Mac App Store, open it once, then run this script again."
fi

# 2. Signing team.
# Signing.local.xcconfig (ignored by git) overrides the placeholder in Signing.xcconfig.
TEAM="$(cat Config/Signing.local.xcconfig Config/Signing.xcconfig 2>/dev/null | sed -n 's/^DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' | head -1)"
if [[ -z "$TEAM" || "$TEAM" == "ABCDE12345" ]]; then
    fail "No team ID set. Create Config/Signing.local.xcconfig (see Docs/SIGNING.md).
Open Xcode › Settings › Accounts, add your Apple ID, and copy the Team ID shown there
(or find it in Keychain Access under 'Apple Development: …' › Organizational Unit).
Put DEVELOPMENT_TEAM = <team ID> and MCS_BUNDLE_PREFIX = <e.g. com.yourname.mycloudstorage> in that file."
fi
if ! security find-identity -v -p codesigning | grep -q "$TEAM"; then
    echo "Note: no signing certificate for team $TEAM is in the Keychain yet. Xcode will try to create one (-allowProvisioningUpdates)."
fi

# 3. Google sign-in client.
if [[ ! -f Config/Google.xcconfig ]]; then
    fail "Config/Google.xcconfig is missing. Follow Docs/GOOGLE_SETUP.md, then:
  cp Config/Google.example.xcconfig Config/Google.xcconfig
and paste your client ID into it."
fi
CLIENT_ID="$(sed -n 's/^GOOGLE_CLIENT_ID *= *\([^ ]*\).*/\1/p' Config/Google.xcconfig | head -1)"
if [[ -z "$CLIENT_ID" || "$CLIENT_ID" == 1234567890-* ]]; then
    fail "Config/Google.xcconfig still has the example GOOGLE_CLIENT_ID. Paste your Desktop OAuth client ID (see Docs/GOOGLE_SETUP.md)."
fi

# 4. Generate the project and archive a Release build.
echo "==> Generating Xcode project"
python3 Scripts/generate_xcodeproj.py

rm -rf "$ARCHIVE" "$STAGE" "$DMG"
mkdir -p "$BUILD"

# A free or new team has no registered devices, so Apple refuses to make development
# profiles for a generic archive. A build for this Mac registers it and creates the profiles.
echo "==> Registering this Mac with your team and creating development profiles"
xcodebuild -project MyCloudStorage.xcodeproj -scheme MyCloudStorage -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$BUILD/DerivedData" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration build | tail -5

echo "==> Building Release archive (this takes a few minutes)"
xcodebuild -project MyCloudStorage.xcodeproj -scheme MyCloudStorage -configuration Release \
    -destination "generic/platform=macOS" -archivePath "$ARCHIVE" \
    -allowProvisioningUpdates archive | tail -25

APP_IN_ARCHIVE="$ARCHIVE/Products/Applications/MyCloudStorage.app"
[[ -d "$APP_IN_ARCHIVE" ]] || fail "the archive has no MyCloudStorage.app. Check the xcodebuild output above."

# 5. Export. Developer ID (paid team) gives an app other Macs accept; otherwise use the
#    development-signed app as built, which runs on this Mac (and Macs registered to your team).
mkdir -p "$STAGE"
if security find-identity -v -p codesigning | grep -q "Developer ID Application.*($TEAM)"; then
    echo "==> Exporting with Developer ID"
    cat > "$BUILD/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
</dict></plist>
EOF
    xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$BUILD/export" \
        -exportOptionsPlist "$BUILD/ExportOptions.plist" -allowProvisioningUpdates | tail -10
    ditto "$BUILD/export/MyCloudStorage.app" "$STAGE/My Cloud Storage.app"
    DEV_ID=1
else
    echo "==> No Developer ID certificate: packaging the development-signed app (runs on this Mac)"
    ditto "$APP_IN_ARCHIVE" "$STAGE/My Cloud Storage.app"
    DEV_ID=0
fi

echo "==> Verifying signatures"
codesign --verify --deep --strict "$STAGE/My Cloud Storage.app"
codesign -dv "$STAGE/My Cloud Storage.app/Contents/PlugIns/MyCloudStorageFileProvider.appex" 2>&1 | grep -E "Identifier|TeamIdentifier"

# 6. Make the DMG (drag-to-Applications layout).
echo "==> Creating DMG"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "My Cloud Storage" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

# 7. Optional notarization.
if [[ "$DEV_ID" == 1 && -n "${NOTARY_PROFILE:-}" ]]; then
    echo "==> Notarizing (uploads the DMG to Apple for a malware check)"
    codesign --sign "Developer ID Application" --timestamp "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
fi

echo
echo "Done: $DMG"
if [[ "$DEV_ID" == 0 ]]; then
    echo "This build is signed for development. macOS will refuse to install it from the DMG; install it with:"
    echo "  ditto \"$APP_IN_ARCHIVE\" \"/Applications/My Cloud Storage.app\""
    echo "To share it with other Macs,"
    echo "you need a Developer ID certificate (paid Apple Developer Program) and NOTARY_PROFILE."
fi
