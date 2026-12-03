#!/bin/zsh
# Install: build, place runtime files, install the app and a login LaunchAgent.
set -e
cd "$(dirname "$0")"
ROOT="$(pwd)"
RUNTIME="$HOME/.watch-reminder"
APP_DEST="/Applications/WatchReminder.app"
LABEL="local.watchreminder"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

./build.sh

echo "==> runtime dir $RUNTIME"
mkdir -p "$RUNTIME"
cp "$ROOT/watchbattery.py" "$RUNTIME/watchbattery.py"
if [ ! -f "$RUNTIME/config.json" ]; then
  cp "$ROOT/config.example.json" "$RUNTIME/config.json"
  echo "    created config.json from example — edit it to set bark_url etc."
fi

echo "==> install app"
rm -rf "$APP_DEST"
cp -R "$ROOT/build/WatchReminder.app" "$APP_DEST"
codesign -f -s - --deep "$APP_DEST"

echo "==> LaunchAgent (launch via LaunchServices so the menu bar item works)"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>-a</string>
        <string>$APP_DEST</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><false/>
    <key>StandardErrorPath</key><string>$RUNTIME/launchd.log</string>
    <key>StandardOutPath</key><string>$RUNTIME/launchd.log</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# stop any running instance so `open` launches the freshly built binary
pkill -x WatchReminder 2>/dev/null || true
sleep 1
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "==> watchdog LaunchAgent (relaunch within 60s if the app dies)"
WD="$HOME/Library/LaunchAgents/$LABEL.watchdog.plist"
cat > "$WD" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL.watchdog</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>-c</string>
        <string>pgrep -x WatchReminder >/dev/null || /usr/bin/open -g -a $APP_DEST</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>60</integer>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL.watchdog" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$WD"

echo ""
echo "installed. Grant the Bluetooth prompt on first run."
echo "config: $RUNTIME/config.json   log: $RUNTIME/daemon.log"