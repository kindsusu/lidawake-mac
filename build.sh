#!/bin/zsh
# 깨어있기(LidAwake) 빌드 → 데스크톱에 설치
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="깨어있기"
BUILD="build/${APP_NAME}.app"
DEST="$HOME/Desktop/${APP_NAME}.app"

rm -rf build
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
  -o "$BUILD/Contents/MacOS/LidAwake" Sources/main.swift

cp Info.plist "$BUILD/Contents/Info.plist"
[[ -f AppIcon.icns ]] && cp AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$BUILD"

# 실행 중이면 끄고 교체 (SIGTERM → 앱이 잠자기 설정을 되돌리고 종료. 3초 안에 안 끝나면 강제 종료)
if pkill -x LidAwake 2>/dev/null; then
  for _ in 1 2 3 4 5 6; do pgrep -x LidAwake >/dev/null || break; sleep 0.5; done
  pkill -9 -x LidAwake 2>/dev/null || true
fi
rm -rf "$DEST"
cp -R "$BUILD" "$DEST"
echo "installed: $DEST"
