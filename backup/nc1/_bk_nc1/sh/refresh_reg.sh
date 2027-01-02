#!/bin/sh
D=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
echo "=== 确认文件就位"
ls -ld "$D" "$D/Runner" 2>&1
echo "=== 全量重建注册表"
/var/jb/usr/bin/uicache -a 2>&1 | tail -3
echo "=== 列出我们的包"
/var/jb/usr/bin/uicache -l 2>&1 | grep -i iosVoiceCall
echo "=== 重启 SpringBoard"
killall -9 SpringBoard
sleep 15
echo "=== 拉起并轮询"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &"
i=0
while [ $i -lt 20 ]; do
  P=$(ps -A -o pid,comm | grep -i "Runner$" | head -1)
  [ -n "$P" ] && echo "t=$i -> $P"
  sleep 0.5
  i=$((i+1))
done
echo "=== 最终进程"
ps -A -o pid,comm | grep -i "Runner$" | head -3
