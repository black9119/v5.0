#!/bin/sh
C=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE
echo "=== 修正属主"
chown -R _installd:_installd "$C" 2>/dev/null
chmod 755 "$C"
chmod 644 "$C/.com.apple.mobile_container_manager.metadata.plist" "$C/BundleMetadata.plist"
ls -la "$C"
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
