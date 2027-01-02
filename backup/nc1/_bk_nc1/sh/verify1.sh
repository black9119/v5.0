#!/bin/sh
D=/var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE
echo "--- app 目录"
ls "$D" 2>&1
echo "--- 版本信息"
ls -l /usr/libexec/PlistBuddy 2>&1
ls "$D/Runner.app/Info.plist" 2>&1
echo "--- 二进制"
ls -l "$D/Runner.app/Runner" 2>&1
file "$D/Runner.app/Runner" 2>&1 | head -1
echo "--- 签名检查"
/var/jb/usr/bin/ldid -h "$D/Runner.app/Runner" 2>&1 | head -3
echo "--- 注册列表里有没有电话包"
/var/jb/usr/bin/uicache -l 2>&1 | grep -i "iosVoiceCall" | head -5
echo "--- 图标缓存"
ls /var/mobile/Library/Caches/com.apple.mobile.installation.plist 2>&1
