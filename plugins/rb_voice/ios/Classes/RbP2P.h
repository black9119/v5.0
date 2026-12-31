#ifndef RbP2P_h
#define RbP2P_h
#import <Foundation/Foundation.h>

/// P2P 传输开关：设备上存在 /var/tmp/rb_p2p 即启用（越狱机可用 SSH 直接建/删）
BOOL RbP2PFlag(void);
/// 与对端是否已连上
BOOL RbP2PConnected(void);
/// 起服务（role: @"A" / @"B"），幂等
void RbP2PStart(NSString *role);
/// 读角色文件（容器 Documents/rb_p2p，回退 /var/tmp/rb_p2p），返回 @"A"/@"B"/nil
NSString *RbP2PRoleInFile(void);
/// 发一帧自定义数据：type 1=音频 PCM，type 2=JSON 信令
void RbP2PSendRaw(uint8_t type, const void *bytes, int len);
/// 写日志到 /var/tmp/rbp2p.log
void RbP2PLog(NSString *fmt, ...);
#endif
