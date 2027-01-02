#!/bin/sh
D=/var/mobile/Containers/Data/Application/1CC261B7-FD3E-47AA-A889-06B896F8E792
echo "1 真正容器内容"
ls -l "$D" | head -8
echo "2 写角色与日志"
mkdir -p "$D/Documents"
echo A > "$D/Documents/rb_p2p"
touch "$D/Documents/rbp2p.log"
chmod 666 "$D/Documents/rbp2p.log"
chown -R mobile:mobile "$D/Documents"
ls -l "$D/Documents"
echo "3 重启 App"
killall -9 Runner 2>/dev/null
sleep 2
/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &
sleep 8
ps -A -o pid,comm | grep -i "Runner$" | head -2
echo "4 P2P 日志"
cat "$D/Documents/rbp2p.log" 2>&1 | tail -12
