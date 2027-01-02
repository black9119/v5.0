#!/bin/sh
D=/var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
LDID=/var/jb/usr/bin/ldid

echo "=== 用带 entitlements 的方式重签 Runner"
$LDID -S/var/tmp/ent.plist "$D/Runner" || { echo "sign fail"; exit 1; }
echo "=== 检查"
$LDID -e "$D/Runner" 2>&1 | head -30
echo "=== 拉起并轮询"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &"
i=0
while [ $i -lt 16 ]; do
  P=$(ps -A -o pid,comm | grep -i "Runner$" | head -1)
  [ -n "$P" ] && echo "t=$i -> $P"
  sleep 0.5
  i=$((i+1))
done
echo "=== 最终 Runner 进程"
ps -A -o pid,comm | grep -i "Runner$" | head -3
echo "=== 新崩溃报告"
ls -t /var/mobile/Library/Logs/CrashReporter/ | grep -i Runner | head -3
