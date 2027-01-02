#!/bin/sh
# 就地升级：替换已注册的 Runner.app，不动容器元数据与 LaunchServices 注册
LDID=/var/jb/usr/bin/ldid
ENT=/var/tmp/ent2.plist
DEST=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
UICACHE=/var/jb/usr/bin/uicache

echo "--- 停进程"
killall -9 Runner 2>/dev/null
sleep 2

echo "--- 解包"
cd /var/tmp/x6 || exit 1
rm -rf Payload
/var/jb/usr/bin/unzip -o Runner.ipa >/dev/null || { echo "unzip fail"; exit 1; }
[ -d Payload/Runner.app ] || { echo "no Runner.app"; exit 1; }

echo "--- 替换 bundle"
rm -rf "$DEST"
cp -R Payload/Runner.app "$DEST" || { echo "cp fail"; exit 1; }
chown -R mobile:mobile "$DEST"
chmod +x "$DEST/Runner"

echo "--- 签名"
for f in "$DEST"/Frameworks/*.framework; do
  [ -d "$f" ] || continue
  n=$(basename "$f" .framework)
  if [ -f "$f/$n" ]; then $LDID -S"$ENT" "$f/$n" || echo "sign fail $n"; fi
done
for d in "$DEST"/Frameworks/*.dylib; do
  [ -f "$d" ] && $LDID -S"$ENT" "$d"
done
$LDID -S"$ENT" "$DEST/Runner" || { echo "sign Runner fail"; exit 1; }

echo "--- 校验 entitlements"
$LDID -e "$DEST/Runner" 2>&1 | head -12

echo "--- 注册与拉起"
$UICACHE -p "$DEST" 2>&1 | tail -2
/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &
sleep 8
echo "--- 进程"
ps -A -o pid,comm | grep -i Runner | head -3
echo "--- 崩溃报告（今天）"
ls -t /var/mobile/Library/Logs/CrashReporter/ 2>/dev/null | grep -i Runner | head -3
