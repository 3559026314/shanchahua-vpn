#!/bin/bash
# 山茶花 VPN 打包脚本（必须在 macOS + Xcode 上跑）
#
#   ./build.sh                不签名构建 -> build/山茶花-unsigned.ipa（再用爱思/Sideloadly 自签）
#   ./build.sh signed TEAMID  带签名构建 -> build/ipa/*.ipa（需付费开发者账号 + 带 Network Extension 的 profile）
set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:-unsigned}
TEAM_ID=${2:-}

command -v xcodebuild >/dev/null || { echo "✗ 没装 Xcode"; exit 1; }
command -v xcodegen  >/dev/null || { echo "✗ 缺 xcodegen：brew install xcodegen"; exit 1; }

echo "==> xcodegen generate"
xcodegen generate

rm -rf build
mkdir -p build

if [ "$MODE" != "signed" ]; then
  echo "==> 不签名构建（不需要任何证书）"
  xcodebuild -project ShanChaHua.xcodeproj -scheme ShanChaHua \
    -configuration Release -sdk iphoneos -destination "generic/platform=iOS" \
    -derivedDataPath build/dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    build

  APP="build/dd/Build/Products/Release-iphoneos/ShanChaHua.app"
  [ -d "$APP" ] || { echo "✗ 没找到 $APP"; exit 1; }

  echo "==> 打成 ipa"
  rm -rf build/Payload && mkdir -p build/Payload
  cp -R "$APP" build/Payload/
  ditto -c -k --sequesterRsrc --keepParent build/Payload "build/山茶花-unsigned.ipa"
  ls -lh "build/山茶花-unsigned.ipa"
  echo "✅ 产物：build/山茶花-unsigned.ipa（未签名，需用工具自签后安装）"
  exit 0
fi

# ---- 签名模式 ----
[ -n "$TEAM_ID" ] || { echo "✗ 签名模式要传 TEAM_ID：./build.sh signed ABCDE12345"; exit 1; }
sed "s/YOUR_TEAM_ID/$TEAM_ID/g" exportOptions.plist > build/exportOptions.plist

echo "==> archive (Team $TEAM_ID)"
xcodebuild -project ShanChaHua.xcodeproj -scheme ShanChaHua \
  -configuration Release -sdk iphoneos -destination "generic/platform=iOS" \
  -archivePath build/ShanChaHua.xcarchive archive \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM_ID"

echo "==> export ipa"
xcodebuild -exportArchive \
  -archivePath build/ShanChaHua.xcarchive \
  -exportOptionsPlist build/exportOptions.plist \
  -exportPath build/ipa \
  -allowProvisioningUpdates

ls -lh build/ipa
echo "✅ 产物：build/ipa/*.ipa"
