#!/bin/sh
LDID=/var/jb/usr/bin/ldid
echo "=== /var/jb/Applications 是否存在"
ls -ld /var/jb/Applications 2>&1
echo "=== 系统盘是否可写"
touch /var/jb/Applications/.wtest 2>&1 && echo "writable" && rm -f /var/jb/Applications/.wtest

echo "=== 拷到 /var/jb/Applications"
mkdir -p /var/jb/Applications
cp -R /var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app /var/jb/Applications/Runner.app || { echo "cp fail"; exit 1; }
chown -R mobile:mobile /var/jb/Applications/Runner.app
$LDID -S/var/tmp/ent.plist /var/jb/Applications/Runner.app/Runner || echo "sign fail"

echo "=== 注册"
/var/jb/usr/bin/uicache -a 2>&1 | tail -3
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
