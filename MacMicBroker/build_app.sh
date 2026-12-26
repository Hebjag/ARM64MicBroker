#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="SwiftMacMicBroker"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE="/tmp/swift-macmicbroker-modulecache"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MODULE_CACHE"

SWIFT_FILES=(
    "$SCRIPT_DIR/Sources/Models/AudioModels.swift"
    "$SCRIPT_DIR/Sources/Audio/OggOpus.swift"
    "$SCRIPT_DIR/Sources/Audio/AudioRecorderService.swift"
    "$SCRIPT_DIR/Sources/Hubs/MicHub.swift"
    "$SCRIPT_DIR/Sources/Hubs/StubHubs.swift"
    "$SCRIPT_DIR/Sources/Server/WebSocketConnection.swift"
    "$SCRIPT_DIR/Sources/Server/SignalRServer.swift"
    "$SCRIPT_DIR/Sources/App/AppDelegate.swift"
    "$SCRIPT_DIR/Sources/App/main.swift"
)

ARCH="${ARCH:-arm64}"
echo "Compiling $APP_NAME for ${ARCH}-apple-macosx13.0..."
swiftc \
    -O \
    -target "${ARCH}-apple-macosx13.0" \
    -module-cache-path "$MODULE_CACHE" \
    -Xcc -fmodules-cache-path="$MODULE_CACHE" \
    -framework AppKit \
    -framework AVFoundation \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CryptoKit \
    "${SWIFT_FILES[@]}" \
    -o "$MACOS_DIR/$APP_NAME"

cp "$SCRIPT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

# Ad-hoc sign so macOS retains microphone permission grants cleanly
codesign --force --deep --sign - "$APP_BUNDLE"
touch "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
