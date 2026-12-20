#!/bin/zsh
# Builds Swapdeck.app (切号) on main, or Swapdeck Dev.app (切号 Dev) on any other branch (e.g. dev),
# installing into /Applications without touching the other edition. Pass --dev or --release to override.
# Release builds also write Swapdeck-<version>.zip next to this script, for sharing and for release.command.
set -e
setopt null_glob
cd "${0:A:h}"

BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)
if [[ "$1" == "--dev" ]]; then
  DEV=1
elif [[ "$1" == "--release" ]]; then
  DEV=0
elif [[ "$BRANCH" != "main" ]]; then
  DEV=1
else
  DEV=0
fi

NAME=Swapdeck
if (( DEV )); then
  BUNDLE_NAME="Swapdeck Dev"
  BUNDLE_ID="com.lazymice.swapdeck.dev"
else
  BUNDLE_NAME="Swapdeck"
  BUNDLE_ID="com.lazymice.swapdeck"
fi
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" App/Info.plist)
OUT="${TMPDIR:-/tmp}/swapdeck-build"
APP="$OUT/$BUNDLE_NAME.app"

# Sparkle (auto-update), pinned and checked, kept out of git.
SPARKLE_VERSION=2.10.1
SPARKLE_SHA=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
if [[ ! -d Vendor/Sparkle.framework ]]; then
  mkdir -p Vendor
  curl -sL "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz" -o Vendor/sparkle.tar.xz
  echo "$SPARKLE_SHA  Vendor/sparkle.tar.xz" | shasum -a 256 -c - >/dev/null
  tar -xf Vendor/sparkle.tar.xz -C Vendor Sparkle.framework bin
  rm Vendor/sparkle.tar.xz
fi

# zstd's decoder, for Codex's compressed rollouts (macOS has none of its own), pinned and checked, kept out of git.
ZSTD_VERSION=1.5.7
ZSTD_SHA=eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
if [[ ! -f Vendor/zstd/zstd.h ]]; then
  mkdir -p Vendor/zstd
  curl -sL "https://github.com/facebook/zstd/releases/download/v$ZSTD_VERSION/zstd-$ZSTD_VERSION.tar.gz" -o Vendor/zstd.tar.gz
  echo "$ZSTD_SHA  Vendor/zstd.tar.gz" | shasum -a 256 -c - >/dev/null
  tar -xzf Vendor/zstd.tar.gz -C Vendor/zstd --strip-components 2 "zstd-$ZSTD_VERSION/lib/common" "zstd-$ZSTD_VERSION/lib/decompress" \
    "zstd-$ZSTD_VERSION/lib/zstd.h" "zstd-$ZSTD_VERSION/lib/zstd_errors.h"
  rm Vendor/zstd.tar.gz
fi

rm -rf "$OUT"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
# Universal binary (Apple silicon + Intel), macOS 15+.
for ARCH in arm64 x86_64; do
  ZOBJ="$OUT/zstd-$ARCH"; mkdir -p "$ZOBJ"
  for SRC in Vendor/zstd/common/*.c Vendor/zstd/decompress/*.c; do
    clang -O2 -c -target "$ARCH-apple-macos15.0" -DZSTD_DISABLE_ASM -DZSTD_LEGACY_SUPPORT=0 -IVendor/zstd "$SRC" -o "$ZOBJ/${${SRC:t}%.c}.o"
  done
  swiftc -O -disable-sandbox -module-cache-path "$OUT/ModuleCache-$ARCH" -parse-as-library -target "$ARCH-apple-macos15.0" -swift-version 5 \
    -F Vendor -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -import-objc-header App/Bridging.h -Xcc -IVendor/zstd \
    -module-name Swapdeck App/*.swift "$ZOBJ"/*.o -o "$OUT/$NAME-$ARCH"
done
lipo -create "$OUT/$NAME-arm64" "$OUT/$NAME-x86_64" -output "$APP/Contents/MacOS/$NAME"
cp App/Info.plist "$APP/Contents/Info.plist"
cp -R App/Resources/*.lproj "$APP/Contents/Resources/"
if (( DEV )); then
  /usr/libexec/PlistBuddy \
    -c "Set :CFBundleIdentifier $BUNDLE_ID" \
    -c "Set :CFBundleName \"$BUNDLE_NAME\"" \
    -c "Set :CFBundleDisplayName \"$BUNDLE_NAME\"" \
    -c "Set :SUEnableAutomaticChecks false" \
    -c "Delete :SUFeedURL" \
    -c "Add :SwapdeckDev bool true" \
    "$APP/Contents/Info.plist"
  cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'EOF'
"CFBundleDisplayName" = "切号 Dev";
"CFBundleName" = "切号 Dev";
EOF
  cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" <<'EOF'
"CFBundleDisplayName" = "Swapdeck Dev";
"CFBundleName" = "Swapdeck Dev";
EOF
fi
cp App/Resources/*Template*.png "$APP/Contents/Resources/"  # menu bar logos
cp App/Resources/prices.json "$APP/Contents/Resources/"  # LiteLLM prices until the first download
# Dev edition only: the Ciallo and fingerprint check scripts (copied to the data folder when the 站点 tab opens).
# The Codex context snapshot is only for the server's checks (server/checks); nothing on this Mac reads it.
if (( DEV )); then
  mkdir -p "$APP/Contents/Resources/ciallo"
  cp App/Resources/ciallo/*.py App/Resources/ciallo/*.sh "$APP/Contents/Resources/ciallo/"
fi
ditto --norsrc --noextattr Vendor/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
# The XPC services are only for sandboxed apps.
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$APP/Contents/Frameworks/Sparkle.framework/XPCServices"

ICON_SRC="App/Resources/icon.png"
if (( DEV )); then
  cat > "$OUT/badge.swift" <<'SWIFT'
import AppKit
let args = CommandLine.arguments
guard let src = NSImage(contentsOfFile: args[1]),
      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
src.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
let pill = NSRect(x: 372, y: 146, width: 280, height: 86)
NSColor(srgbRed: 0.94, green: 0.54, blue: 0.14, alpha: 1).setFill()
NSBezierPath(roundedRect: pill, xRadius: 43, yRadius: 43).fill()
let font = NSFont.systemFont(ofSize: 52, weight: .heavy)
let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: NSColor(srgbRed: 0.055, green: 0.059, blue: 0.071, alpha: 1),
    .kern: 3.0
]
let text = NSAttributedString(string: "DEV", attributes: attrs)
let sz = text.size()
text.draw(at: NSPoint(x: pill.midX - sz.width / 2 + 1.5, y: pill.midY - sz.height / 2))
NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: args[2]))
SWIFT
  swiftc -O -disable-sandbox -module-cache-path "$OUT/ModuleCache-arm64" "$OUT/badge.swift" -o "$OUT/badge"
  "$OUT/badge" "$ICON_SRC" "$OUT/icon-dev.png"
  ICON_SRC="$OUT/icon-dev.png"
fi

ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
for SIZE in 16 32 128 256 512; do
  sips -z $SIZE $SIZE "$ICON_SRC" --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
  sips -z $((SIZE*2)) $((SIZE*2)) "$ICON_SRC" --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET" "$OUT"/ModuleCache-* "$OUT"/zstd-* "$OUT/$NAME-arm64" "$OUT/$NAME-x86_64" "$OUT"/badge* "$OUT"/icon-dev.png

xattr -cr "$APP"  # iCloud adds Finder info, which codesign refuses
# Ad-hoc signature, inside out: Sparkle's helpers, the framework, then the app.
FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign --force --sign - "$FW/Autoupdate"
codesign --force --sign - "$FW/Updater.app"
codesign --force --sign - "$APP/Contents/Frameworks/Sparkle.framework"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"

# Asks the app to quit. A confirmation dialog holds the reply back, so this gives up after 5 s instead of AppleScript's 2 min.
quit_app() {
  osascript -e 'on run {i}' -e 'with timeout of 5 seconds' -e 'quit app id i' -e 'end timeout' -e 'end run' "$1" >/dev/null 2>&1 || true
}

# Waits up to 10 s for the app to quit (it may be holding a confirmation dialog open), then kills it.
wait_quit() {
  local i
  for i in {1..33}; do pgrep -f "$1" >/dev/null || return 0; sleep 0.3; done
  pkill -f "$1" 2>/dev/null || true
  for i in {1..10}; do pgrep -f "$1" >/dev/null || return 0; sleep 0.3; done
  pkill -9 -f "$1" 2>/dev/null || true
  sleep 0.3
}

if (( DEV )); then
  quit_app "$BUNDLE_ID"
  wait_quit "/Applications/Swapdeck Dev\\.app/Contents/MacOS/"
  rm -rf "/Applications/$BUNDLE_NAME.app"
  ditto "$APP" "/Applications/$BUNDLE_NAME.app"
  rm -rf "$OUT"
  echo "完成（开发版）：/Applications/$BUNDLE_NAME.app（$VERSION Dev，分支 $BRANCH，与正式版独立共存）"
else
  # Share / release archive (ditto keeps the framework's symlinks).
  rm -f "./$NAME-"*.zip
  ditto -c -k --keepParent --norsrc --noextattr "$APP" "./$NAME-$VERSION.zip"

  # Replace only the production app (and the pre-1.1 切号.app), leaving Swapdeck Dev.app untouched.
  for OLD in com.lazymice.swapdeck com.lazymice.qiehao; do quit_app "$OLD"; done
  wait_quit "/Applications/(Swapdeck|切号)\\.app/Contents/MacOS/(Swapdeck|QieHao)"
  rm -rf "/Applications/$NAME.app" "/Applications/切号.app"
  ditto "$APP" "/Applications/$NAME.app"
  rm -rf "$OUT"
  echo "完成：/Applications/$NAME.app（$VERSION）  分享：$(pwd)/$NAME-$VERSION.zip"
fi
