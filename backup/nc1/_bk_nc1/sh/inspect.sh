#!/bin/sh
echo "--- 现有 Runner 安装"
for d in /var/mobile/Containers/Bundle/Application/*/; do
  if [ -d "$d/Runner.app" ]; then
    echo "BUNDLE=$d"
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$d/Runner.app/Info.plist" 2>/dev/null
    /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$d/Runner.app/Info.plist" 2>/dev/null
    /usr/libexec/PlistBuddy -c 'Print :ABBuild' "$d/Runner.app/Info.plist" 2>/dev/null
  fi
done
echo "--- 老包数据容器"
ls -d /var/mobile/Containers/Data/Application/*/ | while read d; do
  [ -f "$d/.com.apple.mobile_container_manager.metadata.plist" ] || continue
  bid=$(/usr/libexec/PlistBuddy -c 'Print :MCMMetadataIdentifier' "$d/.com.apple.mobile_container_manager.metadata.plist" 2>/dev/null)
  case "$bid" in
    com.example.iosVoiceCall*) echo "$bid -> $d" ;;
  esac
done
echo "--- 桌面图标缓存里有没有电话包"
ls /var/mobile/Library/Caches/com.apple.mobile.installation.plist 2>/dev/null
echo "--- 空间"
df -h /var/mobile | tail -1
