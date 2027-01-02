#!/bin/sh
SRC=/var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app
DSTDIR=/var/containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE
LDID=/var/jb/usr/bin/ldid

echo "=== 真实 Bundle 根目录"
ls /var/containers/Bundle/Application/ | head -10
echo "=== 搬正位置"
mkdir -p "$DSTDIR"
cp -R "$SRC" "$DSTDIR/Runner.app" || { echo "cp fail"; exit 1; }
chown -R mobile:mobile "$DSTDIR"
chmod +x "$DSTDIR/Runner.app/Runner"
$LDID -S/var/tmp/ent.plist "$DSTDIR/Runner.app/Runner" || { echo "sign fail"; exit 1; }
echo "=== 旧位置清掉（避免两个同名包）"
rm -rf /var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE
echo "=== 重新注册"
/var/jb/usr/bin/uicache -p "$DSTDIR/Runner.app" 2>&1 | tail -2
killall -9 SpringBoard
sleep 12
echo "=== 拉起并轮询"
su mobile -c "/var/jb/usr/bin/uiopen -b com.example.iosVoiceCall >/dev/null 2>&1 &"
i=0
while [ $i -lt 16 ]; do
  P=$(ps -A -o pid,comm | grep -i "Runner$" | head -1)
  [ -n "$P" ] && echo "t=$i -> $P"
  sleep 0.5
  i=$((i+1))
done
echo "=== 最终进程"
ps -A -o pid,comm | grep -i "Runner$" | head -3
echo "=== 容器内日志"
D=$(ls -dt /var/mobile/Containers/Data/Application/*/ | head -1)
ls -l "$D/Documents" 2>&1 | head -8
