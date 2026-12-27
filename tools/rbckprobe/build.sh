#!/usr/bin/env bash
# 构建 CallKit 可行性探针（不需要 Theos，也不需要 clang 交叉工具链）
#
# macOS（Xcode 环境，CI 用）：xcrun 拿 iPhoneOS SDK
# Linux（云主机，clang-14 + ld64.lld-14 + /home/user/iossdk 可用时）：走本地 SDK
#
# 产物：out/rbckprobe_0.1.0_iphoneos-arm.deb（deb 用 ar+tar 手工打包，不依赖 dpkg-deb）
set -e
cd "$(dirname "$0")"
ROOT="$(pwd)"
OUT="$ROOT/out"
STAGE="$ROOT/build"
rm -rf "$OUT" "$STAGE"
mkdir -p "$OUT" "$STAGE"

TARGET="arm64-apple-ios12.0"

if command -v xcrun >/dev/null 2>&1 && xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  CC="$(xcrun --sdk iphoneos --find clang)"
  echo "[probe] 用 Xcode SDK: $SDK"
else
  SDK="${IOSSDK:-/home/user/iossdk/iPhoneOS12.4.sdk}"
  CC="${CC:-/usr/bin/clang-14}"
  echo "[probe] 用本地 SDK: $SDK （CC=$CC）"
fi

"$CC" -target "$TARGET" -isysroot "$SDK" -fobjc-arc -O2 \
  -fapplication-extension \
  -install_name /Library/MobileSubstrate/DynamicLibraries/rbckprobe.dylib \
  -dynamiclib -o "$STAGE/rbckprobe.dylib" "$ROOT/rbckprobe.m" \
  -framework Foundation -framework UIKit -framework CallKit -framework AVFoundation \
  -framework Security

# ---- 组 deb ----
cp "$STAGE/rbckprobe.dylib" "$STAGE/../rbckprobe.dylib" 2>/dev/null || true
cp "$STAGE/rbckprobe.dylib" "$ROOT/deb/Library/MobileSubstrate/DynamicLibraries/"
chmod +x "$ROOT/deb/DEBIAN/postinst"

PKG="$STAGE/pkg"
mkdir -p "$PKG"
printf '2.0\n' > "$PKG/debian-binary"
( cd "$ROOT/deb" && tar -czf "$PKG/control.tar.gz" ./DEBIAN )
( cd "$ROOT/deb" && tar -czf "$PKG/data.tar.gz" ./Library )
# data.tar.gz 里不要带 ./DEBIAN
( cd "$PKG" && ar -q "$OUT/rbckprobe_0.1.0_iphoneos-arm.deb" debian-binary control.tar.gz data.tar.gz )

echo "[probe] dylib 大小："
ls -l "$ROOT/deb/Library/MobileSubstrate/DynamicLibraries/rbckprobe.dylib"
echo "[probe] deb："
ls -l "$OUT/"
ar t "$OUT/rbckprobe_0.1.0_iphoneos-arm.deb"
