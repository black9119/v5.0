//
//  rb_sidecar.c
//  B 端本地服务器变声旁路的实现（UDP + 3 帧抖动缓冲）。
//
//  线程模型：
//    - 音频实时线程调用 push/pull（VPIO 采集回调里），只做 memcpy；
//      pull 用 trylock，拿不到锁立即返回 0，绝不阻塞音频线程。
//    - 一个接收线程 recvfrom 阻塞收包（300ms 超时），解析后写入环形缓冲。
//
//  抖动缓冲：保留 SC_PREFILL 帧（3 帧 = 30ms）的垫底量；缓冲不足时 pull 返回 0，
//  采集侧送静音，等回包追上。用来吸收 PC 端流式推理的抖动。
//

#include "rb_sidecar.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <pthread.h>
#include <string.h>
#include <stdlib.h>

#define SC_FRAME   480          /* 10 ms @48k，VPIO 采集帧长 */
#define SC_PKT     960          /* 20 ms @48k，一个 UDP 包 */
#define SC_RING    32           /* 环形缓冲容量：32 帧 = 320ms */
#define SC_PREFILL 3            /* 垫底 3 帧 = 30ms */

static int                g_sock = -1;
static volatile int       g_run = 0;
static volatile int       g_active = 0;
static pthread_t          g_thread;
static pthread_mutex_t    g_lock = PTHREAD_MUTEX_INITIALIZER;
static struct sockaddr_in g_dst;
static unsigned short     g_seq = 0;

/* 发送侧：把 480 的帧累计成 960 再发一个包 */
static int16_t g_in[SC_PKT];
static int     g_inN = 0;

/* 接收侧：环形缓冲（每格一帧 480 样本） */
static int16_t g_ring[SC_RING][SC_FRAME];
static int     g_head = 0;    /* 下一个写入槽 */
static int     g_count = 0;   /* 已存帧数 */
static volatile int g_pullOn = 1;

static long g_tx = 0, g_rx = 0, g_drop = 0;

static inline int16_t sc_f2i(float v) {
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    return (int16_t)(v * 32767.0f);
}

/* ---------------- 接收线程 ---------------- */

static void *sc_recv_thread(void *arg) {
    (void)arg;
    unsigned char buf[4096];
    while (g_run) {
        ssize_t n = recv(g_sock, buf, sizeof(buf), 0);
        if (n < 10) continue;                    /* 超时/太短直接跳过 */
        if (buf[0] != 0x4c || buf[1] != 0x53 || buf[2] != 0x56 || buf[3] != 0x31) continue;
        if (buf[4] != 1) continue;               /* 只处理 AUDIO */
        const int16_t *pcm = (const int16_t *)(buf + 8);
        int samples = (int)((n - 8) / 2);
        if (samples <= 0) continue;

        pthread_mutex_lock(&g_lock);
        g_rx++;
        int off = 0;
        while (off < samples) {
            int take = samples - off;
            if (take > SC_FRAME) take = SC_FRAME;
            if (g_count >= SC_RING) {            /* 满了：丢最旧一帧 */
                g_head = (g_head + 1) % SC_RING;
                g_count--;
                g_drop++;
            }
            memcpy(g_ring[g_head], pcm + off, (size_t)take * sizeof(int16_t));
            if (take < SC_FRAME) {
                /* 不足一帧（正常不会发生）：补静音 */
                memset(g_ring[g_head] + take, 0, (size_t)(SC_FRAME - take) * sizeof(int16_t));
            }
            g_head = (g_head + 1) % SC_RING;
            g_count++;
            off += take;
        }
        pthread_mutex_unlock(&g_lock);
    }
    return NULL;
}

/* ---------------- 生命周期 ---------------- */

int rb_sidecar_start(const char *ip, int port) {
    if (!ip || !ip[0] || port <= 0 || port > 65535) return -1;
    rb_sidecar_stop();

    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return -2;

    struct timeval tv;
    tv.tv_sec = 0; tv.tv_usec = 300000;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    memset(&g_dst, 0, sizeof(g_dst));
    g_dst.sin_family = AF_INET;
    g_dst.sin_port = htons((unsigned short)port);
    if (inet_pton(AF_INET, ip, &g_dst.sin_addr) != 1) {
        close(s);
        return -1;
    }

    pthread_mutex_lock(&g_lock);
    g_inN = 0; g_head = 0; g_count = 0;
    g_tx = g_rx = g_drop = 0;
    g_seq = 0;
    g_pullOn = 1;
    pthread_mutex_unlock(&g_lock);

    g_sock = s;
    g_run = 1;
    if (pthread_create(&g_thread, NULL, sc_recv_thread, NULL) != 0) {
        g_run = 0;
        close(s);
        g_sock = -1;
        return -3;
    }
    g_active = 1;
    return 0;
}

void rb_sidecar_stop(void) {
    if (!g_active && g_sock < 0) return;
    g_run = 0;
    if (g_active) pthread_join(g_thread, NULL);
    if (g_sock >= 0) {
        close(g_sock);
        g_sock = -1;
    }
    g_active = 0;
    pthread_mutex_lock(&g_lock);
    g_inN = 0; g_head = 0; g_count = 0;
    pthread_mutex_unlock(&g_lock);
}

int rb_sidecar_active(void) { return g_active; }

void rb_sidecar_set_pull(int on) { g_pullOn = on ? 1 : 0; }

/* ---------------- 实时线程 ---------------- */

void rb_sidecar_push(const float *pcm, int frames) {
    if (!g_active || !pcm || frames <= 0) return;
    if (frames > SC_PKT) frames = SC_PKT;

    for (int i = 0; i < frames; i++) g_in[g_inN + i] = sc_f2i(pcm[i]);
    g_inN += frames;
    if (g_inN < SC_PKT) return;

    unsigned char pkt[8 + SC_PKT * 2];
    pkt[0] = 0x4c; pkt[1] = 0x53; pkt[2] = 0x56; pkt[3] = 0x31;
    pkt[4] = 1; pkt[5] = 0;
    pkt[6] = (unsigned char)(g_seq & 0xff);
    pkt[7] = (unsigned char)((g_seq >> 8) & 0xff);
    g_seq++;
    memcpy(pkt + 8, g_in, (size_t)SC_PKT * sizeof(int16_t));
    g_inN = 0;

    ssize_t r = send(g_sock, pkt, sizeof(pkt), 0);
    if (r > 0) g_tx++;
}

int rb_sidecar_pull(float *out, int frames) {
    if (!g_active || !g_pullOn || !out || frames <= 0) return 0;
    if (frames > SC_FRAME) frames = SC_FRAME;
    if (pthread_mutex_trylock(&g_lock) != 0) return 0;   /* 实时线程：拿不到就送静音 */

    int got = 0;
    if (g_count > SC_PREFILL) {
        int tail = (g_head - g_count + SC_RING) % SC_RING;
        for (int i = 0; i < frames; i++) out[i] = (float)g_ring[tail][i] / 32768.0f;
        g_count--;
        got = 1;
    }
    pthread_mutex_unlock(&g_lock);
    return got;
}

void rb_sidecar_stats(long *tx, long *rx, long *drop, int *bufMs) {
    if (pthread_mutex_trylock(&g_lock) == 0) {
        if (tx) *tx = g_tx;
        if (rx) *rx = g_rx;
        if (drop) *drop = g_drop;
        if (bufMs) *bufMs = g_count * 10;
        pthread_mutex_unlock(&g_lock);
    }
}
