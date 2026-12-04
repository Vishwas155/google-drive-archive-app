#!/bin/bash
# Builds "Cloud Archive.app" into ~/Applications. Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"
SCRIPTS_DIR="$(cd ../bin && pwd -P)"
APP="${1:-$HOME/Applications}/Cloud Archive.app"
BUILD="$(mktemp -d)"; trap 'rm -rf "$BUILD"' EXIT

echo "==> Compiling"
swiftc -O -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -o "$BUILD/CloudArchive" CloudArchive.swift

echo "==> Rendering icon"
swiftc -O -o "$BUILD/make-icon" make-icon.swift
"$BUILD/make-icon" "$BUILD/AppIcon.iconset"
iconutil -c icns "$BUILD/AppIcon.iconset" -o "$BUILD/AppIcon.icns"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/CloudArchive" "$APP/Contents/MacOS/"
cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Cloud Archive</string>
  <key>CFBundleDisplayName</key><string>Cloud Archive</string>
  <key>CFBundleIdentifier</key><string>local.cloud-archive</string>
  <key>CFBundleExecutable</key><string>CloudArchive</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CAScriptsDir</key><string>$SCRIPTS_DIR</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Item to archive</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>None</string>
    <key>LSItemContentTypes</key><array><string>public.item</string><string>public.folder</string></array>
  </dict></array>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1
echo "✔ Built: $APP"
