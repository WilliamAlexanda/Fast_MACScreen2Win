#!/bin/sh
# 编译 Mac 发送端（需要 Xcode Command Line Tools: xcode-select --install）
set -e
cd "$(dirname "$0")"
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" -import-objc-header CGVirtualDisplay.h sender.swift -o sender
echo "built ./sender"
