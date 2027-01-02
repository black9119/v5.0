#!/bin/sh
echo "1 最近三个数据容器与其 Documents"
for d in $(ls -dt /var/mobile/Containers/Data/Application/*/ | head -3); do
  echo "---- $d"
  ls -l "$d/Documents" 2>/dev/null | head -6
  m="$d.com.apple.mobile_container_manager.metadata.plist"
  [ -f "$m" ] && grep -qa "iosVoiceCall" "$m" && echo "    (bundle=iosVoiceCall)"
done

echo "2 全盘找 10 分钟内新建的 Documents"
find /var/mobile/Containers/Data/Application -maxdepth 2 -name Documents -newermt '2027-01-02 09:05' 2>/dev/null | head -10

echo "3 找 rbp2p.log 出现在哪"
find /var/mobile/Containers/Data/Application -maxdepth 3 -name 'rbp2p.log' 2>/dev/null | head -10

echo "4 当前进程"
ps -A -o pid,comm | grep -i "Runner$" | head -2
