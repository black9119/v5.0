#!/bin/sh
# XR 上以 root 执行：把 /var/tmp/new.ipa 覆盖安装到现有 App 包位置（复用已注册的 bundle id 与数据容器）
# 用 dev.py sudo 跑本脚本：python dev.py sudo install_xr.sh
set -e

APP=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
IPA=/var/tmp/new.ipa
WORK=/var/tmp/rbnew
PLIST=/var/jb/Library/LaunchDaemons/com.ab.engine.plist
LDID=/var/jb/usr/bin/ldid
UICACHE=/var/jb/usr/bin/uicache

echo "== 1. 停守护"
/var/jb/usr/bin/launchctl bootout system $PLIST 2>/dev/null || echo "（本来就没在跑）"

echo "== 2. 解包"
rm -rf $WORK
mkdir -p $WORK
unzip -o -q $IPA -d $WORK
test -d $WORK/Payload/Runner.app || { echo "!! 包里没有 Payload/Runner.app"; exit 1; }
echo "新包版本:"
ls -l $WORK/Payload/Runner.app/Info.plist

echo "== 3. 重新 ad-hoc 签名（ldid -S）"
find $WORK/Payload/Runner.app -type f \( -name "*.dylib" -o -name "Runner" -o -name "*.framework" \) 2>/dev/null | while read f; do
  case "$f" in *.framework) continue;; esac
  $LDID -S "$f" 2>/dev/null && echo "   signed $f" || true
done
# Frameworks 下的真实二进制（*.framework/<名字>）
for fw in $WORK/Payload/Runner.app/Frameworks/*.framework; do
  [ -d "$fw" ] || continue
  base=$(basename "$fw" .framework)
  if [ -f "$fw/$base" ]; then $LDID -S "$fw/$base" 2>/dev/null && echo "   signed $base"; fi
done

echo "== 4. 备份旧包并换上"
rm -rf $APP.bak
mv $APP $APP.bak
cp -R $WORK/Payload/Runner.app $APP
chown -R mobile:mobile $APP

echo "== 5. 确认版本号"
/usr/bin/defaults read $APP/Info CFBundleShortVersionString 2>/dev/null || echo "（defaults 读不到，看日志里的构建标记）"
/usr/bin/defaults read $APP/Info CFBundleVersion 2>/dev/null || true

echo "== 6. 刷新图标缓存"
$UICACHE -p $APP 2>&1 || echo "!! uicache 失败"

echo "== 7. 起守护（后台保活）"
/var/jb/usr/bin/launchctl bootstrap system $PLIST
sleep 1
/var/jb/usr/bin/launchctl print system/com.ab.engine 2>&1 | head -6

echo "== 完成"
