#!/bin/bash
# Builds dist/拉屎检测器.app. SIGN_ID overrides the signing identity ("-" = ad hoc).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
bin=$(swift build -c release --show-bin-path)
app="dist/拉屎检测器.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/PoopDetector" "$bin/poopd" "$bin/poopctl" "$app/Contents/MacOS/"
cp scripts/helper.sh "$app/Contents/Resources/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.poopdetector</string>
<key>CFBundleName</key><string>拉屎检测器</string>
<key>CFBundleDisplayName</key><string>拉屎检测器</string>
<key>CFBundleExecutable</key><string>PoopDetector</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
# A real identity keeps the Full Disk Access grant valid across rebuilds; ad hoc does not.
id=${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')}
id=${id:--}
codesign --force --options runtime --sign "$id" --identifier local.poopdetector.helper "$app/Contents/MacOS/poopd"
codesign --force --options runtime --sign "$id" "$app/Contents/MacOS/poopctl"
codesign --force --options runtime --sign "$id" "$app"
codesign --verify --strict "$app" && echo "OK: $PWD/$app"
