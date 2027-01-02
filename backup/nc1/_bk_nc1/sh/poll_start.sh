#!/bin/sh
echo "--- 后台拉起 App 并轮询进程"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &"
i=0
while [ $i -lt 20 ]; do
  P=$(ps -A -o pid,comm | grep -i "Runner$" | head -3)
  if [ -n "$P" ]; then echo "t=$i pid: $P"; fi
  sleep 0.5
  i=$((i+1))
done
echo "--- 结束，当前 Runner 进程"
ps -A -o pid,comm | grep -i "Runner$" | head -3
echo "--- launchctl 里的应用服务"
launchctl list 2>/dev/null | grep -i iosVoiceCall | head -5
