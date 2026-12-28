// 输出环「断点治理」离线验证 harness（与 RbVoicePlugin.popInlineOutput 同构）
//
// 目的：在不动真机的前提下，用同一套算法跑一遍"推理偶尔迟到"的极端场景，
// 量化三个指标：
//   ① 硬补零样本数（判据：必须为 0）
//   ② 接缝二阶差分峰 |x[n]-2x[n-1]+x[n-2]|（判据：< 0.50）
//   ③ 覆盖率（非静音输出占比）
// 对照：旧写法（5ms 淡出 + 其余写 0）。
//
// 编译：cc -O2 -o ringtest ringtest.c -lm
// 运行：./ringtest

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

#define SR 48000
#define RING_CAP 48000          // 1s
#define BLOCK 5760              // 120ms 推理块
#define PULL 480                // 10ms 消费块

typedef struct {
  float ring[RING_CAP];
  int read, count;
  int primed;
  float prevTail;
  int wasUnderrun;
  // PLC 状态
  float plcAmp, plcNoise;
  uint32_t plcRng;
  int plcSamples, plcEvents;
  int hardZeros;
  // 计量
  float peakMax, x1, x2;
  // 统计
  int underrunEvents, shortReads;
  double lastPushAt;
  int lateBlocks;
} Ring;

static void ring_init(Ring *r) {
  memset(r, 0, sizeof(*r));
  r->plcRng = 0x9E3779B9u;
}

static void push(Ring *r, const float *src, int n, double now) {
  double nominal = (double)n / SR;
  if (r->lastPushAt > 0 && (now - r->lastPushAt) > nominal * 1.5 + 0.05) r->lateBlocks++;
  r->lastPushAt = now;
  if (n > RING_CAP) { src += n - RING_CAP; n = RING_CAP; }
  if (r->count + n > RING_CAP) {
    int drop = r->count + n - RING_CAP;
    r->read = (r->read + drop) % RING_CAP;
    r->count -= drop;
  }
  int w = (r->read + r->count) % RING_CAP;
  for (int i = 0; i < n; i++) {
    r->ring[w] = src[i];
    if (++w == RING_CAP) w = 0;
  }
  r->count += n;
}

static void meter(Ring *r, const int16_t *dst, int n) {
  for (int i = 0; i < n; i++) {
    float v = (float)dst[i] / 32767.0f;
    float d = fabsf(v - 2.0f * r->x1 + r->x2);
    if (d > r->peakMax) r->peakMax = d;
    r->x2 = r->x1;
    r->x1 = v;
  }
}

static void plc_fill(Ring *r, int16_t *dst, int from, int n, float ampSeed) {
  float amp = ampSeed;
  uint32_t rng = r->plcRng;
  float nz = r->plcNoise;
  for (int k = from; k < n; k++) {
    amp *= 0.9975f;
    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
    float w = (float)((int32_t)(rng >> 9)) / 4194304.0f - 1.0f;
    nz += 0.10f * (w - nz);
    float v = amp + nz * 0.008f;
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    dst[k] = (int16_t)(v * 32767.0f);
  }
  r->plcAmp = amp;
  r->plcNoise = nz;
  r->plcRng = rng;
}

/* 新：部分读取 + PLC 补尾（对应 v5.0.22） */
static void pop_new(Ring *r, int16_t *dst, int n) {
  int needFrame = n + (n >> 5) + 8;
  int need = r->primed ? needFrame : (2 * BLOCK + needFrame); // 未预热：先攒 240ms 垫底
  if (r->count >= need) {
    int rd = r->read;
    for (int i = 0; i < n; i++) {
      float v = r->ring[rd];
      if (v > 0.999f) v = 0.999f;
      if (v < -0.999f) v = -0.999f;
      dst[i] = (int16_t)(v * 32767.0f);
      if (++rd == RING_CAP) rd = 0;
      r->count--;
    }
    r->read = rd;
    if (r->wasUnderrun) {
      r->wasUnderrun = 0;
      int fade = n < 192 ? n : 192;
      for (int i = 0; i < fade; i++) {
        float a = 0.5f - 0.5f * cosf((float)M_PI * (float)i / (float)fade);
        float v = r->prevTail * (1.0f - a) + (float)dst[i] / 32767.0f * a;
        dst[i] = (int16_t)(v * 32767.0f);
      }
    }
    r->prevTail = (float)dst[n - 1] / 32767.0f;
    r->plcAmp = 0.0f;
    r->primed = 1;
    meter(r, dst, n);
  } else if (r->primed && r->count >= 240) {
    r->shortReads++;
    int rd = r->read, i = 0;
    for (; i < n && r->count > 2; i++) {
      float v = r->ring[rd];
      dst[i] = (int16_t)(v * 32767.0f);
      if (++rd == RING_CAP) rd = 0;
      r->count--;
    }
    r->read = rd;
    float amp = (i > 0) ? (float)dst[i - 1] / 32767.0f : r->prevTail;
    plc_fill(r, dst, i, n, amp);
    if (n > i) { r->plcSamples += n - i; r->plcEvents++; }
    r->wasUnderrun = 1;
    r->prevTail = (float)dst[n - 1] / 32767.0f;
    meter(r, dst, n);
  } else {
    r->underrunEvents++;
    if (r->plcAmp <= 0.0f && r->prevTail != 0.0f) r->plcAmp = r->prevTail;
    plc_fill(r, dst, 0, n, r->plcAmp);
    r->plcSamples += n;
    r->plcEvents++;
    r->prevTail = (float)dst[n - 1] / 32767.0f;
    r->wasUnderrun = 1;
    meter(r, dst, n);
  }
}

/* 旧：5ms 淡出 + 其余写 0（对应 5.0.21 及之前） */
static void pop_old(Ring *r, int16_t *dst, int n) {
  int needFrame = n + (n >> 5) + 8;
  if (r->count >= needFrame) {
    int rd = r->read;
    for (int i = 0; i < n; i++) {
      float v = r->ring[rd];
      if (v > 0.999f) v = 0.999f;
      if (v < -0.999f) v = -0.999f;
      dst[i] = (int16_t)(v * 32767.0f);
      if (++rd == RING_CAP) rd = 0;
      r->count--;
    }
    r->read = rd;
    if (r->wasUnderrun) {
      r->wasUnderrun = 0;
      int fade = n < 192 ? n : 192;
      for (int i = 0; i < fade; i++) {
        float a = 0.5f - 0.5f * cosf((float)M_PI * (float)i / (float)fade);
        float v = r->prevTail * (1.0f - a) + (float)dst[i] / 32767.0f * a;
        dst[i] = (int16_t)(v * 32767.0f);
      }
    }
    r->prevTail = (float)dst[n - 1] / 32767.0f;
    r->primed = 1;
    meter(r, dst, n);
  } else {
    r->underrunEvents++;
    float tail = r->prevTail;
    int fo = n < 240 ? n : 240;
    for (int i = 0; i < n; i++) {
      if (i < fo) {
        float a = 0.5f + 0.5f * cosf((float)M_PI * (float)(i + 1) / (float)fo);
        dst[i] = (int16_t)(tail * a * 32767.0f);
      } else {
        dst[i] = 0;
        r->hardZeros++;
      }
    }
    r->prevTail = 0.0f;
    r->wasUnderrun = 1;
    meter(r, dst, n);
  }
}

/* 语音样信号：220+440Hz，带音节包络与停顿 */
static float voice_sample(double t) {
  // 音节包络：最低 0.18，保证信号本身永不为 0 —— 否则"零样本"就分不清是信号还是断流。
  double env = 0.18 + 0.82 * (0.5 + 0.5 * sin(2 * M_PI * 2.2 * t));
  if (fmod(t, 4.2) > 3.4) env *= 0.35;                    // 每 4.2s 一个停顿
  return (float)(0.55 * env * (sin(2 * M_PI * 220 * t) + 0.4 * sin(2 * M_PI * 440 * t)));
}

/* 三个场景：mild=常见抖动；bad=推理偶发慢 60~120ms；stall=热降频/GC 300~400ms 卡顿 */
typedef struct { const char *name; double base; double jitterMax; double stallEvery; double stallMs; } Scenario;

static void run(const Scenario *sc, int mode) {
  Ring r; ring_init(&r);
  int16_t out[PULL];
  long samples = 0, holeSamples = 0, holeRuns = 0, maxHole = 0, run = 0;
  double total2nd = 0; float peak = 0;
  int k = 0;
  srand(11);
  for (double t = -0.30; t < 60.0; t += (double)PULL / SR) {
    while (1) {
      double done = (double)k * (double)BLOCK / SR;
      double u = (double)rand() / RAND_MAX;
      // 常驻抖动（推理余量波动）
      done += u * sc->jitterMax;
      // 卡顿：每 stallEvery 秒有一块严重迟到
      if (sc->stallEvery > 0) {
        long slot = (long)(done / sc->stallEvery);
        double frac = done - (double)slot * sc->stallEvery;
        if (frac < (double)BLOCK / SR && slot % 7 == 3) done += sc->stallMs / 1000.0;
      }
      if (done > t || k * BLOCK >= (int)(60.0 * SR)) break;
      float blk[BLOCK];
      for (int i = 0; i < BLOCK; i++) blk[i] = voice_sample((double)(k * BLOCK + i) / SR);
      push(&r, blk, BLOCK, done);
      k++;
    }
    if (t < 0) continue;
    int dump = getenv("DUMP") != NULL;
    if (mode == 0) pop_new(&r, out, PULL); else pop_old(&r, out, PULL);
    if (dump && sc->stallEvery > 0 && t > 11.0 && t < 13.0) {
      for (int i = 0; i < PULL; i++)
        fprintf(stderr, "%d,%.6f\n", mode, (double)out[i] / 32767.0);
    }
    for (int i = 0; i < PULL; i++) {
      if (out[i] == 0) { run++; holeSamples++; } else {
        if (run >= 48) { holeRuns++; if (run > maxHole) maxHole = run; }
        run = 0;
      }
      samples++;
    }
    if (run >= 48) { holeRuns++; if (run > maxHole) maxHole = run; }
    if (r.peakMax > peak) peak = r.peakMax;
  }
  printf("%-6s %-20s 静音洞=%ld 段 总长=%ldms 最长=%0.1fms 接缝峰=%.3f 整块断流=%d 半块补=%d PLC=%dms\n",
         mode == 0 ? "NEW" : "OLD", sc->name, holeRuns, holeSamples / 48,
         (double)maxHole / 48.0, (double)peak, r.underrunEvents, r.shortReads,
         (int)(r.plcSamples / 48));
}

int main(void) {
  Scenario cases[3] = {
    {"mild 抖动",   0.0,  0.015, 0.0,  0.0},
    {"bad 慢块",    0.0,  0.090, 0.0,  0.0},
    {"stall 卡顿",  0.0,  0.020, 4.0, 350.0},
  };
  for (int c = 0; c < 3; c++) {
    for (int m = 0; m < 2; m++) run(&cases[c], m);
    printf("\n");
  }
  return 0;
}
