#!/bin/bash
# Run the release probe in an ad-hoc signed macOS application bundle.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/SwiftRTLSDRProbe.app"
mkdir -p "$app/Contents/MacOS"
bin="$(swift build -c release --show-bin-path)/rtlsdr-probe"
cp "$bin" "$app/Contents/MacOS/SwiftRTLSDRProbe"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.swiftrtlsdr.Probe</string>
<key>CFBundleName</key><string>SwiftRTLSDRProbe</string>
<key>CFBundleExecutable</key><string>SwiftRTLSDRProbe</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
cat > "$tmp/usb.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.device.usb</key><true/>
</dict></plist>
PLIST
codesign -f -s - --entitlements "$tmp/usb.plist" "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/SwiftRTLSDRProbe" | tee "$tmp/output"
grep -q 'ALL LIVE HARDWARE PHASES COMPLETED' "$tmp/output"
