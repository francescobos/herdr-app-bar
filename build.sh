#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="HerdrBar"
INSTALL=false
OPEN_AFTER=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    --open) OPEN_AFTER=true ;;
    -h|--help)
      echo "Usage: ./build.sh [--install] [--open]"
      echo "  --install  Install bundle to ~/Applications/${APP_NAME}.app instead of dist/"
      echo "  --open     Launch the built app after compiling"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [ "$INSTALL" = true ]; then
  APP_BUNDLE="${HOME}/Applications/${APP_NAME}.app"
else
  APP_BUNDLE="${SCRIPT_DIR}/dist/${APP_NAME}.app"
fi

MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
PLIST_PATH="${APP_BUNDLE}/Contents/Info.plist"
BIN_PATH="${MACOS_DIR}/${APP_NAME}"

mkdir -p "$MACOS_DIR"

echo "Building ${APP_NAME}..."
swiftc -O \
  -framework AppKit \
  -framework SwiftUI \
  "$SCRIPT_DIR/main.swift" \
  -o "$BIN_PATH"

chmod +x "$BIN_PATH"

cat > "$PLIST_PATH" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>HerdrBar</string>
    <key>CFBundleIdentifier</key>
    <string>com.francescobos.herdr-app-bar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>HerdrBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Built: $APP_BUNDLE"

if [ "$OPEN_AFTER" = true ]; then
  open "$APP_BUNDLE"
fi
