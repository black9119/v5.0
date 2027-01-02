#!/bin/sh
# XR 单机验证①：关 Wi-Fi 状态下，纯 VPIO 链路里把会话切到扬声器能不能真生效
# 用的是 App 自己的 ab_mode 开关（ABKeeper 每 0.5s 轮询），不需要第二台手机
APP=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
D=/var/mobile/Containers/Data/Application/1CC261B7-FD3E-47AA-A889-06B896F8E792/Documents
LOG="$D/rvc/voice.log"

killall -9 Runner 2>/dev/null
sleep 2
rm -f "$D/ab_mode"

echo "=== 起无界面形态"
cd "$APP" || exit 1
AB_HEADLESS=1 nohup ./Runner > /var/tmp/hl2.out 2>&1 &
sleep 9
ps -A -o pid,comm | grep -i "\./Runner" | head -2
echo "--- 基线（应为 Receiver）"
tail -4 "$LOG"

echo "=== 写 ab_mode=speaker"
echo speaker > "$D/ab_mode"
chmod 666 "$D/ab_mode"
sleep 5
echo "--- 切扬声器后的日志"
tail -8 "$LOG"

echo "=== 写 ab_mode=receiver"
echo receiver > "$D/ab_mode"
sleep 5
echo "--- 切回听筒后的日志"
tail -6 "$LOG"

echo "=== 复位（删掉 ab_mode，交给后续长跑测试）"
rm -f "$D/ab_mode"
sleep 1
tail -3 "$LOG"
