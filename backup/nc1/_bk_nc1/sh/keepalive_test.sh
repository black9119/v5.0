#!/bin/sh
# 模拟"守护被杀掉"：验证 KeepAlive {SuccessfulExit=false} 会不会自动拉起来
PID=$(ps -A -o pid,comm | grep -i "Runner.app/Runner" | head -1 | cut -d' ' -f1)
echo "kill 前 pid=$PID"
kill -9 $PID 2>/dev/null
sleep 40
echo "=== 40 秒后"
ps -A -o pid,user,rss,comm | grep -i Runner
echo "=== launchctl"
/var/jb/usr/bin/launchctl list 2>/dev/null | grep com.ab.engine
echo "=== 启动输出尾部"
tail -4 /var/tmp/ab_engine.out
