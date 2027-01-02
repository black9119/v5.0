#!/bin/sh
# rootless（Dopamine）下的守护安装：plist 放 /var/jb/Library/LaunchDaemons，用 jailbreak 的 launchctl
set -e
LC=/var/jb/usr/bin/launchctl
killall -9 Runner 2>/dev/null || true
sleep 2

cp /var/tmp/com.ab.engine.plist /var/jb/Library/LaunchDaemons/com.ab.engine.plist
chown root:wheel /var/jb/Library/LaunchDaemons/com.ab.engine.plist
chmod 644 /var/jb/Library/LaunchDaemons/com.ab.engine.plist

$LC bootout system/com.ab.engine 2>/dev/null || true
$LC bootstrap system /var/jb/Library/LaunchDaemons/com.ab.engine.plist
sleep 8

echo "=== 作业状态"
$LC print system/com.ab.engine 2>&1 | egrep "state =|pid =|path =" | head -6
echo "=== launchctl list"
$LC list 2>/dev/null | grep -i "com.ab" | head -5
echo "=== 进程"
ps -A -o pid,user,comm | grep -i Runner | head -3
echo "=== 启动输出"
tail -14 /var/tmp/ab_engine.out 2>&1
echo "=== voice.log 尾部"
tail -6 /var/mobile/Containers/Data/Application/1CC261B7-FD3E-47AA-A889-06B896F8E792/Documents/rvc/voice.log
