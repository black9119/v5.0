#!/bin/sh
echo "1 找数据容器"
DATA=""
for d in /var/mobile/Containers/Data/Application/*/; do
  m="$d.com.apple.mobile_container_manager.metadata.plist"
  [ -f "$m" ] || continue
  if grep -qa "iosVoiceCall" "$m"; then DATA="$d"; fi
done
echo "DATA=$DATA"
echo "2 Documents"
ls -l "$DATA/Documents" 2>&1 | head -20
echo "3 P2P 日志"
tail -20 "$DATA/Documents/rbp2p.log" 2>&1
echo "4 语音日志"
tail -20 "$DATA/Documents/rvc/voice.log" 2>&1
echo "5 TCC 麦克风行"
echo black963147 | sudo -S sqlite3 /var/mobile/Library/TCC/TCC.db "select service,client,auth_value from access where client like '%iosVoiceCall%';" 2>&1
echo "6 进程"
ps -A -o pid,comm | grep -i "Runner" | head -3
