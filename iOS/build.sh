#!/bin/bash
# Builds the phone app (切号) without Xcode projects, the way build.command builds the Mac app.
#   ./iOS/build.sh          unsigned ipa for sideloading: iOS/build/Swapdeck-Phone.ipa
#   ./iOS/build.sh sim      simulator app, installed and opened on the booted (or first) iPhone simulator
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-device}"
NAME="Swapdeck"
BUNDLE_ID="com.lazymice.swapdeck.phone"
MIN_OS="17.0"
VERSION="1.0"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

if [ "$MODE" = "sim" ]; then
  SDK=iphonesimulator; TARGET="arm64-apple-ios$MIN_OS-simulator"; PLATFORM=iPhoneSimulator
else
  SDK=iphoneos; TARGET="arm64-apple-ios$MIN_OS"; PLATFORM=iPhoneOS
fi
SDK_PATH="$(xcrun --sdk $SDK --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk $SDK --show-sdk-version)"

# Built outside iCloud Drive: its extended attributes break codesign, and it need not sync the build.
OUT="${TMPDIR:-/tmp}/swapdeck-phone-build/$MODE"
APP="$OUT/Payload/$NAME.app"
rm -rf "$OUT"
mkdir -p "$APP" "$OUT/assets"

echo "编译（$SDK $SDK_VERSION）…"
xcrun -sdk $SDK swiftc -O -parse-as-library -swift-version 5 -target "$TARGET" -sdk "$SDK_PATH" \
  -module-cache-path "$OUT/ModuleCache" Sources/*.swift -o "$APP/$NAME"

echo "图标…"
CAT="$OUT/assets/Assets.xcassets"
mkdir -p "$CAT/AppIcon.appiconset"
cp ../App/Resources/icon-source.png "$CAT/AppIcon.appiconset/icon.png"
cat > "$CAT/Contents.json" <<'EOF'
{ "info": { "version": 1, "author": "xcode" } }
EOF
cat > "$CAT/AppIcon.appiconset/Contents.json" <<'EOF'
{ "images": [ { "filename": "icon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024" } ],
  "info": { "version": 1, "author": "xcode" } }
EOF
xcrun actool "$CAT" --compile "$APP" --platform $SDK --minimum-deployment-target "$MIN_OS" \
  --app-icon AppIcon --target-device iphone --output-partial-info-plist "$OUT/assets/partial.plist" >/dev/null

PLIST="$APP/Info.plist"
cp Info.plist "$PLIST"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleExecutable $NAME" \
  -c "Set :CFBundleIdentifier $BUNDLE_ID" \
  -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD" \
  -c "Set :MinimumOSVersion $MIN_OS" \
  -c "Add :CFBundleSupportedPlatforms array" -c "Add :CFBundleSupportedPlatforms:0 string $PLATFORM" \
  -c "Add :DTPlatformName string $SDK" \
  -c "Add :DTSDKName string $SDK$SDK_VERSION" \
  -c "Add :DTPlatformVersion string $SDK_VERSION" \
  -c "Merge $OUT/assets/partial.plist" \
  "$PLIST" >/dev/null
plutil -convert binary1 "$PLIST"
xattr -cr "$APP"
printf 'APPL????' > "$APP/PkgInfo"

if [ "$MODE" = "sim" ]; then
  codesign --force --sign - "$APP" >/dev/null
  DEVICE="$(xcrun simctl list devices booted | grep -m1 -oE '[0-9A-F-]{36}' || true)"
  if [ -z "$DEVICE" ]; then
    DEVICE="$(xcrun simctl list devices available | grep -m1 'iPhone' | grep -oE '[0-9A-F-]{36}')"
    xcrun simctl boot "$DEVICE"
  fi
  xcrun simctl install "$DEVICE" "$APP"
  xcrun simctl launch "$DEVICE" "$BUNDLE_ID" >/dev/null
  echo "完成：已装到模拟器 $DEVICE 并打开"
else
  # Only an ad-hoc signature: Sideloadly / AltStore / 爱思助手 sign it again with the installer's Apple ID.
  codesign --force --sign - "$APP" >/dev/null
  mkdir -p build
  IPA="$(pwd)/build/Swapdeck-Phone.ipa"
  rm -f "$IPA"
  (cd "$OUT" && zip -qry -X "$IPA" Payload)
  echo "完成：$IPA（$VERSION ($BUILD)，未签名）"
fi
