#!/bin/zsh
# Builds PanMule.app (and optional headless tools) with the Xcode toolchain.
#   ./build.sh            → build/PanMule.app
#   ./build.sh tool NAME  → build/NAME from Tools/NAME.swift + core sources
set -euo pipefail
cd "$(dirname "$0")"

DEV=$(xcode-select -p)
TC="$DEV/Toolchains/XcodeDefault.xctoolchain/usr/bin"
SDK="$DEV/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
SWIFTC=("$TC/swiftc" -sdk "$SDK" -swift-version 5 -target arm64-apple-macos14.0 -O -suppress-warnings)
mkdir -p build

if [[ "${1:-}" == "tool" ]]; then
  mkdir -p "build/tool-$2" && cp "Tools/$2.swift" "build/tool-$2/main.swift"
  "${SWIFTC[@]}" Sources/Core/*.swift "build/tool-$2/main.swift" -o "build/$2"
  echo "built build/$2"
  exit 0
fi

APP=build/PanMule.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in arm64 x86_64; do
  "$TC/swiftc" -sdk "$SDK" -swift-version 5 -target $arch-apple-macos14.0 -O -suppress-warnings \
    -parse-as-library Sources/Core/*.swift Sources/App/*.swift -o "build/PanMule-$arch"
done
"$TC/lipo" -create build/PanMule-arm64 build/PanMule-x86_64 -output "$APP/Contents/MacOS/PanMule"
rm build/PanMule-arm64 build/PanMule-x86_64
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
CODESIGN_ALLOCATE="$TC/codesign_allocate" codesign --force --sign - "$APP" >/dev/null
echo "built $APP"
