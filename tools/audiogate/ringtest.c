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
  int hardZeros; float jumpMax;
  // 计量
  float peakMax, x1, x2;
  // 统计
  int underrunEvents, shortReads;
  double lastPushAt;
  int lateBlocks;
  int mode;   // 0=新 1=旧，仅用于调试打印
  int gapPads;
  float hist[16]; int histN; int branch; long b1, b2, b3;
} Ring;

static void ring_init(Ring *r) {
  memset(r, 0, sizeof(*r));
  r->plcRng = 0x9E3779B9u;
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

static void push(Ring *r, const float *src, int n, double now) {
  double nominal = (double)n / SR;
  double gap = (r->lastPushAt > 0) ? (now - r->lastPushAt - nominal) : 0.0;
  if (gap > nominal * 0.5 + 0.05) r->lateBlocks++;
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
    // 单样本跳变：正常语音 <0.1，硬接/补零边沿会 >0.3。
    // 注意不能用"某点等于 0"当指标 —— 平滑过零也会经过 0，那是误报。
    float j = fabsf(v - r->x1);
    if (j > r->jumpMax) r->jumpMax = j;
    r->x2 = r->x1;
    r->x1 = v;
  }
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
    r->branch = 1; r->b1++;
    r->plcAmp = 0.0f;   // 读满一帧 = 正常输出，PLC 振幅归零（下次从当前尾部起算）
    r->primed = 1;
    meter(r, dst, n);
  } else if (r->primed && r->count >= 240) {
    r->branch = 2; r->b2++;
    r->shortReads++;
    int rd = r->read, i = 0;
    for (; i < n && r->count > 4; i++) {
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
    r->branch = 3; r->b3++;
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

/* 场景：mild=常见抖动；bad=推理偶发慢 60~120ms；stall=热降频/GC 350ms 卡顿；
   burst=推理赶工一次吐 3 块（积压突发）；gap=整块丢失（模拟推理失败那一块） */
typedef struct {
  const char *name;
  double jitterMax;     // 每块完成时间上叠加 0~jitterMax 的抖动
  double stallEvery;    // 每 stallEvery 秒
  double stallMs;       // 该时刻的一块额外迟到
  int burst;            // 每 5 秒一次"赶工三连发"
  int gap;              // 每 9 秒丢一块（生产端直接跳过）
} Scenario;

typedef struct {
  long holeRuns, holeMs, maxHole, shortReads, plcMs, underruns;
  float peak; float jumpMax;
} Stat;

static void run(const Scenario *sc, int mode, int seed, double dur, Stat *out) {
  Ring r; ring_init(&r);
  int16_t out16[PULL];
  r.mode = mode;
  long samples = 0, holeSamples = 0, runlen = 0;
  float peak = 0;
  int k = 0;
  srand(seed);
  for (double t = -0.30; t < dur; t += (double)PULL / SR) {
    while (1) {
      double done = (double)k * (double)BLOCK / SR;
      double u = (double)rand() / RAND_MAX;
      done += u * sc->jitterMax;
      if (sc->stallEvery > 0) {
        long slot = (long)(done / sc->stallEvery);
        double frac = done - (double)slot * sc->stallEvery;
        if (frac < (double)BLOCK / SR && slot % 7 == 3) done += sc->stallMs / 1000.0;
      }
      if (done > t || k * BLOCK >= (int)(dur * SR)) break;
      float blk[BLOCK];
      for (int i = 0; i < BLOCK; i++) blk[i] = voice_sample((double)(k * BLOCK + i) / SR);
      push(&r, blk, BLOCK, done);
      k++;
      // 突发：隔 5 秒把接下来两块也立刻推出来（模拟推理追帧）
      if (sc->burst && k % 42 == 0) {
        for (int b = 0; b < 2; b++) {
          for (int i = 0; i < BLOCK; i++) blk[i] = voice_sample((double)(k * BLOCK + i) / SR);
          push(&r, blk, BLOCK, done);
          k++;
        }
      }
      // 丢块：直接跳过一块的量（推理失败 → 时间轴前进但不产出）
      if (sc->gap && (int)(done / 9.0) != (int)((done - 0.001) / 9.0)) {
        k++;
      }
    }
    if (t < 0) continue;
    if (mode == 0) pop_new(&r, out16, PULL); else pop_old(&r, out16, PULL);
    for (int i = 0; i < PULL; i++) {
      if (out16[i] == 0) { runlen++; holeSamples++; } else {
        if (runlen >= 48) { out->holeRuns++; if (runlen > out->maxHole) out->maxHole = runlen; }
        runlen = 0;
      }
      samples++;
    }
    if (runlen >= 48) { out->holeRuns++; if (runlen > out->maxHole) out->maxHole = runlen; }
    if (r.peakMax > peak) peak = r.peakMax;
  }
  out->holeMs = holeSamples / 48;
  out->plcMs = r.plcSamples / 48;
  if (r.jumpMax > out->jumpMax) out->jumpMax = r.jumpMax;
  out->shortReads = r.shortReads;
  out->plcMs = r.plcSamples / 48;
  out->underruns = r.underrunEvents;
  out->peak = peak;
}

int main(int argc, char **argv) {
  double dur = (argc > 1) ? atof(argv[1]) : 60.0;
  Scenario cases[5] = {
      {"mild 抖动", 0.015, 0, 0, 0, 0},
      {"bad 慢块", 0.090, 0, 0, 0, 0},
      {"stall 卡顿", 0.020, 4.0, 350.0, 0, 0},
      {"burst 突发", 0.030, 0, 0, 1, 0},
      {"gap 丢块", 0.010, 0, 0, 0, 1},
  };
  printf("每场景 8 个种子 x %.0fs，取最差值\n", dur);
  printf("%-10s %-4s %-8s %-9s %-9s %-8s %-8s %-7s\n",
         "场景", "写法", "静音洞段", "最长洞ms", "跳变峰", "半块补", "PLC ms", "接缝峰");
  for (int c = 0; c < 5; c++) {
    for (int m = 0; m < 2; m++) {
      Stat worst; memset(&worst, 0, sizeof(worst));
      long sumHoles = 0;
      for (int seed = 1; seed <= 8; seed++) {
        Stat s1; memset(&s1, 0, sizeof(s1));
        run(&cases[c], m, seed, dur, &s1);
        sumHoles += s1.holeRuns;
        if (s1.maxHole > worst.maxHole) worst.maxHole = s1.maxHole;
        if (s1.jumpMax > worst.jumpMax) worst.jumpMax = s1.jumpMax;
        if (s1.peak > worst.peak) worst.peak = s1.peak;
        worst.plcMs = s1.plcMs;
        worst.shortReads += s1.shortReads;
        worst.underruns += s1.underruns;
      }
      printf("%-10s %-4s %-8ld %-9.1f %-9.3f %-8ld %-8ld %.3f\n",
             cases[c].name, m == 0 ? "NEW" : "OLD", sumHoles,
             (double)worst.maxHole / 48.0, (double)worst.jumpMax,
             worst.shortReads / 8, worst.plcMs, (double)worst.peak);
    }
    printf("\n");
  }
  return 0;
}
