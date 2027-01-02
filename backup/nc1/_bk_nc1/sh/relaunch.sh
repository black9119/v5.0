#!/bin/sh
echo "--- 重启 SpringBoard 让图标刷新"
killall -9 SpringBoard
sleep 12
ps -A -o pid,comm | grep -i SpringBoard | head -2
echo "--- 拉起 App"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall"; echo "rc=$?"
sleep 8
echo "--- Runner 进程"
ps -A -o pid,comm | grep -i Runner | head -3
echo "--- 最近 3 个数据容器"
ls -dt /var/mobile/Containers/Data/Application/*/ | head -3
echo "--- 含 iosVoiceCall 的容器 metadata"
grep -l "iosVoiceCall" /var/mobile/Containers/Data/Application/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null | head -3
