#!/bin/zsh
# Build Ledge and install it to ~/Applications/Ledge.app
set -e
cd "$(dirname "$0")"

swift build -c release

APP="$HOME/Applications/Ledge.app"
mkdir -p "$HOME/Applications"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp .build/release/Ledge "$APP/Contents/MacOS/Ledge"
[ -f Ledge.icns ] && cp Ledge.icns "$APP/Contents/Resources/Ledge.icns"
# Identify the app by name rather than by this exact build, so macOS keeps its
# Music/Spotify permission across updates instead of asking again every time.
codesign --force --sign - -r='designated => identifier "com.domhart.ledge"' "$APP"
echo "Built and installed: $APP"
