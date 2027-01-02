#!/bin/sh
APP=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
echo "1 注册"
/var/jb/usr/bin/uicache -p "$APP" 2>&1 | tail -2
/var/jb/usr/bin/uicache -l 2>&1 | grep -i iosVoiceCall
echo "2 重启 SpringBoard"
killall -9 SpringBoard
sleep 15
echo "3 拉起"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall" >/dev/null 2>&1 &
i=0
while [ $i -lt 24 ]; do
  P=$(ps -A -o pid,comm | grep -iE "Runner$|Runner\.app" | head -1)
  [ -n "$P" ] && echo "t=$i pid=$P"
  sleep 0.25
  i=$((i+1))
done
echo "4 当前进程"
ps -A -o pid,comm | grep -i "Runner" | head -5
echo "5 崩溃报告"
ls -t /var/mobile/Library/Logs/CrashReporter/ | head -3
