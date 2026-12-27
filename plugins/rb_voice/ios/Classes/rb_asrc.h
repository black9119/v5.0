// rb_asrc.h —— 变声延迟线的"变速消费"（adaptive sample-rate conversion）
//
// 为什么需要它（v5.0.16）：
//   真机日志（iPhone XR，5.0.14）证明，A 端听到的"咔"全部来自两处人为不连续：
//     1) 延迟线回落时从环头丢 20ms（"收回 → 待丢弃 960 样本"），每丢一次一个接缝；
//     2) 推理按 120ms 突发产出、Zego 按 10ms 匀速消费，环水位在目标上下剧烈摆动，
//        一旦穿仓就整块静音，随后又放宽 20ms —— "收回 0.34 秒后必断流"的极限环。
//   这两处的共同点是：用"丢样本/填静音"去纠正时钟偏差，而任何丢样本都必然是一次
//   波形硬接。真正的做法是根本不动时间轴的连续性：让消费端以 ±1% 的可变速率读取
//   环形缓冲，水位高就读快一点、低就读慢一点。±1% 在 48k 上等于 17 音分，
//   语音里听不出来（人耳对语音的音高变化阈值大约在 30~50 音分），却足以每秒
//   消化 480 个样本的偏差 —— 100ms 的积压 10 秒内消化干净，全程零接缝。
//
// 插值：Catmull-Rom 三次插值（4 点），稳态（t=0）时逐比特等于输入，
//   不会像线性插值那样在 4k 以上衰减 0.3~1.2dB 把人声磨闷。

#ifndef RB_ASRC_H
#define RB_ASRC_H

#include <math.h>
#include <stdint.h>

typedef struct {
  double frac;    // 小数读指针 [0,1)
  double integ;   // PI 积分项（步长偏差，无单位）
  double rate;    // 本帧实际施加的速率偏差（+ = 读得更快）
  double errSm;   // 水位偏差的低通（时间常数 0.8s）：只纠"慢"的漂移，
                  // 不去追 120~200ms 一块的锯齿（追锯齿等于给人声加颤音）
  double kp;      // 比例系数（1/样本）
  double ki;      // 积分系数（1/(样本·秒)）
  double maxRate; // 速率限幅（0.008 = ±0.8% ≈ 14 音分，语音里听不出）
  double widenHi; // 水位严重积压（>5 倍目标）时的纠偏倍数
  double widenLo; // 水位严重不足（< 0）时的纠偏倍数；1.0 = 不加速，靠上游补推
  int dead;       // 死区（样本），死区内不做比例修正，避免长期微幅抖动（warble）
  // ---- 遥测 ----
  long calls;      // 更新次数
  long satFrames;  // 速率贴限幅的帧数
  long upFrames;   // 读快（排水位）的帧数
  long downFrames; // 读慢（补水）的帧数
  double stepMin;  // 实测最小步长
  double stepMax;  // 实测最大步长
  int errMin;      // 实测水位偏差（样本，正=积压）
  int errMax;
} rb_asrc_t;

static inline void rb_asrc_reset(rb_asrc_t *a) {
  if (!a) return;
  a->frac = 0.0;
  a->integ = 0.0;
  a->rate = 0.0;
  a->errSm = 0.0;
}

static inline void rb_asrc_init(rb_asrc_t *a, double maxRate, int dead) {
  if (!a) return;
  a->frac = 0.0;
  a->integ = 0.0;
  a->rate = 0.0;
  a->errSm = 0.0;
  a->kp = 2.0e-6;
  a->ki = 1.2e-7;
  a->maxRate = (maxRate > 0.0) ? maxRate : 0.008;
  a->widenHi = 2.0;
  a->widenLo = 1.0;
  a->dead = (dead > 0) ? dead : 720;
  a->calls = 0;
  a->satFrames = 0;
  a->upFrames = 0;
  a->downFrames = 0;
  a->stepMin = 1.0;
  a->stepMax = 1.0;
  a->errMin = 0;
  a->errMax = 0;
}

/// 每帧（每个 pop 调用）更新一次速率，返回本帧应使用的步长（1.0 = 原速）。
/// level：环里现有样本数；target：目标水位（样本）；n：本帧要产出的样本数。
static inline double rb_asrc_update(rb_asrc_t *a, int level, int target, int n) {
  if (!a) return 1.0;
  double err = (double)(level - target);
  double dt = (double)n / 48000.0;
  // 一阶低通（0.8s）：锯齿状的水位摆动被滤掉，剩下的是真正的"慢慢涨/慢慢掉"。
  a->errSm += (err - a->errSm) * (dt / 0.8);
  double es = a->errSm;
  double lim = a->maxRate;
  // 极端偏差（超过 5 倍目标水位，例如引擎一次性补了半秒）时才允许更快的纠偏，
  // 否则按 ±0.8% 慢慢来 —— 纠偏速度本身就是"听不听得出"的关键。
  if (es > 5.0 * (double)target) lim *= a->widenHi;
  if (es < -0.8 * (double)target) lim *= a->widenLo;

  double r = a->integ;
  if (fabs(es) > (double)a->dead) r += a->kp * es;

  if (r > lim) {
    r = lim;
    a->satFrames++;
  } else if (r < -lim) {
    r = -lim;
    a->satFrames++;
  }
  // 积分项：只补偿"持续存在"的偏差（生产略快/略慢、设备时钟口径不一致）。
  a->integ += a->ki * es * dt;
  if (a->integ > 0.6 * lim) a->integ = 0.6 * lim;
  if (a->integ < -0.6 * lim) a->integ = -0.6 * lim;

  a->rate = r;
  a->calls++;
  double step = 1.0 + r;
  if (step < a->stepMin) a->stepMin = step;
  if (step > a->stepMax) a->stepMax = step;
  if (r > 0.0) a->upFrames++;
  if (r < 0.0) a->downFrames++;
  if ((int)err < a->errMin) a->errMin = (int)err;
  if ((int)err > a->errMax) a->errMax = (int)err;
  return step;
}

/// 以小数相位 t∈[0,1) 在 ring[idx] 与 ring[idx+1] 之间做 Catmull-Rom 插值。
/// 调用方必须保证 idx-1 .. idx+2 四个位置都是有效数据（环里至少 3 个样本）。
static inline float rb_asrc_interp(const float *ring, int cap, int idx, double t) {
  int i0 = idx - 1;
  if (i0 < 0) i0 += cap;
  int i2 = idx + 1;
  if (i2 >= cap) i2 -= cap;
  int i3 = i2 + 1;
  if (i3 >= cap) i3 -= cap;
  float p0 = ring[i0];
  float p1 = ring[idx];
  float p2 = ring[i2];
  float p3 = ring[i3];
  if (t == 0.0) return p1; // 稳态：逐比特等于输入，不做任何着色
  float tf = (float)t;
  float ca = -0.5f * p0 + 1.5f * p1 - 1.5f * p2 + 0.5f * p3;
  float cb = p0 - 2.5f * p1 + 2.0f * p2 - 0.5f * p3;
  float cc = -0.5f * p0 + 0.5f * p2;
  return ((ca * tf + cb) * tf + cc) * tf + p1;
}

#endif // RB_ASRC_H
