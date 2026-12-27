#!/usr/bin/env bash
# 构建 CallKit 可行性探针（不需要 Theos，也不需要 clang 交叉工具链）
#
# macOS（Xcode 环境，CI 用）：xcrun 拿 iPhoneOS SDK
# Linux（云主机，clang-14 + ld64.lld-14 + /home/user/iossdk 可用时）：走本地 SDK
#
# 一次出两个包：
#   out/rbckprobe_0.2.0_iphoneos-arm.deb     —— rootful（checkra1n/unc0ver，iOS 12 的 6 Plus）
#   out/rbckprobe_0.2.0_iphoneos-arm64.deb   —— rootless（ElleKit /var/jb，Dopamine 3，iOS 15~18.7.1 的 XR）
# deb 用 ar+tar 手工打包，不依赖 dpkg-deb。
set -e
cd "$(dirname "$0")"
ROOT="$(pwd)"
OUT="$ROOT/out"
STAGE="$ROOT/build"
rm -rf "$OUT" "$STAGE"
mkdir -p "$OUT" "$STAGE"

TARGET="arm64-apple-ios12.0"
VER="0.2.0"

if command -v xcrun >/dev/null 2>&1 && xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  CC="$(xcrun --sdk iphoneos --find clang)"
  echo "[probe] 用 Xcode SDK: $SDK"
else
  SDK="${IOSSDK:-/home/user/iossdk/iPhoneOS12.4.sdk}"
  CC="${CC:-/usr/bin/clang-14}"
  echo "[probe] 用本地 SDK: $SDK （CC=$CC）"
fi

# ---------- 1) 编 dylib（两份 install_name 各编一次，避免 dyld 记录错路径） ----------
for layout in rootful rootless; do
  if [ "$layout" = "rootful" ]; then
    INSTALL="/Library/MobileSubstrate/DynamicLibraries/rbckprobe.dylib"
    DFILE="$STAGE/rbckprobe-rootful.dylib"
  else
    INSTALL="/var/jb/Library/MobileSubstrate/DynamicLibraries/rbckprobe.dylib"
    DFILE="$STAGE/rbckprobe-rootless.dylib"
  fi
  "$CC" -target "$TARGET" -isysroot "$SDK" -fobjc-arc -O2 \
    -install_name "$INSTALL" -DRB_ROOTLESS=$([ "$layout" = rootless ] && echo 1 || echo 0) \
    -dynamiclib -o "$DFILE" "$ROOT/rbckprobe.m" \
    -framework Foundation -framework UIKit -framework CallKit -framework AVFoundation \
    -framework Security
  echo "[probe] $layout dylib -> $DFILE"
done

# ---------- 2) 组两个 deb ----------
mkdeb() { # $1=layout  $2=arch  $3=depends  $4=dylib  $5=debname
  local layout="$1" arch="$2" dep="$3" dylib="$4" name="$5"
  local pkg="$STAGE/pkg-$layout"
  local data="$pkg/data"
  rm -rf "$pkg"; mkdir -p "$data/DEBIAN"
  if [ "$layout" = "rootful" ]; then
    local dir="$data/Library/MobileSubstrate/DynamicLibraries"
  else
    local dir="$data/var/jb/Library/MobileSubstrate/DynamicLibraries"
  fi
  mkdir -p "$dir"
  cp "$ROOT/deb/Library/MobileSubstrate/DynamicLibraries/rbckprobe.plist" "$dir/"
  cp "$dylib" "$dir/rbckprobe.dylib"
  chmod 0755 "$dir/rbckprobe.dylib"
  cp "$ROOT/deb/DEBIAN/postinst" "$data/DEBIAN/postinst"
  chmod 0755 "$data/DEBIAN/postinst"

  cat > "$data/DEBIAN/control" <<EOF
Package: com.rbck.probe
Name: RBCKProbe
Version: $VER
Architecture: $arch
Description: CallKit 可行性探针：验证 callservicesd 是否接受电话进程作为 CallKit 客户端，以及真实来电时是否原生下发保持/恢复
Maintainer: rb
Author: rb
Section: Tweaks
Depends: $dep
EOF

  printf '2.0\n' > "$pkg/debian-binary"
  ( cd "$data" && tar -czf "$pkg/control.tar.gz" ./DEBIAN )
  if [ "$layout" = "rootful" ]; then
    ( cd "$data" && tar -czf "$pkg/data.tar.gz" ./Library )
  else
    ( cd "$data" && tar -czf "$pkg/data.tar.gz" ./var )
  fi
  ( cd "$pkg" && ar -rc "$OUT/$name" debian-binary control.tar.gz data.tar.gz )
  echo "[probe] 出包 $OUT/$name"
}

mkdeb rootful  iphoneos-arm  "mobilesubstrate" "$STAGE/rbckprobe-rootful.dylib"  "rbckprobe_${VER}_iphoneos-arm.deb"
mkdeb rootless iphoneos-arm64 "ellekit (>= 1.0) | mobilesubstrate" "$STAGE/rbckprobe-rootless.dylib" "rbckprobe_${VER}_iphoneos-arm64.deb"

echo "[probe] 产物："
ls -l "$OUT/"
for f in "$OUT"/*.deb; do echo "--- $f"; ar t "$f"; done
