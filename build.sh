#!/bin/zsh
# 기존 앱은 강제 종료하지 않는다. 실행 중에는 package로 새 버전만 빌드할 수 있다.
set -euo pipefail
cd "$(dirname "$0")"
app='깨어있기.app'
dest="${INSTALL_DIR:-$HOME/Desktop}/$app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
[[ "$version" =~ '^[0-9]+[.][0-9]+[.][0-9]+$' ]] || exit 1
[[ ! -L build ]] || { echo 'build 디렉터리를 확인하세요.' >&2; exit 1; }
mkdir -p build
work=$(mktemp -d "$PWD/build/compile.XXXXXXXX")
bundle="$work/$app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" -module-cache-path "$PWD/build/modules" \
    -o "$work/LidAwake-$arch" Sources/*.swift
done
lipo -create -output "$bundle/Contents/MacOS/LidAwake" "$work/LidAwake-arm64" "$work/LidAwake-x86_64"
cp Info.plist "$bundle/Contents/Info.plist"
cp AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "build/$app" ]]; then
  [[ ! -L "build/$app" && -f "build/$app/Contents/MacOS/LidAwake" ]] || exit 1
  mv "build/$app" "$work/previous.app"
fi
mv "$bundle" "build/$app"
if [[ "${1:-}" == package ]]; then
  archive="LidAwake-$version.zip"
  ditto -c -k --keepParent "build/$app" "$work/$archive"
  mv "$work/$archive" "build/$archive"
  (cd build && shasum -a 256 "$archive" > "$archive.sha256")
  echo "packaged: build/$archive"
  exit 0
fi
if pgrep -x LidAwake >/dev/null; then
  echo "실행 중인 깨어있기를 유지합니다. 작업 후 앱을 종료한 다음 다시 설치하세요. 빌드 결과: $PWD/build/$app" >&2
  exit 2
fi
mkdir -p "$dest:h"
[[ ! -L "$dest" && "$dest" != "$PWD/build/$app" ]] || exit 1
if [[ -e "$dest" ]]; then
  [[ -f "$dest/Contents/MacOS/LidAwake" && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dest/Contents/Info.plist")" == local.lidawake ]] || exit 1
fi
stage=$(mktemp -d "$dest:h/.lidawake-install.XXXXXXXX")
ditto "build/$app" "$stage/$app"
codesign --verify --strict "$stage/$app"
if [[ -e "$dest" ]]; then mv "$dest" "$stage/previous.app"; fi
if ! mv "$stage/$app" "$dest"; then
  if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest"; fi
  exit 1
fi
echo "installed: $dest"
