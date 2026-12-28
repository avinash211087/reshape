#!/bin/zsh
# Builds Reshape.app (menu bar app + Finder extension), signs it, installs to /Applications.
# Usage: ./build.sh            build + install + enable Finder menu
#        ./build.sh --no-install
set -euo pipefail
cd "${0:A:h}"
BUILD=build
APP=$BUILD/Reshape.app
EXT=$APP/Contents/PlugIns/ReshapeFinder.appex
SDK=$(xcrun --show-sdk-path --sdk macosx)
TARGET=arm64-apple-macos14.0
[[ $(uname -m) == x86_64 ]] && TARGET=x86_64-apple-macos14.0
IDENTITY=${RESHAPE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')}
IDENTITY=${IDENTITY:--}   # fall back to ad-hoc

rm -rf $BUILD && mkdir -p $APP/Contents/{MacOS,Resources} $EXT/Contents/MacOS

# Fresh secret per build so only this build's Finder extension can drive the app.
echo "let reshapeToken = \"$(uuidgen)\"" > $BUILD/Token.swift

echo "• Compiling app"
swiftc -O -target $TARGET -sdk $SDK -module-name Reshape \
  Sources/Shared/*.swift Sources/App/*.swift $BUILD/Token.swift -o $APP/Contents/MacOS/Reshape

echo "• Compiling Finder extension"
swiftc -O -target $TARGET -sdk $SDK -module-name ReshapeFinder -parse-as-library \
  -Xlinker -e -Xlinker _NSExtensionMain \
  Sources/Shared/*.swift Sources/Extension/*.swift $BUILD/Token.swift -o $EXT/Contents/MacOS/ReshapeFinder

cp Resources/App-Info.plist $APP/Contents/Info.plist
cp Resources/Ext-Info.plist $EXT/Contents/Info.plist

echo "• Icon"
swift Tools/make-icon.swift $BUILD/AppIcon.iconset
iconutil -c icns $BUILD/AppIcon.iconset -o $APP/Contents/Resources/AppIcon.icns

echo "• Self-test"
$APP/Contents/MacOS/Reshape --selftest >/dev/null || { echo "Self-test failed; not signing or installing. Run: $APP/Contents/MacOS/Reshape --selftest"; exit 1; }

echo "• Signing with: $IDENTITY"
codesign --force --sign "$IDENTITY" --entitlements Resources/Ext.entitlements $EXT
codesign --force --sign "$IDENTITY" $APP
codesign --verify --deep --strict $APP

[[ ${1:-} == --no-install ]] && { echo "Built $APP"; exit 0; }

echo "• Installing to /Applications"
osascript -e 'quit app "Reshape"' 2>/dev/null || true
pkill -x Reshape 2>/dev/null || true
rm -rf /Applications/Reshape.app
cp -R $APP /Applications/
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Reshape.app
pluginkit -a /Applications/Reshape.app/Contents/PlugIns/ReshapeFinder.appex
pluginkit -e use -i app.reshape.Reshape.FinderExtension
/System/Library/CoreServices/pbs -update   # refresh the Services menu so "Reshape…" shows up
# The old extension process still holds the previous build's secret; Finder relaunches the new one on next right-click.
pkill -f ReshapeFinder.appex 2>/dev/null || true
open /Applications/Reshape.app
echo "Done. Right-click an image or PDF in Finder."
