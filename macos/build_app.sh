#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/build/Beamline.app"
BIN_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"

echo "==> Building Beamline (release, arm64)..."
cd "$SCRIPT_DIR"
swift build -c release

EXEC_PATH="$(swift build -c release --show-bin-path)/Beamline"
if [[ ! -x "$EXEC_PATH" ]]; then
    echo "ERROR: Built executable not found at $EXEC_PATH" >&2
    exit 1
fi

echo "==> Packaging $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$BIN_DIR" "$RES_DIR"
cp "$EXEC_PATH" "$BIN_DIR/Beamline"
chmod +x "$BIN_DIR/Beamline"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Beamline</string>
    <key>CFBundleExecutable</key>
    <string>Beamline</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.beamline.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Beamline</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Beamline uses the local network, Thunderbolt Bridge, and USB Ethernet to discover your Macs and Pixel and transfer files at maximum speed.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_beamline._tcp</string>
    </array>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# Generate a crisp native iconset using swift + AppKit (zero external tools required)
ICONSET="$SCRIPT_DIR/build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
swift - "$ICONSET" << 'SWIFT'
import AppKit
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let inset = s * 0.08
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let bg = NSBezierPath(roundedRect: rect, xRadius: s * 0.22, yRadius: s * 0.22)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.04, green: 0.65, blue: 0.98, alpha: 1.0),
        NSColor(calibratedRed: 0.13, green: 0.30, blue: 0.92, alpha: 1.0)
    ])!
    grad.draw(in: bg, angle: -45)

    // Stylized horizontal speed bolt
    let bolt = NSBezierPath()
    bolt.move(to: NSPoint(x: s * 0.24, y: s * 0.44))
    bolt.line(to: NSPoint(x: s * 0.56, y: s * 0.72))
    bolt.line(to: NSPoint(x: s * 0.52, y: s * 0.53))
    bolt.line(to: NSPoint(x: s * 0.78, y: s * 0.56))
    bolt.line(to: NSPoint(x: s * 0.44, y: s * 0.28))
    bolt.line(to: NSPoint(x: s * 0.49, y: s * 0.47))
    bolt.close()
    NSColor.white.setFill()
    bolt.fill()

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: outDir.appendingPathComponent(name))
}
SWIFT

if command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"
fi
rm -rf "$ICONSET"

echo "==> Ad-hoc code signing..."
codesign --force --deep --sign - "$APP_DIR"
echo "==> Done: $APP_DIR"
