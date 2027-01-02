#!/bin/sh
DATA=/var/mobile/Containers/Data/Application/09EE1F37-9C1A-4C9A-BB6D-926086301714
BID=com.example.iosVoiceCall

echo "1 写角色文件与日志"
mkdir -p "$DATA/Documents"
echo A > "$DATA/Documents/rb_p2p"
touch "$DATA/Documents/rbp2p.log"
chmod 666 "$DATA/Documents/rbp2p.log"
chown -R mobile:mobile "$DATA/Documents"
ls -l "$DATA/Documents"

echo "2 备份 TCC 并补麦克风/本地网络授权"
cp /var/mobile/Library/TCC/TCC.db /var/tmp/TCC.db.bak 2>&1
sqlite3 /var/mobile/Library/TCC/TCC.db "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, indirect_object_code_identity, flags, last_modified, pid, pid_version, boot_uuid, last_reminded) VALUES ('kTCCServiceMicrophone','$BID',0,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,strftime('%s','now'),NULL,NULL,'',0);" 2>&1
sqlite3 /var/mobile/Library/TCC/TCC.db "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, indirect_object_code_identity, flags, last_modified, pid, pid_version, boot_uuid, last_reminded) VALUES ('kTCCServiceLocalNetwork','$BID',0,2,4,1,NULL,NULL,0,'UNUSED',NULL,0,strftime('%s','now'),NULL,NULL,'',0);" 2>&1
sqlite3 /var/mobile/Library/TCC/TCC.db "select service,client,auth_value from access where client like '%iosVoiceCall%';" 2>&1

echo "3 重启 App 读角色"
killall -9 Runner 2>/dev/null
sleep 2
/var/jb/usr/bin/uiopen -b "$BID" >/dev/null 2>&1 &
sleep 10

echo "4 P2P 日志"
cat "$DATA/Documents/rbp2p.log" 2>&1 | tail -25
echo "5 语音日志"
tail -15 "$DATA/Documents/rvc/voice.log" 2>&1
echo "6 进程"
ps -A -o pid,comm | grep -i "Runner" | head -3
