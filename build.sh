#!/bin/zsh
# Build WatchReminder.app with swiftc only — no Xcode project required.
set -e
cd "$(dirname "$0")"
ROOT="$(pwd)"
APP="$ROOT/build/WatchReminder.app"

echo "==> clean"
rm -rf "$ROOT/build"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> compile (arm64)"
swiftc \
  -O \
  -whole-module-optimization \
  -target arm64-apple-macos13.0 \
  -framework Cocoa \
  -framework CoreBluetooth \
  -lsqlite3 \
  -o "$APP/Contents/MacOS/WatchReminder" \
  "$ROOT/main.swift"

echo "==> Info.plist"
# A bundle + usage description + signature are mandatory: a bare CLI binary that
# touches CoreBluetooth is killed by macOS before any permission prompt appears.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>WatchReminder</string>
  <key>CFBundleIdentifier</key><string>local.watchreminder.app</string>
  <key>CFBundleName</key><string>WatchReminder</string>
  <key>CFBundleDisplayName</key><string>WatchReminder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Passively listens for Apple Watch BLE advertisements to detect whether the watch is on your wrist. No pairing, no connection.</string>
  <key>NSBluetoothPeripheralUsageDescription</key>
  <string>Passively listens for Apple Watch BLE advertisements.</string>
</dict>
</plist>
PLIST

echo "==> sign (ad-hoc)"
codesign -f -s - --deep "$APP"
plutil -lint "$APP/Contents/Info.plist"

echo ""
echo "built: $APP"