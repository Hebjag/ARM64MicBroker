#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="SwiftMacMicBroker"
VERSION="1.0.0"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
INST_DIR="$SCRIPT_DIR/Installer"
PKG_ROOT="$BUILD_DIR/pkg_root"
DMG_STAGE="$BUILD_DIR/dmg_stage"
COMPONENT_PKG="$BUILD_DIR/${APP_NAME}-component.pkg"
OUT_PKG="$BUILD_DIR/${APP_NAME}-${VERSION}-arm64.pkg"
OUT_DMG="$BUILD_DIR/${APP_NAME}-${VERSION}-arm64.dmg"

"$SCRIPT_DIR/build_app.sh"

chmod +x "$INST_DIR/scripts/preinstall" "$INST_DIR/scripts/postinstall"

# 1. Build Apple Silicon .pkg installer
rm -rf "$PKG_ROOT" "$COMPONENT_PKG" "$OUT_PKG"
mkdir -p "$PKG_ROOT"
ditto "$APP_BUNDLE" "$PKG_ROOT/$APP_NAME.app"

pkgbuild \
    --root "$PKG_ROOT" \
    --install-location "/Applications" \
    --identifier "com.dictateit.macmicbroker.pkg" \
    --version "$VERSION" \
    --ownership recommended \
    --scripts "$INST_DIR/scripts" \
    "$COMPONENT_PKG"

productbuild \
    --distribution "$INST_DIR/distribution.xml" \
    --resources "$INST_DIR/resources" \
    --package-path "$BUILD_DIR" \
    "$OUT_PKG"

rm -rf "$PKG_ROOT" "$COMPONENT_PKG"

# 2. Build Apple Silicon .dmg disk image
rm -rf "$DMG_STAGE" "$OUT_DMG"
mkdir -p "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"

if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from \
        --volumeName "Swift Mac Mic Broker" \
        --format UDZO \
        "$DMG_STAGE" \
        "$OUT_DMG"
else
    hdiutil create \
        -volname "Swift Mac Mic Broker" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$OUT_DMG"
fi

rm -rf "$DMG_STAGE"

echo ""
echo "Created Apple Silicon installers:"
echo "  PKG: $OUT_PKG"
echo "  DMG: $OUT_DMG"
