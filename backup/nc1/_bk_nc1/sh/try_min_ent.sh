#!/bin/sh
C=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE
LDID=/var/jb/usr/bin/ldid

echo "1 删掉 /var/jb 里的重复安装"
rm -rf /var/jb/Applications/Runner.app

echo "2 用最小 entitlements 重签"
$LDID -S/var/tmp/ent2.plist "$C/Runner.app/Runner" || { echo "sign fail"; exit 1; }
$LDID -e "$C/Runner.app/Runner" 2>&1 | head -20

echo "3 重新注册"
/var/jb/usr/bin/uicache -a 2>&1 | tail -2
/var/jb/usr/bin/uicache -l 2>&1 | grep -i iosVoiceCall

echo "4 重启 SpringBoard"
killall -9 SpringBoard
sleep 15

echo "5 拉起并抓 pid"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall" >/dev/null 2>&1 &
i=0
while [ $i -lt 24 ]; do
  P=$(ps -A -o pid,comm | grep -i "Runner$" | head -1)
  [ -n "$P" ] && echo "t=$i pid=$P"
  sleep 0.25
  i=$((i+1))
done

echo "6 最新崩溃报告"
ls -t /var/mobile/Library/Logs/CrashReporter/ | head -4
