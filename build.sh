#!/bin/sh
# Build Clammr.app. Pass "install" to copy into ~/Applications and launch.
set -e
cd "$(dirname "$0")"

APP=Clammr.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# Universal binary (Apple Silicon + Intel), macOS 13+
BIN=$(mktemp -d)
for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" -import-objc-header CGVirtualDisplay.h \
        App.swift -o "$BIN/Clammr-$arch"
done
lipo -create "$BIN/Clammr-arm64" "$BIN/Clammr-x86_64" -output "$APP/Contents/MacOS/Clammr"
rm -rf "$BIN"

# Icons: render original artwork from make_icon.swift -> .iconset -> .icns
# make_icns <output.icns> [--rescue]
make_icns() {
    local T
    T=$(mktemp -d)
    swift make_icon.swift $2 "$T/icon_1024.png" >/dev/null
    mkdir "$T/icon.iconset"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$T/icon_1024.png" --out "$T/icon.iconset/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        sips -z $d $d "$T/icon_1024.png" --out "$T/icon.iconset/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$T/icon.iconset" -o "$1"
    rm -rf "$T"
}
mkdir -p "$APP/Contents/Resources"
make_icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Clammr</string>
    <key>CFBundleDisplayName</key><string>Clammr</string>
    <key>CFBundleIdentifier</key><string>local.clammr</string>
    <key>CFBundleExecutable</key><string>Clammr</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 Subrahmanya Lingappa · MIT License</string>
    <key>NSAppSleepDisabled</key><true/>
</dict>
</plist>
EOF

# Rescue helper "Clammr Rescue": same binary in its own app bundle with its own bundle ID, name and icon (red rescue
# badge). Separate bundle ID: otherwise a running rescue process makes `open Clammr.app` / Launch at Login a no-op.
# Clammr copies it to ~/Library/Application Support/Clammr/ and runs it from there, so Login Items lists it under its
# own name and icon instead of as a second "Clammr".
HELPER="$APP/Contents/Helpers/Clammr Rescue.app"
mkdir -p "$HELPER/Contents/MacOS" "$HELPER/Contents/Resources"
cp "$APP/Contents/MacOS/Clammr" "$HELPER/Contents/MacOS/ClammrRescue"
make_icns "$HELPER/Contents/Resources/RescueIcon.icns" --rescue
VERSION=$(defaults read "$PWD/$APP/Contents/Info" CFBundleShortVersionString)
cat > "$HELPER/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Clammr Rescue</string>
    <key>CFBundleDisplayName</key><string>Clammr Rescue</string>
    <key>CFBundleIdentifier</key><string>local.clammr.rescue</string>
    <key>CFBundleExecutable</key><string>ClammrRescue</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleIconFile</key><string>RescueIcon</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppSleepDisabled</key><true/>
    <key>NSHumanReadableCopyright</key><string>Emergency restore for Clammr: Control-Option-Command-B</string>
</dict>
</plist>
EOF

# Sign with the local "Clammr Local Signing" certificate when present: a stable identity keeps macOS permissions
# (Screen Recording) across rebuilds. Falls back to ad-hoc signing otherwise. Helper first, then the outer app.
IDENTITY="Clammr Local Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
    SIGN="$IDENTITY"
    echo "signed with \"$IDENTITY\""
else
    SIGN="-"
    echo "signed ad-hoc (no \"$IDENTITY\" certificate in keychain)"
fi
codesign --force --sign "$SIGN" "$HELPER"
codesign --force --sign "$SIGN" "$APP"
echo "built ./$APP"

if [ "$1" = "zip" ]; then
    VER=$(defaults read "$PWD/$APP/Contents/Info" CFBundleShortVersionString)
    ditto -c -k --keepParent "$APP" "Clammr-$VER.zip"
    echo "zipped ./Clammr-$VER.zip"
fi

if [ "$1" = "install" ]; then
    mkdir -p "$HOME/Applications"
    killall Clammr 2>/dev/null || true
    rm -rf "$HOME/Applications/$APP"
    cp -R "$APP" "$HOME/Applications/"
    open "$HOME/Applications/$APP"
    echo "installed + launched ~/Applications/$APP"
fi
