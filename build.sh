#!/bin/zsh
# Builds "Glimmer Launcher.app" into ./build
#   ./build.sh            build only
#   ./build.sh --install  build and copy to /Applications
#   ./build.sh --zip      build and create build/Glimmer-Launcher-macOS.zip for a release
set -euo pipefail
cd "${0:A:h}"
NAME="Glimmer Launcher"
BUILD=build
APP="$BUILD/$NAME.app"
rm -rf $BUILD && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macos14.0 -o "$APP/Contents/MacOS/GlimmerLauncher" Sources/main.swift

# Icon
swift scripts/make_icon.swift $BUILD/icon.png
ICONSET=$BUILD/AppIcon.iconset; mkdir -p $ICONSET
for s in 16 32 128 256 512; do
  sips -z $s $s $BUILD/icon.png --out $ICONSET/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) $BUILD/icon.png --out $ICONSET/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns $ICONSET -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Glimmer Launcher</string>
  <key>CFBundleDisplayName</key><string>Glimmer Launcher</string>
  <key>CFBundleIdentifier</key><string>io.github.farerlander.glimmer-launcher</string>
  <key>CFBundleExecutable</key><string>GlimmerLauncher</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built: $APP"

case "${1:-}" in
  --install)
    rm -rf "/Applications/$NAME.app"
    cp -R "$APP" /Applications/
    echo "Installed: /Applications/$NAME.app" ;;
  --zip)
    (cd $BUILD && ditto -c -k --keepParent "$NAME.app" Glimmer-Launcher-macOS.zip)
    shasum -a 256 $BUILD/Glimmer-Launcher-macOS.zip ;;
esac
