#!/bin/bash
# Builds SSMS for Mac and assembles a runnable .app bundle.
# Xcode is not required: SwiftPM produces the binary and we wrap it by hand.
#
# A release build is universal (arm64 + x86_64): the .pkg and .dmg are made from it and
# install on Intel Macs too. That compiles everything twice, so debug builds, and any
# build run with UNIVERSAL=0 (install.sh, the Homebrew formula), target this Mac only.
# SWIFT_BUILD_FLAGS is added to every `swift build`, e.g. --disable-sandbox for Homebrew.
set -euo pipefail

CONFIG="${1:-debug}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/SSMS for Mac.app"
VERSION="1.7.2"
if [ "$CONFIG" = "release" ]; then UNIVERSAL="${UNIVERSAL:-1}"; else UNIVERSAL="${UNIVERSAL:-0}"; fi

cd "$ROOT"
# SWIFT_BUILD_FLAGS is split into words on purpose, so it can carry several flags.
# shellcheck disable=SC2086
if [ "$UNIVERSAL" = "1" ]; then
    # One build per architecture, merged with lipo. Each slice is copied out before the
    # next build: with the Swift Build engine, the default in newer SwiftPM, every
    # architecture's product lands in the same folder and the next build overwrites it.
    mkdir -p "$ROOT/build/slices"
    for ARCH in arm64 x86_64; do
        echo "==> swift build -c $CONFIG --arch $ARCH"
        swift build -c "$CONFIG" --arch "$ARCH" ${SWIFT_BUILD_FLAGS:-}
        SLICE="$(swift build -c "$CONFIG" --arch "$ARCH" ${SWIFT_BUILD_FLAGS:-} --show-bin-path)/ssms-mac"
        [ "$(lipo -archs "$SLICE")" = "$ARCH" ] || {
            echo "expected an $ARCH binary at $SLICE, found: $(lipo -archs "$SLICE")"; exit 1; }
        cp "$SLICE" "$ROOT/build/slices/ssms-mac-$ARCH"
    done
    BIN="$ROOT/build/slices/ssms-mac"
    lipo -create -output "$BIN" "$ROOT/build/slices/ssms-mac-arm64" "$ROOT/build/slices/ssms-mac-x86_64"
else
    echo "==> swift build -c $CONFIG"
    swift build -c "$CONFIG" ${SWIFT_BUILD_FLAGS:-}
    BIN="$ROOT/.build/$CONFIG/ssms-mac"
fi
[ -x "$BIN" ] || { echo "binary not found at $BIN"; exit 1; }

# The icon is generated rather than checked in, so it stays in step with the script.
if [ ! -f "$ROOT/build/AppIcon.icns" ]; then
    echo "==> generating the app icon"
    mkdir -p "$ROOT/build"
    swift "$ROOT/Scripts/make-icon.swift" "$ROOT/build/AppIcon.iconset" >/dev/null
    iconutil -c icns "$ROOT/build/AppIcon.iconset" -o "$ROOT/build/AppIcon.icns"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SSMS for Mac"
cp "$ROOT/build/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>SSMS for Mac</string>
    <key>CFBundleIdentifier</key><string>dev.ssmsmac.app</string>
    <key>CFBundleName</key><string>SSMS for Mac</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleDisplayName</key><string>SSMS for Mac</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>NSHumanReadableCopyright</key><string>Built with TDSKit</string>
    <key>CFBundleDocumentTypes</key>
    <array>
      <dict>
        <key>CFBundleTypeName</key><string>SQL Script</string>
        <key>CFBundleTypeRole</key><string>Editor</string>
        <key>LSHandlerRank</key><string>Default</string>
        <key>LSItemContentTypes</key>
        <array>
          <string>dev.ssmsmac.sql</string>
          <string>public.plain-text</string>
        </array>
      </dict>
    </array>
    <!-- macOS has no type for .sql; without this declaration the extension resolves to
         a dynamic type that does not conform to plain text, and the Open dialog greys
         .sql files out. -->
    <key>UTExportedTypeDeclarations</key>
    <array>
      <dict>
        <key>UTTypeIdentifier</key><string>dev.ssmsmac.sql</string>
        <key>UTTypeDescription</key><string>SQL Script</string>
        <key>UTTypeConformsTo</key>
        <array>
          <string>public.plain-text</string>
          <string>public.source-code</string>
        </array>
        <key>UTTypeTagSpecification</key>
        <dict>
          <key>public.filename-extension</key><array><string>sql</string></array>
          <key>public.mime-type</key><array><string>application/sql</string></array>
        </dict>
      </dict>
    </array>
</dict>
</plist>
PLIST

# Ad-hoc signature so Gatekeeper and the keychain both accept the bundle.
codesign --force --sign - --identifier dev.ssmsmac.app "$APP" >/dev/null 2>&1 || true

echo "==> built: $APP"
