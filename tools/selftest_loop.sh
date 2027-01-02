#!/bin/sh
# XR 上以 root 执行：自环测试。把对端指到自己（127.0.0.1:47820），
# 一次验证：socket 绑定 → hello 心跳 → 分片发送 → 分片重组 → 音频解析 → 抖动缓冲 → 连接状态机。
# 不需要第二台手机，也不需要真 6P 包。
# 用法：python dev.py sudo selftest_loop.sh
PLIST=/var/jb/Library/LaunchDaemons/com.ab.engine.plist
DOC=/var/mobile/Containers/Data/Application/1CC261B7-FD3E-47AA-A889-06B896F8E792/Documents
LCTL=/var/jb/usr/bin/launchctl
LOG=$DOC/rbp2p.log

echo "== 清旧日志"
: > $LOG
chown mobile:mobile $LOG

echo "== 写自环对端（同机 47820）"
echo "127.0.0.1:47820" > $DOC/rb_peer_ip
chown mobile:mobile $DOC/rb_peer_ip

echo "== 重启守护"
$LCTL bootout system $PLIST 2>/dev/null || true
sleep 1
$LCTL bootstrap system $PLIST
sleep 8

echo "== 日志（前 60 行）"
head -60 $LOG

echo "== 日志里的关键行"
grep -E "udp start|bonjour|peer set|CONNECTED|rx audio|jitter|stat |!! " $LOG | head -40

echo "== 收尾：删掉自环对端，恢复常态"
rm -f $DOC/rb_peer_ip
$LCTL bootout system $PLIST 2>/dev/null || true
sleep 1
$LCTL bootstrap system $PLIST
echo "== 完成"
