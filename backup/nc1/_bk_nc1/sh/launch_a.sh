#!/bin/sh
UIOPEN=/var/jb/usr/bin/uiopen
BID=com.example.iosVoiceCall

echo "--- 拉起 App（首次启动会建数据容器）"
su mobile -c "$UIOPEN -b $BID" 2>&1 | head -3
sleep 8
ps -A -o pid,comm | grep -i Runner | head -3

echo "--- 取最新数据容器"
DATA=$(ls -dt /var/mobile/Containers/Data/Application/*/ | head -1)
echo "DATA=$DATA"

mkdir -p "$DATA/Documents"
echo A > "$DATA/Documents/rb_p2p"
touch "$DATA/Documents/rbp2p.log"
chmod 666 "$DATA/Documents/rbp2p.log"
chown -R mobile:mobile "$DATA/Documents"
echo "--- Documents 内容"
ls -l "$DATA/Documents" | head -10

echo "--- 重启 App 让它读角色"
killall -9 Runner 2>/dev/null
sleep 2
su mobile -c "$UIOPEN -b $BID" 2>&1 | head -3
sleep 10
ps -A -o pid,comm | grep -i Runner | head -3

echo "--- P2P 日志"
cat "$DATA/Documents/rbp2p.log" 2>&1 | head -30
echo "--- 语音日志"
tail -15 "$DATA/Documents/rvc/voice.log" 2>&1
