#!/bin/sh
echo "--- 找 Runner 崩溃报告"
ls -t /var/mobile/Library/Logs/CrashReporter/ 2>/dev/null | head -15
echo "--- 搜 Runner 相关"
for f in $(ls -t /var/mobile/Library/Logs/CrashReporter/* 2>/dev/null | head -20); do
  case "$f" in
    *Runner*) echo "FOUND $f";;
  esac
done
echo "--- 最新一份报告头部"
LATEST=$(ls -t /var/mobile/Library/Logs/CrashReporter/*.ips 2>/dev/null | head -1)
echo "$LATEST"
head -40 "$LATEST" 2>&1

echo "--- 框架签名状态"
D=/var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
ls "$D/Frameworks" | head -20
/var/jb/usr/bin/ldid -h "$D/Frameworks/App.framework/App" 2>&1 | head -3
/var/jb/usr/bin/ldid -h "$D/Frameworks/Flutter.framework/Flutter" 2>&1 | head -3
echo "--- 数据容器里有没有日志"
tail -20 /var/mobile/Containers/Data/Application/F1C6F9F1-AE03-4744-8755-8F749FEA7E23/Documents/*.log 2>&1 | head -40
