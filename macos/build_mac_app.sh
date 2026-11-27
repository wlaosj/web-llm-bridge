#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$PROJECT_DIR/dist"
APP_NAME="Web LLM Bridge"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
BUNDLE_ID="${BUNDLE_ID:-io.github.wlaosj.webllmbridge}"
if [ -z "${SIGN_ID:-}" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(.*\(Apple Development\|Developer ID Application\).*\)"/\1/p' | head -n 1 || true)"
fi

echo "[1/5] 准备目录结构..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "[2/5] 编译原生 Swift 菜单栏应用..."
swiftc -O -parse-as-library \
  -framework AppKit -framework SwiftUI -framework Foundation \
  "$SCRIPT_DIR/main.swift" \
  -o "$APP_BUNDLE/Contents/MacOS/WebLLMBridge"

echo "[3/5] 写入 Info.plist 与打包后端资源..."
cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>WebLLMBridge</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

cp "$PROJECT_DIR/server.py" "$APP_BUNDLE/Contents/Resources/server.py"
cp -R "$PROJECT_DIR/extension" "$APP_BUNDLE/Contents/Resources/extension"
if [ -f "$SCRIPT_DIR/AppIcon.icns" ]; then
  cp "$SCRIPT_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
if [ -f "$SCRIPT_DIR/AppIcon_1024.png" ]; then
  sips -z 64 64 "$SCRIPT_DIR/AppIcon_1024.png" --out "$APP_BUNDLE/Contents/Resources/StatusIcon.png" >/dev/null
fi

if [ -n "${SIGN_ID:-}" ]; then
  echo "[4/5] 使用签名证书 ($SIGN_ID) 签名并校验..."
  codesign --force --options runtime --sign "$SIGN_ID" "$APP_BUNDLE/Contents/MacOS/WebLLMBridge"
  codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_BUNDLE"
  codesign --verify --deep --strict "$APP_BUNDLE"
else
  echo "[4/5] 未检测到本地开发证书，跳过开发者签名（可通过 SIGN_ID=... 指定）..."
fi

echo "[5/5] 安装至 /Applications/${APP_NAME}.app ..."
rm -rf "$INSTALL_PATH"
cp -R "$APP_BUNDLE" "$INSTALL_PATH"
if [ -n "${SIGN_ID:-}" ]; then
  codesign --verify --deep --strict "$INSTALL_PATH"
fi

echo "构建与安装完成: $INSTALL_PATH"
