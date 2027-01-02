#!/bin/sh
echo "=== Bundle/Application 目录"
ls /var/mobile/Containers/Bundle/Application/
echo "=== 旧安装 006C181E 是否存在"
ls -d /var/mobile/Containers/Bundle/Application/006C181E-34D7-400D-A866-79C4BF9ED8E2/Runner.app 2>&1
echo "=== 旧 Runner 权限"
OLD=/var/mobile/Containers/Bundle/Application/006C181E-34D7-400D-A866-79C4BF9ED8E2/Runner.app
ls -l "$OLD/Runner" 2>&1
echo "=== 旧 entitlements"
/var/jb/usr/bin/ldid -e "$OLD/Runner" 2>&1 | head -30
echo "=== 新 entitlements"
/var/jb/usr/bin/ldid -e /var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app/Runner 2>&1 | head -30
echo "=== 工具存在性"
ls -l /var/jb/usr/bin/appinst /var/jb/usr/bin/insert_dylib /var/jb/usr/bin/fakesign 2>&1
echo "=== 已安装 app 里 Info.plist 的 MinimumOS/Codesign 相关（用 grep 二进制）"
grep -c "com.example.iosVoiceCall" /var/mobile/Containers/Bundle/Application/26DC5953-CED8-4899-98E8-DB1FD1AAC0CE/Runner.app/Info.plist 2>&1
