#!/bin/sh
# 本地验证：不改界面，先杀掉可见 App，再用 AB_HEADLESS=1 直接跑二进制 12 秒。
# 目的：确认 P2P 模式下 VPIO 能起来、采集回调在跑（有没有对端都能看这一层）
APP=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
D=/var/mobile/Containers/Data/Application/1CC261B7-FD3E-47AA-A889-06B896F8E792/Documents
killall -9 Runner 2>/dev/null
sleep 2
cd "$APP" || exit 1
AB_HEADLESS=1 nohup ./Runner > /var/tmp/hl.out 2>&1 &
sleep 12
echo "=== 进程"
ps -A -o pid,comm | grep -i Runner | head -3
echo "=== voice.log 尾部"
tail -25 "$D/rvc/voice.log"
echo "=== rbp2p.log 尾部"
tail -8 "$D/rbp2p.log"
echo "=== 收掉 headless"
killall -9 Runner 2>/dev/null
sleep 1
ps -A -o pid,comm | grep -i Runner | head -3
