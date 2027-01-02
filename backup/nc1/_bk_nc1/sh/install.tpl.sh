#!/bin/sh
APP=/var/tmp/x5/Payload/Runner.app
DEST=/var/mobile/Containers/Bundle/Application/__UUID__
LDID=/var/jb/usr/bin/ldid
UICACHE=/var/jb/usr/bin/uicache

echo "--- 解包"
rm -rf /var/tmp/x5/Payload
cd /var/tmp/x5 || exit 1
/var/jb/usr/bin/unzip -o Runner.ipa >/dev/null || { echo "unzip fail"; exit 1; }
[ -d "$APP" ] || { echo "no Runner.app"; exit 1; }
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist"
/usr/libexec/PlistBuddy -c 'Print :ABBuild' "$APP/Info.plist"

echo "--- 拷贝到 Bundle 容器"
mkdir -p "$DEST"
cp -R "$APP" "$DEST/Runner.app" || { echo "cp fail"; exit 1; }
chown -R mobile:mobile "$DEST"
chmod +x "$DEST/Runner.app/Runner"

echo "--- 签名"
for f in "$DEST"/Runner.app/Frameworks/*.framework; do
  [ -d "$f" ] || continue
  n=$(basename "$f" .framework)
  if [ -f "$f/$n" ]; then $LDID -S "$f/$n" || echo "sign fail $n"; fi
done
for d in "$DEST"/Runner.app/Frameworks/*.dylib; do
  [ -f "$d" ] && $LDID -S "$d"
done
$LDID -S "$DEST/Runner.app/Runner" || { echo "sign Runner fail"; exit 1; }

echo "--- 注册"
$UICACHE -p "$DEST/Runner.app" 2>&1 | tail -3
echo "DEST=$DEST"
ls -l "$DEST/Runner.app/Runner" | awk '{print $1, $5, $9}'
