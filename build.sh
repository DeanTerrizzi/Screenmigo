#!/bin/bash
# Builds Screenmigo.app using the Swift compiler directly — no Xcode required,
# only the Command Line Tools (xcode-select --install).
#
#   ./build.sh            release build → build/Screenmigo.app
#   ./build.sh --debug    debug build
#   ./build.sh --install  release build, then copy to /Applications
#   ./build.sh --run      release build, then launch it
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="release"
INSTALL=0
RUN=0
for arg in "$@"; do
  case "$arg" in
    --debug) CONFIG="debug" ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

ARCH="$(uname -m)"
TARGET="$ARCH-apple-macos12.0"
BUILD_DIR="build"
OBJ_DIR="$BUILD_DIR/obj-$CONFIG"
APP="$BUILD_DIR/Screenmigo.app"
mkdir -p "$OBJ_DIR"

if [[ "$CONFIG" == "release" ]]; then
  SWIFT_FLAGS=(-O -whole-module-optimization)
  CLANG_FLAGS=(-O2)
else
  SWIFT_FLAGS=(-Onone -g -DDEBUG)
  CLANG_FLAGS=(-O0 -g)
fi

SOURCES=()
while IFS= read -r file; do SOURCES+=("$file"); done < <(find Sources/Screenmigo -name '*.swift' | sort)

echo "▸ Compiling Objective-C shims ($CONFIG)"
clang "${CLANG_FLAGS[@]}" -fobjc-arc -fmodules -target "$TARGET" \
  -I Sources/ScreenmigoPrivate/include \
  -c Sources/ScreenmigoPrivate/ScreenmigoPrivate.m -o "$OBJ_DIR/ScreenmigoPrivate.o"

echo "▸ Compiling Swift (${#SOURCES[@]} files)"
# The object goes straight to the linker: with -whole-module-optimization this swiftc would
# otherwise try to read it as Swift source.
swiftc "${SWIFT_FLAGS[@]}" -target "$TARGET" -module-name Screenmigo \
  -I Sources/ScreenmigoPrivate/include \
  "${SOURCES[@]}" -Xlinker "$OBJ_DIR/ScreenmigoPrivate.o" \
  -framework AppKit -framework SwiftUI -framework Network -framework VideoToolbox \
  -framework CoreMedia -framework CoreVideo -framework IOSurface -framework CoreImage \
  -framework ImageIO -framework IOKit -framework SystemConfiguration -framework Security \
  -framework CoreGraphics -framework ApplicationServices \
  -o "$OBJ_DIR/Screenmigo"

echo "▸ Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
cp "$OBJ_DIR/Screenmigo" "$APP/Contents/MacOS/Screenmigo"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [[ -f Resources/AppIcon.icns ]]; then cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
cp -R Web/. "$APP/Contents/Resources/web/"

echo "▸ Signing (ad-hoc)"
codesign --force --sign - "$APP" >/dev/null

echo "✓ Built $APP"

if [[ $INSTALL -eq 1 ]]; then
  echo "▸ Installing to /Applications"
  pkill -x Screenmigo 2>/dev/null || true
  rm -rf /Applications/Screenmigo.app
  cp -R "$APP" /Applications/
  echo "✓ Installed /Applications/Screenmigo.app"
  APP="/Applications/Screenmigo.app"
fi

if [[ $RUN -eq 1 ]]; then
  open "$APP"
fi
