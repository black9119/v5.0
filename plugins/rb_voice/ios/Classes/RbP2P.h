#ifndef RbP2P_h
#define RbP2P_h
#import <Foundation/Foundation.h>

/// P2P 传输开关：设备上存在 /var/tmp/rb_p2p 即启用（越狱机可用 SSH 直接建/删）
BOOL RbP2PFlag(void);
/// 与对端是否已连上
BOOL RbP2PConnected(void);
/// 起服务（role: @"A" / @"B"），幂等
void RbP2PStart(NSString *role);
/// 写/删角色文件（@"" 表示关闭）。写在 App 自己容器的 Documents/rb_p2p，非越狱机
/// （B 端 iPhone 6 Plus）也能用，界面开关就靠它。
BOOL RbP2PSetRoleInFile(NSString *role);
/// 读角色文件（容器 Documents/rb_p2p，回退 /var/tmp/rb_p2p），返回 @"A"/@"B"/nil
NSString *RbP2PRoleInFile(void);
/// 发一帧自定义数据：type 1=音频 PCM，type 2=JSON 信令
void RbP2PSendRaw(uint8_t type, const void *bytes, int len);
/// 写日志到容器 Documents/rbp2p.log
void RbP2PLog(NSString *fmt, ...);

// ==================== v5.0.24：音频走 P2P（M2） ====================

/// 音频是否走 P2P（角色文件存在即视为走 P2P，Zego 不再参与音频）
BOOL RbP2PAudioEnabled(void);
/// 采集侧送帧：内部按 20ms(960 帧)合包，每包带上一包做冗余，Unreliable 发送。
/// 只做拷贝，跑在音频实时线程，不加锁。
void RbP2PSendPCM(const int16_t *pcm, int frames);
/// 渲染侧取帧：把抖动缓冲里的 PCM 拷进 out，返回实际拷贝帧数（不足由调用方补静音）。
int RbP2PPullPCM(int16_t *out, int frames);
/// 抖动缓冲目标深度（帧）。首次启动 2880 帧(60ms)，每断流一次 +960 帧，上限 5760(120ms)
int RbP2PJitterFrames(void);
/// 发 JSON 信令字符串（内部包装 type=2）
void RbP2PSendSignal(NSString *json);

/// 收到对端信令时投递（object=nil，userInfo[@"json"]=原文）
extern NSString *const RbP2PSignalNotification;

#endif
