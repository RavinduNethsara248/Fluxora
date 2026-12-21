#!/bin/bash
# Build Fluxora.app without Xcode (Phase 7/8/9/11/22/23/24, personal use).
#
# Compiles the SwiftPM FluxoraApp executable in release mode and
# assembles a standard .app bundle under dist/, ad-hoc signed.
# Ad-hoc signing is enough to run on this Mac; it is NOT
# notarization and will not pass Gatekeeper cleanly on other
# Macs. See Docs/APP.md.
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Fluxora"
BUNDLE_ID="dev.ravindu.fluxora"
VERSION="1.16.0"
DIST="dist"
APP_DIR="$DIST/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"

echo "Building $APP_NAME (release)..."
swift build -c release --product FluxoraApp

BIN_PATH="$(swift build -c release --product FluxoraApp --show-bin-path)/FluxoraApp"
if [ ! -x "$BIN_PATH" ]; then
    echo "error: built executable not found at $BIN_PATH" >&2
    exit 1
fi

echo "Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BIN_PATH" "$CONTENTS/MacOS/$APP_NAME"
# Phase 25: strip local symbols from the bundled
# copy (smaller app; must run before codesign).
strip -x "$CONTENTS/MacOS/$APP_NAME"

ICON_ENTRY=""
if [ -d "Resources/AppIcon.iconset" ]; then
    # Phase 8: build the .icns from the committed iconset.
    iconutil -c icns "Resources/AppIcon.iconset" \
        -o "$CONTENTS/Resources/AppIcon.icns"
    ICON_ENTRY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
elif [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
    ICON_ENTRY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <!-- Phase 24: fluxora:// scheme for the browser
         extension. Registration lives in the bundle;
         LaunchServices picks it up when the app is
         installed/run. The app validates every link
         (FluxoraBridge) and always shows a confirmation
         sheet. See Docs/EXTENSION.md. -->
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>fluxora</string>
            </array>
            <key>LSHandlerRank</key>
            <string>Owner</string>
        </dict>
    </array>
$ICON_ENTRY
</dict>
</plist>
PLIST

echo "Ad-hoc signing (hardened runtime)..."
# Phase 23: --options runtime opts the ad-hoc build
# into the hardened runtime (library validation, no
# unsigned executable memory, etc.). Still ad-hoc:
# NOT Developer ID, NOT notarization, Gatekeeper
# still warns on other Macs. Fluxora spawns external
# tools (yt-dlp/ffmpeg/aria2c) as separate processes,
# which hardened runtime does not block; if a future
# feature needs an entitlement exception (e.g. JIT),
# that must be added deliberately, not by dropping
# this flag silently.
codesign --force --deep --options runtime --sign - "$APP_DIR"

# Phase 22: verify the signature we just made; a bundle
# that fails strict verification must fail the build,
# not ship silently broken (set -e makes this fatal).
echo "Verifying signature..."
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo ""
echo "Built $APP_DIR"
echo "Run it with:  open $APP_DIR"
echo "Keep it with: cp -R $APP_DIR /Applications/"
echo "Scheme test: open 'fluxora://add?url=https%3A%2F%2Fexample.com%2Ffile.zip'"
echo "If macOS blocks the first launch: right-click the app"
echo "in Finder and choose Open (personal-use ad-hoc build)."
