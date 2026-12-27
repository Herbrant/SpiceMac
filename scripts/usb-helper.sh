#!/bin/sh
# Development only: starts the USB helper, which takes devices from macOS and must run as root.
# Usage: scripts/usb-helper.sh start [MetalSpice.app] | stop
#
# It asks for the administrator password. The helper obeys only to the given copy of the application
# (by default the Debug build), so run this again after each build of the application. It is gone
# after a restart of the Mac.
set -eu
cd "$(dirname "$0")/.."
LABEL=io.github.herbrant.MetalSpice.usb
# Only root can write here: nobody else can replace what runs as root.
FOLDER="/Library/Application Support/MetalSpice"

stop() {
    sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
    # It takes a moment, and until then the same name cannot start again.
    for _ in $(seq 20); do
        sudo launchctl print "system/$LABEL" >/dev/null 2>&1 || break
        sleep 0.2
    done
    sudo rm -rf "$FOLDER"
}

case "${1:-}" in
start) ;;
stop) stop; exit 0 ;;
*) sed -n '2,8s/^# \{0,1\}//p' "$0" >&2; exit 64 ;;
esac

app=${2:-build/DerivedData/Build/Products/Debug/MetalSpice.app}
hash=$(codesign -dvvv "$app" 2>&1 | sed -n 's/^CDHash=//p')
[ -n "$hash" ] || { echo "$app is not there, or is not signed: build the application first." >&2; exit 1; }
swift build --package-path Packages/MetalSpiceKit -c release --product USBHelper
helper=$(swift build --package-path Packages/MetalSpiceKit -c release --show-bin-path)/USBHelper

plist=$(mktemp)
trap 'rm -f "$plist"' EXIT
cat > "$plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$FOLDER/USBHelper</string>
		<string>cdhash H"$hash"</string>
	</array>
	<key>MachServices</key>
	<dict>
		<key>$LABEL</key>
		<true/>
	</dict>
</dict>
</plist>
P
plutil -lint -s "$plist"

stop
sudo install -d -o root -g wheel -m 755 "$FOLDER"
sudo install -o root -g wheel -m 755 "$helper" "$FOLDER/USBHelper"
sudo install -o root -g wheel -m 644 "$plist" "$FOLDER/$LABEL.plist"
sudo launchctl bootstrap system "$FOLDER/$LABEL.plist"
echo "The helper is ready for $app"
