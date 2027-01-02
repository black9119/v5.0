#!/bin/sh
echo "=== /var/jb/Applications 列表"
ls /var/jb/Applications
echo "=== uicache -l 前 8 条"
/var/jb/usr/bin/uicache -l 2>&1 | head -8
echo "=== 试拉起一个已知越狱 App（Sileo/Zebra）"
for b in org.coolstar.SileoStore com.zebra.Zebra; do
  su mobile -c "/var/jb/usr/bin/uiopen -b $b >/dev/null 2>&1 &"
  sleep 3
  P=$(ps -A -o pid,comm | grep -iE "Sileo|Zebra" | head -1)
  echo "$b -> [$P]"
done
echo "=== sbdidlaunch 我们的包"
/var/jb/usr/bin/sbdidlaunch com.example.iosVoiceCall 2>&1 | head -10
sleep 3
ps -A -o pid,comm | grep -i "Runner$" | head -3
echo "=== 我们包的签名信息（旧 uicache 条目还在不在）"
/var/jb/usr/bin/uicache -l 2>&1 | grep -i iosVoiceCall
