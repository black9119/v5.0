// 离线仿真：验证 rb_asrc.h 的"变速消费"在真实生产节奏下不断流、不留接缝。
// 生产模型取自真机日志（5.0.14 / iPhone XR）：MeanVC2 按 120~160ms 一块突发产出，
// Zego 按 10ms 匀速取走；日志里"峰值 197ms"是整通累计最大值（冷启动首块），不是
// 每块都慢，所以仿真里把它建模成"开机首块 400ms"这一次性事件，另加极少见的单次停滞。
// 取数逻辑与 RbVoicePlugin.m 的 popInlineOutput 一致（同一份 rb_asrc.h）。
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "rb_asrc.h"

#define CAP   48000
#ifndef FRAME
#define FRAME 480
#endif

static double g_idealJump = 0.0;
static double g_now = 0.0;
static int g_fail = 0;
static int g_strict = 0; // 1 = 无停滞场景，要求零断流

typedef struct {
    float ring[CAP];
    int read, count;
    int target;
    int primed, started;
    int underEvents;
    long silentSamples, maxSilentRun, curSilentRun;
    double levelMinMs, levelMaxMs;
    float prevTail;
    int wasUnder;
    rb_asrc_t asrc;
    double phase;
    float lastOut;
    int hasLast;
    double maxJump;
    double inSq, outSq; long cnt;
} Ctx;

static float sample_at(double ph) {
    return 0.42f * (float)(sin(ph) + 0.5 * sin(3.0 * ph) + 0.25 * sin(5.0 * ph));
}

static void push(Ctx *c, int n) {
    if (c->count + n > CAP) {
        int drop = c->count + n - CAP;
        c->read = (c->read + drop) % CAP;
        c->count -= drop;
        c->wasUnder = 1;
    }
    int w = (c->read + c->count) % CAP;
    for (int i = 0; i < n; i++) {
        double ph = c->phase;
        c->ring[w] = sample_at(ph);
        if (g_now > 5.0) c->inSq += (double)c->ring[w] * c->ring[w];
        double d = fabs((double)c->ring[w] - (double)sample_at(ph - 2.0 * M_PI * 200.0 / 48000.0));
        if (d > g_idealJump) g_idealJump = d;
        c->phase += 2.0 * M_PI * 200.0 / 48000.0;
        if (c->phase > 2.0 * M_PI) c->phase -= 2.0 * M_PI;
        if (++w == CAP) w = 0;
    }
    c->count += n;
}

static int pop(Ctx *c, float *dst, int n) {
    int need = c->started ? (n + 4) : (c->target + n + 4);
    if (c->started) {
        double lv = c->count / 48.0;
        if (lv < c->levelMinMs) c->levelMinMs = lv;
        if (lv > c->levelMaxMs) c->levelMaxMs = lv;
    }
    if (c->count >= need && c->count >= 3) {
        double step = rb_asrc_update(&c->asrc, c->count, c->target, n);
        int r = c->read;
        double frac = c->asrc.frac;
        for (int i = 0; i < n; i++) {
            float v = rb_asrc_interp(c->ring, CAP, r, frac);
            dst[i] = v;
            if (g_now > 5.0) { c->outSq += (double)v * v; c->cnt++; }
            if (c->hasLast) {
                double d = fabs((double)v - (double)c->lastOut);
                if (d > c->maxJump) c->maxJump = d;
            }
            c->lastOut = v;
            c->hasLast = 1;
            frac += step;
            while (frac >= 1.0) {
                frac -= 1.0;
                if (++r == CAP) r = 0;
                c->count--;
            }
        }
        c->read = r;
        c->asrc.frac = frac;
        if (c->wasUnder) {
            c->wasUnder = 0;
            int fade = n < 192 ? n : 192;
            for (int i = 0; i < fade; i++) {
                float a = 0.5f - 0.5f * (float)cos(M_PI * i / fade);
                dst[i] = c->prevTail * (1.0f - a) + dst[i] * a;
            }
        }
        c->prevTail = dst[n - 1];
        c->primed = 1;
        c->started = 1;
        c->curSilentRun = 0;
        return n;
    }
    if (c->primed) c->underEvents++;
    c->primed = 0;
    c->wasUnder = 1;
    if (g_now > 5.0) c->silentSamples += n;
    if (g_now > 5.0) {
        c->curSilentRun += n;
        if (c->curSilentRun > c->maxSilentRun) c->maxSilentRun = c->curSilentRun;
    }
    for (int i = 0; i < n; i++) dst[i] = 0;
    c->prevTail = 0;
    return 0;
}

typedef struct {
    const char *name;
    int cycle_ms, jitter_ms;
    int warmup_ms;                // 开机首块的额外耗时（一次性）
    double stall_at_s, stall_ms;  // 单次停滞
} Scenario;

static void run(Scenario s, int seconds, int target, unsigned seed) {
    Ctx *c = calloc(1, sizeof(Ctx));
    c->target = target;
    c->levelMinMs = 1e9;
    rb_asrc_init(&c->asrc, 0.008, 720);
    srand(seed);
    double t = 0, next_prod = 0.020;
    int warmup_done = 0, stall_fired = 0, catchup = 0;
    long ticks = (long)seconds * (48000 / FRAME); // 每帧一跳，帧长可配（480=10ms / 960=20ms）
    for (long k = 0; k < ticks; k++) {
        t += (double)FRAME / 48000.0;
        g_now = t;
        if (!warmup_done && t >= 0.050) {
            warmup_done = 1;
            next_prod = t + s.warmup_ms / 1000.0;
            continue;
        }
        if (!stall_fired && s.stall_ms > 0 && t >= s.stall_at_s) {
            stall_fired = 1;
            catchup = (int)(s.stall_ms * 48.0); // 停滞后补推同样多的音频
            next_prod = t + s.stall_ms / 1000.0;
            continue;
        }
        while (t >= next_prod) {
            int cyc = s.cycle_ms;
            if (s.jitter_ms) cyc += (rand() % (2 * s.jitter_ms + 1)) - s.jitter_ms;
            int blk = cyc * 48;
            if (catchup > 0) { blk += catchup; catchup = 0; }
            if (c->count + blk <= CAP) push(c, blk);
            next_prod += cyc / 1000.0;
        }
        float out[FRAME];
        pop(c, out, FRAME);
    }
    double sat = c->asrc.calls ? 100.0 * c->asrc.satFrames / c->asrc.calls : 0;
    double upC = 1200.0 * log(c->asrc.stepMax) / log(2.0);
    double dnC = -1200.0 * log(c->asrc.stepMin) / log(2.0);
    int bad = 0;
    if (g_strict && s.stall_ms <= 0 && c->underEvents > 0) bad++;      // 正常形态不允许断流
    if (c->maxJump > g_idealJump * 1.06) bad++;                        // 不许出现波形硬接
    if (c->asrc.stepMax > 1.0171 || c->asrc.stepMin < 0.9829) bad++;   // 变速不许越限
    if (c->levelMaxMs > 620.0) bad++;                                  // 水位不许顶到环上限
    if (c->cnt > 0 && c->inSq > 0) {
        double ratio = sqrt(c->outSq / c->inSq);
        if (ratio < 0.97 || ratio > 1.03) bad++;                       // 不许掉电平/加增益
    }
    g_fail += bad;
    double rmsRatio = (c->inSq > 0) ? sqrt(c->outSq / c->inSq) : 0.0;
    printf("%-24s 断流=%3d 静音=%6ld样本 最长洞=%4.0fms 水位 %3.0f~%3.0fms 变速 %.1f/%.1f音分 贴限%4.1f%% 接缝%.4f(基准%.4f)\n",
           s.name, c->underEvents, c->silentSamples, c->maxSilentRun / 48.0,
           c->levelMinMs, c->levelMaxMs, upC, dnC, sat, c->maxJump, g_idealJump);
    printf("      ↳ 电平比 %.4f  \n", rmsRatio);
    if (bad) printf("    ^^^ 断言失败 %d 项\n", bad);
    free(c);
}

int main(int argc, char **argv) {
    int target = argc > 1 ? atoi(argv[1]) : 12480;
    int secs = argc > 2 ? atoi(argv[2]) : 300;
    unsigned seed = argc > 3 ? (unsigned)atoi(argv[3]) : 1234u;
    Scenario list[] = {
        {"稳态 20ms/20ms",           20,  0,  400, 0,   0},
        {"突发160ms（日志主形态）",  160, 0,  400, 0,   0},
        {"突发120ms",                120, 0,  400, 0,   0},
        {"突发160ms ±40 抖动",       160, 40, 400, 0,   0},
        {"突发120ms ±40 抖动",       120, 40, 400, 0,   0},
        {"160ms+单次350ms停滞",      160, 20, 400, 30,  350},
        {"120ms+单次250ms停滞",      120, 30, 400, 60,  250},
        {"热降频 200ms/块",          200, 20, 400, 0,   0},
        {"热降频+抖动+停滞",         200, 60, 400, 45,  300},
    };
    g_strict = 1;
    printf("==== 目标水位 %.0fms，每场景 %ds，种子 %u ====\n", target / 48.0, secs, seed);
    int n = (int)(sizeof(list) / sizeof(Scenario));
    for (int i = 0; i < n; i++) run(list[i], secs, target, seed + i);
    printf("\n==== 长跑 600s × 6 组种子（160ms±50 抖动 + 单次停滞 300ms）====\n");
    for (unsigned s = 1; s <= 6; s++) {
        Scenario sc = {"长跑", 160, 50, 400, 20.0 * s, 300};
        run(sc, 600, target, 4242u * s + seed);
    }
    printf("\n%s（断言失败 %d 项）\n", g_fail ? "FAIL" : "PASS 全部通过", g_fail);
    return g_fail ? 1 : 0;
}
