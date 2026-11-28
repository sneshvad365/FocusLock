#!/bin/zsh
# Builds build/FocusLock.app
set -e
cd "$(dirname "$0")"
APP=build/FocusLock.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 main.swift Recorder.swift -o "$APP/Contents/MacOS/FocusLock" -framework Cocoa
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>FocusLock</string>
  <key>CFBundleIdentifier</key><string>local.focuslock</string>
  <key>CFBundleExecutable</key><string>FocusLock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign "FocusLock Signing" "$APP"
echo "Built $PWD/$APP"
