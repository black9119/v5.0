//
//  rb_sidecar.h
//  B 端「本地服务器变声」旁路：把 VPIO 采集到的 PCM 发给同 WiFi 的 PC 服务器，
//  再把服务器回传的变声 PCM 取回来送 Zego 上行。
//
//  协议沿用 PC 端 6.0 的 LSV1（与 rb_lan / lan_udp.js 完全一致）：
//    头 8 字节：'L','S','V','1', type(1=AUDIO), 0, seqLo, seqHi
//    载荷：int16 LE，48kHz 单声道，任意长度（PC 侧按 960 样本切帧）
//
//  实时线程约束：rb_sidecar_push / rb_sidecar_pull 绝不阻塞、绝不 malloc，
//  拿不到锁或缓冲不足就立即返回，由调用方送静音。
//

#ifndef RB_SIDECAR_H
#define RB_SIDECAR_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 启动旁路：连接 ip:port（UDP），创建接收线程。重复调用会先停再起。
/// 返回 0 成功，负数为错误码（-1 参数非法 / -2 socket 失败 / -3 线程失败）。
int rb_sidecar_start(const char *ip, int port);

/// 停止并释放。可重复调用。
void rb_sidecar_stop(void);

/// 1 = 已连通（start 成功且未 stop）
int rb_sidecar_active(void);

/// 实时线程：把一帧 float32（48k，frames 个样本）转 int16 并发给服务器。
/// 每累计 960 样本发一个包（20ms），不等待、不阻塞。
void rb_sidecar_push(const float *pcm, int frames);

/// 实时线程：取一帧变声后的 float32（frames 个样本）。
/// 返回 1 = 取到；0 = 缓冲还没攒够（调用方应送静音）。
int rb_sidecar_pull(float *out, int frames);

/// 统计：tx 发包容数 / rx 收包容数 / drop 因环形缓冲满而丢的包数 / bufMs 当前缓冲毫秒
void rb_sidecar_stats(long *tx, long *rx, long *drop, int *bufMs);

/// 开关：暂不处理回包（用于切回原声时立刻失效），不影响 socket
void rb_sidecar_set_pull(int on);

#ifdef __cplusplus
}
#endif

#endif /* RB_SIDECAR_H */
