#!/bin/sh
# 升级「无界面引擎」形态的包：停守护 → 就地替换 bundle → 重签 → 装新 plist → 重新 bootstrap
set -e
LDID=/var/jb/usr/bin/ldid
ENT=/var/tmp/ent2.plist
DEST=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
UICACHE=/var/jb/usr/bin/uicache
LC=/var/jb/usr/bin/launchctl

echo "--- 停守护与进程"
$LC bootout system/com.ab.engine 2>/dev/null || true
killall -9 Runner 2>/dev/null || true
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

echo "--- 注册"
$UICACHE -p "$DEST" 2>&1 | tail -2

echo "--- 装新 plist 并启动"
cp /var/tmp/com.ab.engine.plist /var/jb/Library/LaunchDaemons/com.ab.engine.plist
chown root:wheel /var/jb/Library/LaunchDaemons/com.ab.engine.plist
chmod 644 /var/jb/Library/LaunchDaemons/com.ab.engine.plist
$LC bootstrap system /var/jb/Library/LaunchDaemons/com.ab.engine.plist
sleep 10

echo "--- 状态"
$LC print system/com.ab.engine 2>&1 | grep -E "state =|pid =|keepalive" | head -5
ps -A -o pid,user,rss,comm | grep -i Runner | head -3
echo "--- 启动输出尾部"
tail -6 /var/tmp/ab_engine.out
echo "--- 崩溃报告（今天）"
ls -t /var/mobile/Library/Logs/CrashReporter/ 2>/dev/null | grep -i Runner | head -2
