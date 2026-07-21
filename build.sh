#!/bin/bash
# Build JSONTool.app from a single Swift source file.
#   ./build.sh            compile + bundle + ad-hoc sign into build/
#   ./build.sh --install  additionally copy the .app into /Applications
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/JSONTool.swift"
APP_NAME="JSONTool"
DISPLAY_NAME="JSON Tool"
BUILD_DIR="$SCRIPT_DIR/build"
APP_DIR="$BUILD_DIR/$APP_NAME.app"

echo "Building $DISPLAY_NAME..."

# ── Compile ──────────────────────────────────────────────────
mkdir -p "$BUILD_DIR"
swiftc \
    -O \
    -parse-as-library \
    -framework SwiftUI \
    -framework AppKit \
    -target arm64-apple-macos13.0 \
    -o "$BUILD_DIR/$APP_NAME" \
    "$SRC"

echo "Compiled binary: $BUILD_DIR/$APP_NAME"

# ── Bundle .app ──────────────────────────────────────────────
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BUILD_DIR/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp "$SCRIPT_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"

# App icon (optional — skip gracefully if absent)
if [ -f "$SCRIPT_DIR/Resources/AppIcon.icns" ]; then
    cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

# ── Ad-hoc codesign (required to launch unsigned binaries on macOS) ──
codesign --force --deep --sign - "$APP_DIR"

echo ""
echo "Built: $APP_DIR"
echo ""
echo "To run:"
echo "  open \"$APP_DIR\""

if [ "${1:-}" = "--install" ]; then
    cp -R "$APP_DIR" /Applications/
    echo "Installed: /Applications/$APP_NAME.app"
fi
