#!/bin/zsh
# 在 Apple 芯片或 Intel 的 Mac 上都能编译，产物是 Intel 版 ScreenStream.app（macOS 11+），整个拷到 iMac 上即可
set -e
cd "$(dirname "$0")"
APP=ScreenStream.app
mkdir -p $APP/Contents/MacOS
xcrun swiftc -O -swift-version 5 -target x86_64-apple-macos11.0 receiver.swift -o $APP/Contents/MacOS/receiver
cat > $APP/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>receiver</string>
<key>CFBundleIdentifier</key><string>local.screenstream.imac</string>
<key>CFBundleName</key><string>ScreenStream</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>11.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSSupportsAutomaticGraphicsSwitching</key><false/>
</dict></plist>
P
codesign -s - -f $APP
echo "完成: $PWD/$APP"
