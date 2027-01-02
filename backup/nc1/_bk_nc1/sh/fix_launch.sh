#!/bin/sh
BAD=/var/mobile/Containers/Data/Application/7D9635C3-536B-47A0-B4A2-6FD0BD40A65B/Documents
echo "--- 清掉刚才写错容器的两个文件"
ls -l "$BAD/rb_p2p" "$BAD/rbp2p.log" 2>&1
rm -f "$BAD/rb_p2p" "$BAD/rbp2p.log"
ls "$BAD/rb_p2p" 2>&1

echo "--- 再拉一次 App，看返回码"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall"; echo "rc=$?"
sleep 6
ps -A -o pid,comm | grep -i Runner | head -3

echo "--- 崩溃日志"
ls -t /var/mobile/Library/Logs/CrashReporter/*.ips 2>/dev/null | head -5
ls -t /var/mobile/Library/Logs/CrashReporter/*.plist 2>/dev/null | head -5

echo "--- uicache 注册项"
/var/jb/usr/bin/uicache -l 2>&1 | grep -i iosVoiceCall
