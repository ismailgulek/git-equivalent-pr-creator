#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/.build/universal"
APP="$ROOT/dist/Equivalent PR.app"
DMG="$ROOT/dist/Equivalent PR.dmg"
STAGING="$ROOT/.build/dmg-staging"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p "$BUILD_DIR" "$ROOT/dist"

for ARCH in arm64 x86_64; do
  xcrun swiftc -parse-as-library \
    -module-cache-path "$BUILD_DIR/module-cache-$ARCH" \
    -target "$ARCH-apple-macosx14.0" -sdk "$SDK" \
    -framework SwiftUI -framework AppKit \
    "$ROOT/Sources/EquivalentPR/main.swift" \
    -o "$BUILD_DIR/EquivalentPR-$ARCH"
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "$BUILD_DIR/EquivalentPR-arm64" "$BUILD_DIR/EquivalentPR-x86_64" \
  -output "$APP/Contents/MacOS/EquivalentPR"
cp "$ROOT/Sources/EquivalentPR/Resources/EquivalentPR.icns" "$APP/Contents/Resources/EquivalentPR.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>EquivalentPR</string>
<key>CFBundleIdentifier</key><string>com.codex.equivalentpr</string>
<key>CFBundleName</key><string>Equivalent PR</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>EquivalentPR</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --deep --sign - "$APP"
printf 'Built %s\n' "$APP"

rm -rf "$STAGING"
mkdir -p "$STAGING"
ditto "$APP" "$STAGING/Equivalent PR.app"
ln -s /Applications "$STAGING/Applications"
cat > "$STAGING/Read Me.txt" <<'README'
Equivalent PR

To install, drag Equivalent PR.app onto the Applications folder shortcut in this window. You can also open the app directly from this disk image.

Requires macOS 14 or later. This app is ad-hoc signed for local use, so macOS may ask you to confirm opening it the first time.
README
hdiutil create -volname 'Equivalent PR' -srcfolder "$STAGING" -ov -format UDZO "$DMG"
printf 'Created %s\n' "$DMG"
