#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="build/unhvec.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target $arch-apple-macos14.0 Sources/*.swift -o build/bin-$arch
done
mkdir -p "$APP/Contents/Resources" && cp Resources/unhvec.icns "$APP/Contents/Resources/"
lipo -create build/bin-arm64 build/bin-x86_64 -output "$APP/Contents/MacOS/unhvec"
rm build/bin-*
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>unhvec</string>
<key>CFBundleExecutable</key><string>unhvec</string>
<key>CFBundleIdentifier</key><string>app.local.unhvec</string>
<key>CFBundleIconFile</key><string>unhvec</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
codesign --force --sign - "$APP"
echo built "$APP"
