#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="LocalModelManager"
APP_BUNDLE="/Applications/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RES_DIR="${CONTENTS}/Resources"

echo "=== Compiling ${APP_NAME} (native arm64 SwiftUI) ==="
mkdir -p "${ROOT_DIR}/build"
swiftc -O -parse-as-library \
  -framework SwiftUI -framework AppKit \
  "${ROOT_DIR}/Sources/LocalModelManager.swift" \
  -o "${ROOT_DIR}/build/${APP_NAME}"

echo "=== Generating App Icon ==="
ICONSET="${ROOT_DIR}/build/AppIcon.iconset"
rm -rf "${ICONSET}"
mkdir -p "${ICONSET}"

swift -e '
import AppKit
let sizes = [16, 32, 64, 128, 256, 512, 1024]
let outDir = CommandLine.arguments[1]
for s in sizes {
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let inset = CGFloat(s) * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let path = NSBezierPath(roundedRect: bgRect, xRadius: CGFloat(s)*0.22, yRadius: CGFloat(s)*0.22)
    let grad = NSGradient(starting: NSColor(red: 0.10, green: 0.36, blue: 0.92, alpha: 1.0),
                          ending: NSColor(red: 0.38, green: 0.16, blue: 0.85, alpha: 1.0))!
    grad.draw(in: path, angle: -45)

    if let sym = NSImage(systemSymbolName: "cpu.fill", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(s) * 0.44, weight: .semibold)
        let colored = sym.withSymbolConfiguration(cfg)!
        let tinted = NSImage(size: colored.size)
        tinted.lockFocus()
        NSColor.white.set()
        let symRect = NSRect(origin: .zero, size: colored.size)
        colored.draw(in: symRect)
        symRect.fill(using: .sourceAtop)
        tinted.unlockFocus()
        let drawOrigin = NSPoint(x: (CGFloat(s) - colored.size.width)/2, y: (CGFloat(s) - colored.size.height)/2)
        tinted.draw(at: drawOrigin, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
    img.unlockFocus()
    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        if s <= 512 {
            try? png.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(s)x\(s).png"))
        }
        if s >= 32 {
            let half = s / 2
            try? png.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(half)x\(half)@2x.png"))
        }
    }
}
' "${ICONSET}"

iconutil -c icns "${ICONSET}" -o "${ROOT_DIR}/build/AppIcon.icns"

echo "=== Packaging ${APP_BUNDLE} ==="
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RES_DIR}"
cp "${ROOT_DIR}/build/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"
cp "${ROOT_DIR}/build/AppIcon.icns" "${RES_DIR}/AppIcon.icns"

cat > "${CONTENTS}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_HK</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.LocalModelManager</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>本地模型控制台</string>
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
</dict>
</plist>
EOF

codesign --force --deep --sign - "${APP_BUNDLE}"
echo "=== Built & signed: ${APP_BUNDLE} ==="
ls -lh "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
