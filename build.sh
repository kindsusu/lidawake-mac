#!/bin/zsh
# 깨어있기(LidAwake) 빌드
#   ./build.sh            빌드 후 설치 (기본 위치: 바탕화면)
#   INSTALL_DIR=/Applications ./build.sh   다른 위치에 설치
#   ./build.sh package    배포용 zip만 만들기 (build/LidAwake-<버전>.zip)
# Apple Silicon·Intel 맥 모두에서 도는 universal 앱을 만든다. Command Line Tools만 있으면 된다.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="깨어있기"
BUILD="build/${APP_NAME}.app"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Desktop}"
DEST="${INSTALL_DIR}/${APP_NAME}.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)

rm -rf build
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources" build/obj

for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "${arch}-apple-macos13.0" \
    -o "build/obj/LidAwake-${arch}" Sources/main.swift
done
lipo -create -output "$BUILD/Contents/MacOS/LidAwake" build/obj/LidAwake-arm64 build/obj/LidAwake-x86_64

cp Info.plist "$BUILD/Contents/Info.plist"
[[ -f AppIcon.icns ]] && cp AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$BUILD"

if [[ "${1:-}" == "package" ]]; then
  ZIP="build/LidAwake-${VERSION}.zip"
  ditto -c -k --keepParent "$BUILD" "$ZIP"
  (cd build && shasum -a 256 "LidAwake-${VERSION}.zip" > "LidAwake-${VERSION}.zip.sha256")
  echo "packaged: $ZIP"
  exit 0
fi

# 실행 중이면 끄고 교체 (SIGTERM → 앱이 잠자기 설정을 되돌리고 종료. 3초 안에 안 끝나면 강제 종료)
if pkill -x LidAwake 2>/dev/null; then
  for _ in 1 2 3 4 5 6; do pgrep -x LidAwake >/dev/null || break; sleep 0.5; done
  pkill -9 -x LidAwake 2>/dev/null || true
fi
mkdir -p "$INSTALL_DIR"
rm -rf "$DEST"
cp -R "$BUILD" "$DEST"
echo "installed: $DEST"
