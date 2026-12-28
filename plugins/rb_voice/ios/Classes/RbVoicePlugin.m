#import "RbVoicePlugin.h"

#import "RbMeanvc2.h"
#import "rb_wsola.h"
#import "rb_ns.h"
#import "rb_asrc.h"
#import "rb_sidecar.h"
#import "RbVpioEngine.h"

#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <Flutter/Flutter.h>
#import <mach/mach.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
#include <unistd.h>

// v20：变声不再自建 AVAudioEngine，改成挂到 Zego 自己的采集处理回调上。
// 这里刻意不 import Zego 头文件、也不加 pod 依赖：
//   rb_voice 一旦声明依赖 zego_express_engine，CocoaPods 会直接报
//   "Pods-Runner has transitive dependencies that include statically linked binaries"。
// 而我们用到的全是 Objective-C 消息（取 sharedEngine、设 handler、开关采集处理），
// 运行时用 objc_msgSend 调就够，编译期不需要任何 Zego 符号。
#import <objc/message.h>
#import <objc/runtime.h>

#define RB_FRAME_OUT 960 // 20ms @48k，Zego 自定义采集的标准帧长
#define RB_WORK_CHUNK 960
/// MeanVC2 流式引擎自带约 230ms 算法缓冲，延迟线只再垫 60ms 抹平推理抖动（见 RB_MEANVC2_BASE_DELAY）。
/// v5.0.5：上限从 240ms 收到 140ms —— 真机日志里延迟线一旦被顶到 240ms 就再也回不来
/// （15 秒无断流的条件在 RTF>1 时永远不成立），那 180ms 是纯亏的延迟。
/// v5.0.10：140ms → 200ms。5.0.7 的 XR 真机日志（v507+8，24 秒通话）证明 140ms 上限是
/// 断流和"咔咔"的直接来源：引擎按 120ms 一块突发产出、Zego 按 10ms 匀速消费，
/// 环水位天然在 ±120ms 之间摆，140ms 目标只剩 20ms 环底余量，抖动一碰就穿仓；
/// 断流想放宽延迟线又已顶到 140 上限，修剪和放宽在整通电话里来回拉锯
/// （实测断流 45 次/24s ≈ 2 次/秒、溢丢 5700~7000 样本/秒 ≈ 6~7 帧/秒）。
/// 200ms 后环底余量 80ms，扛得住一个完整突发块，断流趋近 0；代价端到端 +60ms。
/// v5.0.16：上限 220 → 340ms。ASRC 变速消费之后，延迟线不再是"一次性补偿"，
/// 而是水位目标（只影响目标水位、不再丢样本）；上限抬高只用于"连续断流"这种病态情况。
#define RB_MEANVC2_MAX_DELAY 16320
/// v4.0.26：预缓冲基准从 40ms 提到 60ms，多垫 20ms 吸收 A12 纯 CPU 推理抖动，
/// 减少偶发断流导致的咔咔声（端到端延迟 +20ms）。
/// v5.0.10：60ms → 160ms。原因：引擎按 120ms 一块「突发」产出，Zego 按 10ms 匀速取走，
/// 环水位天然在 目标±120ms 之间摆。目标 60/140ms 时环底余量只有 0~20ms，任何抖动都穿仓；
/// 160ms 目标给出 40~60ms 环底余量（一个完整突发块 + 一帧），断流从 2 次/秒降到接近 0。
/// 这是"根治咔咔"的必要交换：端到端 +100ms，换来通话全程无静音洞、无丢帧接缝。
/// 注意回落底线也是它（_zDelayBase = BASE_DELAY），所以不会 3 秒后又收回 60ms 再穿仓。
/// v5.0.16：160 → 260ms，而且语义变了 —— 它不再是"必须攒够才出声的延迟线"，
/// 而是 ASRC 水位控制器（rb_asrc.h）的**目标水位**。引擎按 120~160ms 一块突发产出、
/// Zego 按 10ms 匀速取走，锯齿幅度等于块长；目标水位必须 ≥ 块长 + 抖动余量才不穿仓。
/// 260ms = 一个 160ms 突发块 + 100ms 余量，仿真（tools/asrc_sim.c）里 9 种生产形态
/// 全部零断流。代价是端到端 +100ms，换掉的是"每 1.8 秒一声咔"。
#define RB_MEANVC2_BASE_DELAY 12480
/// v5.0.10：引擎一块突发的样本数（120ms @48k）。修剪阈值必须把它算进正常水位，
/// 否则每来一块就丢一帧——5.0.7 的 XR 日志实测 6~7 次淡入接缝/秒，就是"清晰频繁的咔咔"。
#define RB_MEANVC2_BURST_SPAN 5760
/// 断流后重新预缓冲的额外余量：60ms（软余量 _zCushion）。
/// 挡住"出声瞬间余量为 0 → 立刻再穿仓"的连环断流（5.0.4 真机日志里 3 秒断了 8 次）。
/// 连续 3 秒无断流后按 3.3ms / 0.5s 平缓还回去，不是永久延迟。
#define RB_MEANVC2_REPRIME_EXTRA 2880

// ---------------- 落盘日志（闪退后还能捞回来） ----------------
// 真机闪退时 syslog 常常来不及抓，所以同时写一份到沙盒
// Documents/rvc/voice.log，事后用 AFC 直接拉文件。

static NSString *rb_log_file_path(void) {
  static NSString *path = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (docs.length == 0) return;
    NSString *dir = [docs stringByAppendingPathComponent:@"rvc"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    path = [dir stringByAppendingPathComponent:@"voice.log"];
  });
  return path;
}

static void rb_flog(NSString *fmt, ...) {
  va_list args;
  va_start(args, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
  va_end(args);

  NSLog(@"[RbLog] %@", msg);

  NSString *path = rb_log_file_path();
  if (path.length == 0) return;
  NSDateFormatter *df = [[NSDateFormatter alloc] init];
  df.dateFormat = @"HH:mm:ss.SSS";
  NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                                              [df stringFromDate:[NSDate date]], msg];
  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  FILE *f = fopen(path.fileSystemRepresentation, "a");
  if (f) {
    fwrite(data.bytes, 1, data.length, f);
    fclose(f);
  }
}

static void rb_uncaught_handler(NSException *e) {
  rb_flog(@"!!! 未捕获异常 name=%@ reason=%@", e.name, e.reason);
  rb_flog(@"!!! 堆栈 %@", e.callStackSymbols);
}

/// 当前进程的物理内存占用（MB）。iPhone XR 这类 3GB 机型的进程上限约 1.4GB。
static double rb_footprint_mb(void) {
  struct task_vm_info vm;
  mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS)
    return (double)vm.phys_footprint / 1048576.0;
  return 0.0;
}

/// 打内存占用，用来判断是不是被系统 jetsam 杀掉（iPhone XR 只有 3GB）
static void rb_log_footprint(NSString *tag) {
  rb_flog(@"内存%@ footprint=%.0fMB（iPhone XR 可用上限约 1.4GB）", tag, rb_footprint_mb());
}

@interface RbVoicePlugin () <CXCallObserverDelegate>
- (void)handleFloats:(const float *)src frames:(int)frames;
- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup;
- (void)teardownEngineKeepModel;
- (BOOL)startInlineEngine;
- (BOOL)liveSwitchVoice:(NSString *)voice;
- (void)pushInlineOutput:(const float *)src count:(int)n;
- (void)pushInlinePassthrough:(const float *)src count:(int)n;
- (int)popInlineOutput:(int16_t *)dst count:(int)n;
- (void)vpioHandleCapture:(const float *)pcm frames:(UInt32)frames;
- (void)vpioHandleRender:(float *)pcm frames:(UInt32)frames;
// v5.0.18：同步 4.0.56 —— B 端通话态近距离熄屏
- (void)prox_setWant:(BOOL)on;
- (void)prox_applyState:(BOOL)near;
- (void)prox_blank:(BOOL)near;
- (void)vpioStopInternal;
- (void)warmupEngine;
- (void)notifyVoiceFallback:(NSString *)reason;
- (void)autoRecoverIfNeeded;
@end

static id rb_zego_engine(void);
static id rb_vpio_zego_param(void);

static int rb_perm_int(void) {
  AVAudioSessionRecordPermission p = [AVAudioSession sharedInstance].recordPermission;
  // 注意：这几个枚举值本身就是四字符码（'grnt'/'deny'/'undt'），
  // 直接 (int) 打到日志里就是 1735552628 这种"垃圾值"，看不出是已授权。
  if (p == AVAudioSessionRecordPermissionGranted) return 2;
  if (p == AVAudioSessionRecordPermissionDenied) return 1;
  return 0;
}

@implementation RbVoicePlugin {
  FlutterMethodChannel *_channel;
  AVAudioEngine *_engine;
  rb_wsola *_shifter;
  BOOL _running;
  BOOL _loggedFirstBuf;
  double _pitch;
  int16_t *_in16;
  int16_t *_out16;
  float *_nsBuf;        // 降噪后的浮点帧，WSOLA / MeanVC2 共用
  rb_ns *_ns;           // 降噪上下文：升调会把底噪一起抬起来，必须先在源头压掉
  int _nsOn;
  int _nsLevel;
  int _cap;
  int _sampleRate;

  // ---- MeanVC2 端侧变声（音色 id 以 mv_ 开头时走这条，120ms 流式块）----
  rb_meanvc2 *_mv2;
  BOOL _mv2Ready;
  /// 预灌完成标记：没攒够缓冲前只喂不吃，避免一上来就断
  BOOL _mv2Primed;
  /// 上次打性能日志时的块数，每 128 块（约 3.3 秒）打一次
  int _mv2LoggedBlocks;
  /// 运行期增益覆盖（0=用模型自带的：16k 1.30 / 24k 1.10）
  float _mv2Gain;
  /// 采集电平累计（每 3 秒结算一次）
  double _inSumSq;
  int _inN;
  /// MeanVC2 输出电平累计（跟着 3.3 秒那行一起结算）
  double _outSumSq;
  int _outN;
  /// MeanVC2 输入电平归一增益（慢速，约 2 秒时间常数）
  double _agcGain;
  /// 是否启用系统 VPIO（AEC）。关掉就等于放弃回声消除，但能换回正常播放。
  BOOL _vpioWanted;

  // ---- 耳返：把处理完(变声后)的 PCM 直接在本机播出来 ----
  AVAudioPlayerNode *_selfPlayer;   // 自己的变声结果（只有开耳返时才挂）
  AVAudioPlayer *_probePlayer;      // 自检音：独立播放器，不依赖采集引擎
  AVAudioFormat *_playFmt;
  BOOL _sidetoneOn;
  float _sidetoneVolume;
  int _sidPending;                 // 已排进播放器还没播完的帧数，用来兜住积压
  dispatch_source_t _sessionWatch;  // 会话看门狗：别人把会话切走就抢回来
  int _engineRestartFails;          // 引擎连续拉不起来次数（超过就整体重建）
  NSTimeInterval _lastRepairAt;     // 上次抢回会话的时间（做指数退避）
  int _sessionFixCount;
  NSString *_voice;
  // ---- v5.0.18：B 端近距离熄屏（同步 4.0.56，原生电话同款：贴脸黑屏、抬手亮屏）----
  BOOL _proxWant;              // Dart 侧期望状态：只有通话态为 YES
  BOOL _proxObservers;         // 通知是否已挂
  UIView *_proxCover;          // 兜底黑幕：系统没接管熄屏时用它盖住并压亮度
  CGFloat _proxSavedBrightness;
  BOOL _proxDimmed;
  NSString *_modelsDir;
  dispatch_queue_t _workQueue;
  dispatch_queue_t _engineQueue;
  dispatch_queue_t _pcmQueue;      // PCM 回传专用队列：绝不走主线程，UI 一卡音频就积压
  float *_pend;
  int _pendN;
  int _pendCap;
  BOOL _busy;
  int _pendDropped;
  int _flushCount;                   // 短句补尾次数
  CFTimeInterval _lastInTime;      // 最后一次收到麦克风数据的时刻
  double _workMsTotal;   // 累计推理耗时，用于算 RTF
  int _workBlocks;
  // ---- 诊断：v2.3 起每 3 秒打一行，明天真机直接看 voice.log 定位 ----
  double _wsolaMsTotal;
  int _wsolaBlocks;
  double _wsolaMaxMs;

  // ---- v20 inline 模式：不建 AVAudioEngine，直接在 Zego 采集回调里换数据 ----
  BOOL _inline;          // YES = 变声挂在 Zego 采集回调上，本机不开第二套音频 IO
  float *_zRing;         // 变声结果的环形缓冲（48k 单声道 float）
  int _zCap;             // 环容量（样本）
  int _zRead;
  int _zCount;
  int _zDelay;           // 目标延迟样本数：靠它把"生产慢一拍"吃掉，保证不断音
  int _zUnderrun;        // 欠载插入的静音样本数
  float *_zIn;           // 回调里的输入临时缓冲（float）
  int16_t *_zOut;        // 回调里的输出临时缓冲
  float *_zIn48;         // 对齐到 48k 后的输入（回调采样率不是 48k 时用）
  int16_t *_zOut48;      // 处理完的 48k 结果，再折算回回调采样率
  double _zResPhase;     // 非整数倍换算的相位
  double _zOutGain;      // 变声输出电平归一目标增益（块级）
  double _zOutGainSm;    // 逐样本平滑后的实际增益（防止增益台阶变成"电流声"）
  // v32：输入能量门控。真机日志（B 端 iPhone XR / v21）证明：采集电平 -58 dBFS
  // （几乎静音）时 MeanVC2 输出仍有 -43 dBFS，再叠上 3.5 倍归一增益，推给 Zego 的
  // 能量被记成"上行声浪 43.7" —— 对方听到的就是变声器自己在喘气/沙沙电流。
  double _zInRmsSm;      // 输入原始 RMS（乘输入增益之前）的平滑值
  double _zGateSm;       // 逐样本平滑后的门值 0~1
  double _zLastGateLog;  // 上次打门控日志的时刻（秒）
  float _zPrevTail;      // 上一次输出的最后一个样本，用于 underrun 淡出/淡入
  // ================= v5.0.22：断流不再补零 =================
  // 旧写法：断流时 5ms 淡出、其余样本写 0。淡出本身没错，错在"0"——
  // 零是波形里最硬的落差，每断一次就是一声"啪"。现在改成 PLC：
  // 尾音按 20ms 衰 -20dB、之后按 tau≈0.5s 慢衰，再叠 -58dB 低通舒适噪声。
  // 听觉上从"啪"变成"轻微发闷"，而且恢复时能从 PLC 尾音平滑续上。
  float _zPlcAmp;        // PLC 当前振幅（起始值 = 上一块最后一个样本）
  float _zPlcNoise;      // PLC 噪声的一阶低通状态
  uint32_t _zPlcRng;     // 伪随机源（xorshift32），无分配、无锁，可跑在音频线程
  int _zPlcSamples;      // 本通累计 PLC 填充样本数
  int _zPlcEvents;       // 本通 PLC 填充次数
  int _zShortReads;      // 半块读取：只读到一部分、尾巴由 PLC 补的次数
  int _zGapPads;         // 预留：写入侧补洞曾是候选方案，仿真证明"迟到块"被误补会让时轴拉长
                         // 、跳变峰反而升到 1.31，已停用。日志里恒 0 即证明这条路径没被走进。
  int _zLateBlocks;      // 迟到块：推理产出间隔明显超过名义块长的次数
  double _zLastPushAt;   // 上一块入环时刻（秒），用于判定"迟到"

  // 每秒自检：硬补零必须恒为 0；接缝处二阶差分峰 <0.5 才算真的没有"咔"
  int _zHardZeros;       // 本通写入的补零样本数（新实现永不写零，恒为 0 即证明没有补零路径）
  float _zJumpMax;       // 本报告窗口内 |x[n]-x[n-1]| 的最大值（单样本跳变，咔的另一个指纹）
  float _zPeakMax;       // 本报告窗口内 |x[n]-2x[n-1]+x[n-2]| 的最大值
  float _zPeakX1, _zPeakX2;
  double _zLastSelfCheckAt;
  /// v5.0.16：变速消费控制器（见 rb_asrc.h）。用 ±0.8% 的读取速率差把水位稳在
  /// 目标上，取代"丢样本 / 填静音"两种会产生接缝的纠偏方式。
  rb_asrc_t _zAsrc;
  BOOL _zWasUnderrun;    // 上一块是不是断流（用来做淡入）
  int _zUnderrunEvents;  // 断流次数（不是样本数），用来自适应加延迟
  int _zUnderrunSeen;    // 上一次已处理到的断流次数（原来是 static，会跨通话串味）
  int _zDelayBase;       // 本路由下的目标延迟（自适应加长前的基准），降回来用
  int _zTrimPending;     // 延迟线回落后待从环形缓冲头部真实丢掉的样本数（否则只是改了变量，实际延迟不降）
  int _zOverflowDrops;   // 推理恢复后输出快于实时，环形缓冲积压超过延迟线目标而被丢掉的样本数（诊断）
  double _zLastUnderrunAt; // 最近一次真断流的时刻（秒），6 秒无断流就回落
  // v4.0.40/5.0.2：长通话遥测（每 3 秒一行，排查"越打越差"是热降频还是积压）
  double _teleLastAt;    // 上次遥测日志时刻
  double _teleCallStart; // 本通变声引擎开始时刻
  double _teleMsSum;     // 本遥测周期内推理耗时累计(ms)
  int _teleBlocks;       // 本遥测周期内推理块数
  NSRecursiveLock *_engLock; // 只锁"引擎生命周期"，推理期间不堵 Zego 采集回调
  // v5.0.20：第三方通话（运营商来电 / 其他 VoIP）检测。
  // 我们不是 CallKit 通话，系统遇到真实来电只会把会话中断，不会给我们发"被保持"的通知，
  // 所以这里自己观察 CXCallObserver + AVAudioSession 中断，把事件推给 Dart 侧收尾。
  CXCallObserver *_callObserver;
  BOOL _carrierCallAnswered;   // 观察到的运营商通话是否已接通（来电被拒则一直是 NO）
  BOOL _lastInterruptBegan;
  int _interruptCount;
  BOOL _zRouteObserverOn;
  int _zCallbacks;       // 回调次数，用于首帧/异常日志
  int _zLastSampleRate;  // 上次回调的采样率，变了就报一次
  int _zLastChannel;     // 上次回调的声道数
  BOOL _zLoggedFirstOut;
  BOOL _zPrimed;         // 延迟线已预缓冲完成；NO 时先攒够 _zDelay 再出声
  /// 回调采样率/声道变化时置位，由推理线程在下一块前复位引擎重采样与输出环，
  /// 避免在实时音频线程里抢 _engLock 被一次 100ms+ 的推理卡住。
  BOOL _zNeedEngineReset;
  /// 本通是否已经记录过 MeanVC2 运行期失效并降级原声直通，避免刷日志。
  BOOL _zLoggedMv2Fallback;
  /// v5.0.5：本通自愈次数（ONNX 报错后 reset 成功的次数），遥测里带出来。
  int _mv2HealCount;
  /// v5.0.6：允许 switchVoice 在通话运行中做销毁+重载。
  /// 只由 liveSwitchVoice 的慢路径（引擎已失效）临时打开。
  BOOL _allowReloadWhileRunning;
  /// v5.0.6：通话中引擎失效后的自动重建（退避 5/30/120s，最多 3 次）
  int _autoRecoverTries;
  double _autoRecoverNextAt;
  BOOL _autoRecoverring;
  /// v5.0.5：软余量（样本数）。断流后重新预缓冲时多攒 60ms 放在这里。
  /// 原来是"攒够 _zDelay+n 立刻出声"，出声瞬间余量为 0，任何 10~20ms 抖动
  /// 立刻再次穿仓 —— 真机日志里 3 秒内连报 8 次断流、延迟 60→240ms 就是这么来的。
  /// 有这层余量，抖动先吃它、不穿仓；连续 3 秒没断流后每 0.5 秒只还 3.3ms，
  /// 一路平缓退回目标延迟（一次丢太多会在接缝处"咔"一声）。
  int _zCushion;
  /// 上一次还余量的时刻
  double _zCushionAt;
  /// v5.0.7：上次成功回落延迟线时的断流次数。回落条件从"6 秒零断流"改成
  /// "3 秒内新增断流 ≤2 次"，否则真机每秒断 2 次时 6 秒窗口永远等不到，
  /// 延迟线一路顶格到 140ms 整通不下来（5.0.6 XR 日志实测 314 次断流）。
  int _zUnderrunMark;
  /// v5.0.7：遥测用溢丢样本数与采样时刻，折算"溢丢样本/秒"（时钟漂移量）。
  int _zOverflowMark;
  double _zOverflowMarkAt;
  /// 免提（扬声器）状态。会话看门狗纠正 category 时 setCategory 会隐式清掉
  /// output override（iOS 行为），纠正后按此状态重新切回扬声器，避免免提失效。
  BOOL _speakerOn;

  // ---- v5.0：A 端自建 VPIO 全双工链路（AudioUnit VoiceProcessingIO + ZEGO 自定义采集/渲染）----
  RbVpioEngine *_vpio;
  BOOL _vpioOn;
  float _vpioPlayGain;        // 播放数字增益（远端 B 的语音），默认 1.0
  int16_t *_vpioCap16;        // 采集转 int16 的临时缓冲（实时线程用，预分配）
  int _vpioCap16Cap;
  int16_t *_vpioRen16;        // 拉取远端 PCM 的临时缓冲（实时线程用，预分配）
  int _vpioRen16Cap;
  long _vpioCapCallbacks;
  long _vpioRenCallbacks;
  long _vpioCapBytes;         // 累计送给 ZEGO 的采集字节数（诊断）
  long _vpioRenZero;          // 拉回全 0（没音频）的帧数（诊断）
  float _vpioSnapGain;        // 实时线程快照，给 _engineQueue 打日志用
  CFTimeInterval _vpioLastStatsAt;
  volatile BOOL _vpioStatsDue;
  /// v5.0.5：渲染断流平滑用（上一帧最后一个输出样本 / 上一帧是否整帧静音）
  float _vpioLastOut;
  BOOL _vpioWasSilent;

  // ---- v5.0.15 诊断版：渲染链路计数 + 可切换开关 ----
  int _vpioDiagFadeFrames;      // 断流渐变帧数（0=关渐变），默认 240（5ms@48k）
  BOOL _vpioDiagLimit;          // 软限幅开关，默认开
  BOOL _vpioDiagRepeat;         // 断流时用上一帧尾部衰减代替渐变到零，默认关
  int _vpioDiagZeroRun;         // 当前连续全零帧数
  int _vpioDiagZeroRunMax;      // 本次通话最长连续全零帧数
  BOOL _vpioDiagInZero;         // 是否处在连续全零段内
  long _vpioDiagZeroRuns;       // 断流段数（连续全零算一段）
  long _vpioDiagZeroFrames;     // 累计全零帧数
  long _vpioDiagJumpCount;      // 接缝跳变次数（首样本与上帧末样本差 > 0.25）
  long _vpioDiagHugeJump;       // 接缝跳变 > 0.6 的次数（听着像"啪"）
  double _vpioDiagLastCbAt;     // 上次渲染回调时刻
  double _vpioDiagGapMaxMs;
  double _vpioDiagGapMinMs;
  double _vpioDiagGapSumMs;
  long _vpioDiagGapN;
  long _vpioDiagFrames;         // 累计渲染帧数
  float _vpioDiagPeak;          // 渲染峰值（0~1）
  long _vpioDiagRenOddFrame;    // 渲染回调帧数 != 480 的次数
  long _vpioDiagCapOddFrame;    // 采集回调帧数 != 480 的次数
  double _vpioDiagCapGapMaxMs;  // 采集回调最大间隔
  double _vpioDiagCapLastAt;
  float _vpioDiagLastFrame[1024]; // 上一帧非静音输出（断流重复帧用）
  int _vpioDiagLastFrameN;
  // 启动时生效的两档
  double _vpioDiagIoSeconds;
  BOOL _vpioDiagBypassVp;
  int _vpioDiagProfile;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"rb_voice"
                                  binaryMessenger:[registrar messenger]];
  RbVoicePlugin *instance = [[RbVoicePlugin alloc] init];
  instance->_channel = channel;
  instance->_pitch = 8.0;
  instance->_voice = @"";
  instance->_nsOn = 1;      // 默认开降噪
  instance->_nsLevel = 1;
  instance->_engLock = [[NSRecursiveLock alloc] init];
  instance->_vpioPlayGain = 1.0f;
  // v5.0.15 诊断版：默认值等价 v5.0.14 行为（profile 1），不影响正常通话
  instance->_vpioDiagProfile = 1;
  instance->_vpioDiagFadeFrames = 240;   // 5ms @48k
  instance->_vpioDiagLimit = YES;
  instance->_vpioDiagRepeat = NO;
  instance->_vpioDiagIoSeconds = 0.01;
  instance->_vpioDiagBypassVp = NO;
  // 推理必须跑在性能核：默认 QoS 的串行队列在 A12 上会被调度到能效核，
  // 真机日志里单块 24~35ms、峰值 330ms，RTF 直接 1.3~1.7。
  dispatch_queue_attr_t workAttr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  instance->_workQueue = dispatch_queue_create("rb_voice.work", workAttr);
  instance->_engineQueue = dispatch_queue_create("rb_voice.engine", DISPATCH_QUEUE_SERIAL);
  instance->_pcmQueue = dispatch_queue_create("rb_voice.pcm", DISPATCH_QUEUE_SERIAL);
  NSSetUncaughtExceptionHandler(&rb_uncaught_handler);
  // 路由监听：蓝牙/有线耳机插拔会换时钟域和采样率，必须知道，
  // 否则旧缓冲的数据和新路的数据拼在一起，接缝处必爆音。
  [[NSNotificationCenter defaultCenter] addObserver:instance
                                           selector:@selector(rb_onRouteChange:)
                                               name:AVAudioSessionRouteChangeNotification
                                             object:nil];
  instance->_zRouteObserverOn = YES;
  // 第三方通话检测：CXCallObserver 能拿到"运营商来电/接通/挂断"，
  // 配合 AVAudioSession 中断通知一起判定（CXCallObserver 是公开框架，不需要 CallKit 权限）。
  instance->_callObserver = [[CXCallObserver alloc] init];
  [instance->_callObserver setDelegate:instance queue:dispatch_get_main_queue()];
  [[NSNotificationCenter defaultCenter] addObserver:instance
                                           selector:@selector(rb_onSessionInterrupt:)
                                               name:AVAudioSessionInterruptionNotification
                                             object:nil];
  rb_flog(@"=== 插件注册 pid=%d ===", (int)getpid());
  rb_log_footprint(@"启动");
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"log"]) {
    rb_flog(@"[Dart] %@", [call.arguments description]);
    result(nil);
  } else if ([call.method isEqualToString:@"logSession"]) {
    AVAudioSession *ses = [AVAudioSession sharedInstance];
    AVAudioSessionRouteDescription *rd = [ses currentRoute];
    NSMutableString *outs = [NSMutableString string];
    for (AVAudioSessionPortDescription *p in rd.outputs) {
      [outs appendFormat:@"%@(%@) ", p.portType, p.portName];
    }
    rb_flog(@"%@ 音频会话 category=%@ mode=%@ 采样率=%.0f 输出音量=%.2f 路由=[%@]",
            [call.arguments description] ?: @"",
            ses.category, ses.mode, ses.sampleRate, ses.outputVolume, outs);
    result(nil);
  } else if ([call.method isEqualToString:@"logFootprint"]) {
    rb_log_footprint([call.arguments description] ?: @"手动");
    result(nil);
  } else if ([call.method isEqualToString:@"enable"]) {
    rb_flog(@"enable 调用 参数=%@", call.arguments);
    NSNumber *pitch = nil;
    NSString *voice = nil;
    NSNumber *wantInline = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
      voice = ((NSDictionary *)call.arguments)[@"voice"];
      wantInline = ((NSDictionary *)call.arguments)[@"inline"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    if ([voice isKindOfClass:[NSString class]]) _voice = [voice copy];
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"enable：本机不支持端侧变声，不启采集引擎，直接返回 0（Dart 侧走 Zego 自带麦）");
      result(@(0));
      return;
    }
    BOOL inlineMode = wantInline ? wantInline.boolValue : NO;
    // 起引擎绝不能占着主线程：VPIO 的 setVoiceProcessingEnabled 内部会走
    // AVFCapture 的全局设备注册锁，和 Zego 的音频/设备枚举撞上会主线程死锁，
    // 表现就是接听瞬间被系统 watchdog 杀掉（闪退）
    dispatch_async(_engineQueue, ^{
      BOOL ok = inlineMode ? [self startInlineEngine] : [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setPitch"]) {
    NSNumber *pitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    dispatch_async(_engineQueue, ^{
      if (self->_shifter) {
        rb_wsola_set_pitch(self->_shifter, (float)self->_pitch);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setVoice"]) {
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    // 通话中（inline 运行中）：不重建 103MB ONNX 会话，只热切 1KB 声纹。
    if (_inline && _running) {
      if (voice.length == 0 || ![voice hasPrefix:@"mv_"]) {
        rb_flog(@"通话中切音色拒绝：只支持 MeanVC2 音色之间热切（收到 %@）",
                voice.length ? voice : @"原声");
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
        return;
      }
      // 只等当前一个推理块（约 20~30ms）跑完，在推理线程的锁边界替换 spk，
      // 不碰原生采集线程，也不销毁模型。
      dispatch_async(_workQueue, ^{
        BOOL ok = [self liveSwitchVoice:voice];
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@(ok ? 1 : 0));
        });
      });
      return;
    }
    // 非通话中切音色要编译/装载模型，放后台队列，别卡主线程
    dispatch_async(_workQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(self->_mv2Ready ? @1 : @0);
      });
    });
  } else if ([call.method isEqualToString:@"meanvcAvailable"]) {
    result(@(rb_meanvc2_platform_supported() ? 1 : 0));
  } else if ([call.method isEqualToString:@"preload"]) {
    // 进页面/选音色时就把模型编译好，接听那一刻直接开采集出声，不再现编译
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    // 通话中绝不切模型：switchVoice 会销毁正在喂音频的上下文并重新装载 103MB，
    // 轻则当下换音色/断音，重则音频线程拿到半初始化状态。此处直接忽略，
    // 下一通 prewarm/enable 会按新的 Globals.voiceModel 装载。
    if (_inline && _running && ![(voice ?: @"") isEqualToString:(_voice ?: @"")]) {
      rb_flog(@"preload：通话中忽略切换音色 %@（当前 %@），下一通生效",
              voice.length ? voice : @"原声", _voice.length ? _voice : @"原声");
      result(@0);
      return;
    }
    dispatch_async(_workQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(self->_mv2Ready ? @1 : @0);
      });
    });
  } else if ([call.method isEqualToString:@"setDenoise"]) {
    NSNumber *on = nil;
    NSNumber *level = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      level = ((NSDictionary *)call.arguments)[@"level"];
    }
    if (on) _nsOn = on.intValue > 0 ? 1 : 0;
    if (level) {
      int lv = level.intValue;
      if (lv < 0) lv = 0;
      if (lv > 2) lv = 2;
      _nsLevel = lv;
    }
    dispatch_async(_engineQueue, ^{
      if (self->_ns) {
        rb_ns_set_enabled(self->_ns, self->_nsOn);
        rb_ns_set_level(self->_ns, self->_nsLevel);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setSpeaker"]) {
    // v40：免提按钮。Zego 的 setAudioRouteToSpeaker 在本 App 的原生会话
    // （PlayAndRecord/VoiceChat + 自己的 override）里会被覆盖，这里直接对
    // 共享 AVAudioSession 做 PortOverride，开=扬声器，关=回到听筒。
    BOOL on = NO;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      id v = ((NSDictionary *)call.arguments)[@"on"];
      if ([v isKindOfClass:[NSNumber class]]) on = [v boolValue];
    }
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *spErr = nil;
    // 修复免提卡顿：回铃音（audioplayers）会把共享会话设成 Playback，此时
    // overrideOutputAudioPort 会返回 -50（paramErr），免提切不动、路由反复抖动，
    // 通话就表现为卡顿/听不清。这里先幂等把 category 改成 PlayAndRecord/VoiceChat
    // （只 setCategory、不 setActive——iOS 12 会话归 Zego 管，setActive 会拆 Zego 输出单元）。
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
      NSError *catErr = nil;
      [session setCategory:AVAudioSessionCategoryPlayAndRecord
                     mode:AVAudioSessionModeVoiceChat
                  options:AVAudioSessionCategoryOptionAllowBluetooth
                    error:&catErr];
      if (catErr) rb_flog(@"免提前修正 category 失败: %@", catErr.localizedDescription);
    }
    AVAudioSessionPortOverride ov = on ? AVAudioSessionPortOverrideSpeaker
                                       : AVAudioSessionPortOverrideNone;
    [session overrideOutputAudioPort:ov error:&spErr];
    if (_vpio) [_vpio setSpeaker:on]; // v5.0：VPIO 运行中同步扬声器路由
    _speakerOn = on; // 记住免提状态，会话看门狗纠正 category 后据此恢复
    rb_flog(@"免提=%@ 路由=%@ %@", on ? @"开(扬声器)" : @"关(听筒)",
            [self routeDescription], spErr ? spErr.localizedDescription : @"");
    result(@(spErr == nil));
  } else if ([call.method isEqualToString:@"vpioStart"]) {
    // v5.0：A 端起自建 VPIO（VoiceProcessingIO）全双工采集+播放。
    // - 采集：VPIO input bus(1)（已过系统 AEC/NS/AGC）→ sendCustomAudioCapturePCMData 上行；
    // - 播放：fetchCustomAudioRenderPCMData 拉 ZEGO 远端音频 → VPIO output bus(0)；
    //   VPIO 的 AEC 参考信号就是这份播放 PCM，单 IO 全双工，彻底取代 ZEGO 软件 AEC。
    float gain = 1.0f;
    BOOL agc = YES;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      NSDictionary *a = (NSDictionary *)call.arguments;
      if ([a[@"playGain"] isKindOfClass:[NSNumber class]]) gain = [a[@"playGain"] floatValue];
      if ([a[@"agc"] isKindOfClass:[NSNumber class]]) agc = [a[@"agc"] boolValue];
    }
    if (gain < 0.2f) gain = 0.2f;
    if (gain > 2.0f) gain = 2.0f;
    __weak RbVoicePlugin *weakSelf = self;
    dispatch_async(_engineQueue, ^{
      RbVoicePlugin *st = weakSelf;
      if (!st) { dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); }); return; }
      if (st->_vpioOn && st->_vpio) {
        st->_vpioPlayGain = gain;
        [st->_vpio setAGCEnabled:agc];
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(1)); });
        return;
      }
      st->_vpioPlayGain = gain;
      RbVpioEngine *eng = [[RbVpioEngine alloc] init];
      eng.captureBlock = ^(const float *pcm, UInt32 frames) {
        RbVoicePlugin *s2 = weakSelf;
        if (s2) [s2 vpioHandleCapture:pcm frames:frames];
      };
      eng.renderBlock = ^(float *pcm, UInt32 frames) {
        RbVoicePlugin *s2 = weakSelf;
        if (s2) [s2 vpioHandleRender:pcm frames:frames];
      };
      [eng setAGCEnabled:agc];
      if (st->_speakerOn) [eng setSpeaker:YES];
      // v5.0.15 诊断：这两档只在启动时生效（IO 缓冲时长 / 旁路系统语音处理）
      eng.ioBufferSeconds = st->_vpioDiagIoSeconds;
      eng.bypassVoiceProcessing = st->_vpioDiagBypassVp;
      NSError *e = nil;
      BOOL ok = [eng start:&e];
      if (!ok) {
        rb_flog(@"vpioStart 失败：%@", e ? e.localizedDescription : @"unknown");
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
        return;
      }
      rb_vpio_zego_set_rate(eng.sampleRate);
      st->_vpio = eng;
      st->_vpioOn = YES;
      st->_vpioStatsDue = NO;
      st->_vpioCapCallbacks = 0;
      st->_vpioRenCallbacks = 0;
      st->_vpioRenZero = 0;
      st->_vpioLastOut = 0.0f;
      st->_vpioWasSilent = NO;
      st->_vpioCapBytes = 0;
      // v5.0.15 诊断计数清零（每通电话重新统计）
      st->_vpioDiagZeroRun = 0;
      st->_vpioDiagZeroRunMax = 0;
      st->_vpioDiagInZero = NO;
      st->_vpioDiagZeroRuns = 0;
      st->_vpioDiagZeroFrames = 0;
      st->_vpioDiagJumpCount = 0;
      st->_vpioDiagHugeJump = 0;
      st->_vpioDiagLastCbAt = 0.0;
      st->_vpioDiagGapMaxMs = 0.0;
      st->_vpioDiagGapMinMs = 0.0;
      st->_vpioDiagGapSumMs = 0.0;
      st->_vpioDiagGapN = 0;
      st->_vpioDiagFrames = 0;
      st->_vpioDiagPeak = 0.0f;
      st->_vpioDiagRenOddFrame = 0;
      st->_vpioDiagCapOddFrame = 0;
      st->_vpioDiagCapGapMaxMs = 0.0;
      st->_vpioDiagCapLastAt = 0.0;
      st->_vpioDiagLastFrameN = 0;
      st->_running = YES; // 让会话看门狗维持 PlayAndRecord
      [st startSessionWatch];
      rb_flog(@"vpioStart ok 采样率=%.0f 增益=%.2f AGC=%d 路由=%@ 诊断档=%d IO=%.0fms 旁路VP=%d",
              eng.sampleRate, gain, agc ? 1 : 0, [st routeDescription],
              st->_vpioDiagProfile, st->_vpioDiagIoSeconds * 1000.0,
              st->_vpioDiagBypassVp ? 1 : 0);
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(1)); });
    });
  } else if ([call.method isEqualToString:@"vpioStop"]) {
    __weak RbVoicePlugin *weakSelf = self;
    dispatch_async(_engineQueue, ^{
      RbVoicePlugin *st = weakSelf;
      if (st) [st vpioStopInternal];
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"vpioSetGain"]) {
    float g = 1.0f;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      NSNumber *v = ((NSDictionary *)call.arguments)[@"playGain"];
      if ([v isKindOfClass:[NSNumber class]]) g = v.floatValue;
    }
    if (g < 0.2f) g = 0.2f;
    if (g > 2.0f) g = 2.0f;
    _vpioPlayGain = g;
    rb_flog(@"vpio 播放增益=%.2f", g);
    result(nil);
  } else if ([call.method isEqualToString:@"vpioDiag"]) {
    // v5.0.15 诊断版：真机对照实验开关。Dart 侧拨 *80x 调到这里。
    //  1 = 基线（= v5.0.14：渐变 5ms / 限幅开 / IO 10ms / 不旁路）
    //  2 = 关断流渐变（裸输出，验证渐变本身是否在制造"咔"）
    //  3 = 关软限幅（验证增益 1.5 时削波是不是元凶）
    //  4 = IO 20ms（下次通话生效，验证欠载）
    //  5 = 旁路系统语音处理（下次通话生效，只在听筒下测，验证 AEC/NLP 音乐噪声）
    //  6 = 断流用上一帧衰减代替硬静音
    //  7 = 关 AGC（下次通话生效）
    int profile = 1;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      NSNumber *p = ((NSDictionary *)call.arguments)[@"profile"];
      if ([p isKindOfClass:[NSNumber class]]) profile = p.intValue;
    }
    if (profile < 1 || profile > 7) profile = 1;
    _vpioDiagProfile = profile;
    // 先全部回到基线，再按档位覆盖
    _vpioDiagFadeFrames = 240;
    _vpioDiagLimit = YES;
    _vpioDiagRepeat = NO;
    _vpioDiagIoSeconds = 0.01;
    _vpioDiagBypassVp = NO;
    switch (profile) {
      case 2: _vpioDiagFadeFrames = 0; break;
      case 3: _vpioDiagLimit = NO; break;
      case 4: _vpioDiagIoSeconds = 0.02; break;
      case 5: _vpioDiagBypassVp = YES; break;
      case 6: _vpioDiagRepeat = YES; break;
      default: break;
    }
    rb_flog(@"诊断档=%d 渐变=%d帧 限幅=%d 重复帧=%d IO=%.0fms 旁路VP=%d（IO/旁路在下一通生效）",
            profile, _vpioDiagFadeFrames, _vpioDiagLimit ? 1 : 0,
            _vpioDiagRepeat ? 1 : 0, _vpioDiagIoSeconds * 1000.0,
            _vpioDiagBypassVp ? 1 : 0);
    result(@(profile));
  } else if ([call.method isEqualToString:@"vpioInfo"]) {
    result(@{@"running": @(_vpioOn), @"sampleRate": @(_vpio ? _vpio.sampleRate : 0),
             @"capCallbacks": @(_vpioCapCallbacks), @"renCallbacks": @(_vpioRenCallbacks),
             @"renZero": @(_vpioRenZero)});
  } else if ([call.method isEqualToString:@"sidecarStart"]) {
    // B 端：把采集 PCM 旁路到同 WiFi 的 PC 变声服务器（LSV1 UDP，与 pc-server 6.0 同协议）
    NSString *ip = @"";
    NSNumber *port = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      NSDictionary *a = (NSDictionary *)call.arguments;
      ip = a[@"ip"] ? [a[@"ip"] description] : @"";
      port = a[@"port"];
    }
    int rc = rb_sidecar_start(ip.UTF8String, port ? port.intValue : 0);
    rb_flog(@"本地变声服务器：连接 %@:%d → %@", ip, port ? port.intValue : 0,
            rc == 0 ? @"已启动" : [NSString stringWithFormat:@"失败(%d)", rc]);
    result(@(rc));
  } else if ([call.method isEqualToString:@"sidecarStop"]) {
    rb_sidecar_stop();
    rb_flog(@"本地变声服务器：已停止");
    result(nil);
  } else if ([call.method isEqualToString:@"sidecarStatus"]) {
    long tx = 0, rx = 0, drop = 0;
    int bufMs = 0;
    rb_sidecar_stats(&tx, &rx, &drop, &bufMs);
    result(@{@"active": @(rb_sidecar_active() ? 1 : 0), @"tx": @(tx), @"rx": @(rx),
             @"drop": @(drop), @"bufMs": @(bufMs)});
  } else if ([call.method isEqualToString:@"setGain"]) {
    // 真机上调音量用：不用重编，Dart 侧 RbVoice.setGain 直接生效。
    // 合法区间与 UI / Dart 持久化一致（0.6~2.4），超界忽略。
    NSNumber *g = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      g = ((NSDictionary *)call.arguments)[@"gain"];
    }
    if (g && g.floatValue >= 0.6f && g.floatValue <= 2.4f) {
      _mv2Gain = g.floatValue;
      [_engLock lock];
      if (_mv2) rb_meanvc2_set_gain(_mv2, _mv2Gain);
      [_engLock unlock];
      rb_flog(@"MeanVC2 增益设为 %.2f", _mv2Gain);
    }
    result(nil);
  } else if ([call.method isEqualToString:@"playProbe"]) {
    [self playProbe];
    result(nil);
  } else if ([call.method isEqualToString:@"reassertSession"]) {
    // 本机不跑自己的采集（iOS 12）时，会话完全归 Zego 管，这里不能插手：
    // 一 setActive 就把 Zego 的输出单元拆了。
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"reassertSession 跳过：本机不是端侧变声平台，会话归 Zego 管");
      result(nil);
      return;
    }
    // 停铃声/第三方播放器刚把会话关掉时立刻抢回来，比等看门狗快一秒
    dispatch_async(_engineQueue, ^{
      [self applySessionCategory:YES];
      if (self->_engine && !self->_engine.isRunning) {
        NSError *e = nil;
        [self->_engine startAndReturnError:&e];
        if (self->_sidetoneOn && self->_selfPlayer) {
          @try { [self->_selfPlayer play]; } @catch (NSException *e) {}
        }
      }
      rb_flog(@"reassertSession：category=%@ 路由=%@ 采样率=%.0f",
              [AVAudioSession sharedInstance].category, [self routeDescription],
              [AVAudioSession sharedInstance].sampleRate);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"setSidetone"]) {
    NSNumber *on = nil;
    NSNumber *vol = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      vol = ((NSDictionary *)call.arguments)[@"volume"];
    }
    if (on) _sidetoneOn = on.boolValue;
    if ([vol isKindOfClass:[NSNumber class]]) {
      float v = vol.floatValue;
      if (v < 0) v = 0;
      if (v > 1.5f) v = 1.5f;
      _sidetoneVolume = v;
    }
    __weak RbVoicePlugin *weakSelf = self;
    dispatch_async(_engineQueue, ^{
      RbVoicePlugin *st = weakSelf;
      if (!st) { dispatch_async(dispatch_get_main_queue(), ^{ result(nil); }); return; }
      if (st->_sidetoneOn) {
        if (st->_engine && st->_running) {
          @synchronized(st) {
          if (!st->_selfPlayer && st->_playFmt) {
            st->_selfPlayer = [[AVAudioPlayerNode alloc] init];
            @try {
              [st->_engine attachNode:st->_selfPlayer];
              [st->_engine connect:st->_selfPlayer
                                to:st->_engine.mainMixerNode
                            format:st->_playFmt];
            } @catch (NSException *e) {
              rb_flog(@"耳返挂载失败：%@", e.reason);
              st->_selfPlayer = nil;
            }
          }
          if (st->_selfPlayer) {
            st->_selfPlayer.volume = st->_sidetoneVolume;
            @try {
              if (!st->_selfPlayer.isPlaying) [st->_selfPlayer play];
            } @catch (NSException *e) {
              rb_flog(@"耳返启动失败：%@", e.reason);
            }
          }
          }
        }
      } else if (st->_selfPlayer) {
        @synchronized(st) {
        // 关耳返就把 player 从引擎上摘掉，让引擎退回「只采集」，
        // 把设备的输出通道完整还给 Zego。
        @try { [st->_selfPlayer stop]; } @catch (NSException *e) {}
        @try { [st->_engine disconnectNodeOutput:st->_selfPlayer]; } @catch (NSException *e) {}
        @try { [st->_engine detachNode:st->_selfPlayer]; } @catch (NSException *e) {}
        st->_selfPlayer = nil;
        }
      }
      rb_flog(@"耳返 %@ 音量=%.2f 输出=%d（开着外放容易啸叫，戴耳机最稳）",
              st->_sidetoneOn ? @"开" : @"关", st->_sidetoneVolume,
              st->_selfPlayer ? 1 : 0);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"prewarm"]) {
    // 进通话页先把麦克风引擎（含 VPIO）起好。
    // VPIO 初始化会走 AVFCapture 的全局设备锁，和 Zego 首次枚举设备撞上就是死锁；
    // 提前几秒起好，接听时只做轻量校正，彻底避开这条锁路径。
    // 预热时就要把当前预设的音调带进来：shifter 是按 _pitch 建的，
    // 这里不设就只能用默认 8.0，用户选了别的预设也听不出变化。
    NSNumber *prePitch = nil;
    NSNumber *preVpio = nil;
    NSNumber *preInline = nil;
    NSString *preVoice = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      prePitch = ((NSDictionary *)call.arguments)[@"pitch"];
      preVpio = ((NSDictionary *)call.arguments)[@"vpio"];
      preInline = ((NSDictionary *)call.arguments)[@"inline"];
      preVoice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![preVoice isKindOfClass:[NSString class]]) preVoice = nil;
    if ([prePitch isKindOfClass:[NSNumber class]]) _pitch = prePitch.doubleValue;
    if ([preVpio isKindOfClass:[NSNumber class]]) _vpioWanted = preVpio.boolValue;
    if (!rb_meanvc2_platform_supported()) {
      // 低版本（iOS 12）不再起我们自己的采集引擎。
      // 真机证据：A 端起引擎后，(1) 4800 帧踩爆 WSOLA 缓冲直接 SIGSEGV；
      // (2) 引擎是全双工，占住输出通道，Zego 的远端播放出不来，右侧声浪恒 0.0；
      // (3) checkSession 抢会话时把 AVFAudio 抛出 _engine->IsRunning()，SIGABRT。
      // 这个机型本来就不需要变声，交回 Zego 自带麦克风最稳。
      rb_flog(@"prewarm：本机系统 %@ 不支持端侧变声，本机不启采集引擎（走 Zego 自带麦克风，麦克风权限=%d，2=已允许）",
              [UIDevice currentDevice].systemVersion, rb_perm_int());
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
      return;
    }
    rb_flog(@"prewarm 音调=%.1f 半音 vpio=%d", _pitch, (int)_vpioWanted);
    if (preInline.boolValue) {
      // v20：inline 模式预热只装模型，绝不建 AVAudioEngine。
      // 一旦建了，本机就有第二套音频 IO，Zego 那边立刻收不到对方（v19 已实测）。
      _inline = YES;
      rb_flog(@"prewarm：inline 模式，只预装模型，不启 AVAudioEngine");
      // Dart 的 prewarm 总是带 voice 字段（可能为空串=原声）；只有旧调用方
      // 没传这个键时才沿用当前 _voice。
      NSString *target = preVoice ? [preVoice copy] : _voice;
      dispatch_async(_workQueue, ^{
        [self switchVoice:target];
        [self warmupEngine];
        int ready = self->_mv2Ready ? 1 : 0;
        rb_flog(@"prewarm：inline 模型就绪=%d 音色=%@", ready,
                self->_voice.length ? self->_voice : @"-");
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(48000)); });
      });
      return;
    }
    dispatch_async(_engineQueue, ^{
      BOOL ok = [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setProximity"]) {
    // v5.0.18：同步 4.0.56 —— B 端通话态近距离熄屏。开=贴脸黑屏、抬手亮屏；关=立刻还原屏幕与亮度。
    NSNumber *on = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
    }
    [self prox_setWant:(on ? on.boolValue : NO)];
    result(nil);
  } else if ([call.method isEqualToString:@"audioInfo"]) {
    // 一次性把「能不能录、录出来是什么格式、走哪条路、输出多大」全抖出来。
    // 排查"对方听不到我"时，这几项能直接把人分成两类：没授权 / 授权了但采集坏了。
    AVAudioSession *as = [AVAudioSession sharedInstance];
    AVAudioFormat *inFmt = _engine ? [_engine.inputNode inputFormatForBus:0] : nil;
    result(@{
      @"perm" : @(rb_perm_int()),
      @"category" : as.category ?: @"",
      @"mode" : as.mode ?: @"",
      @"sessionRate" : @((int)as.sampleRate),
      @"route" : [self routeDescription] ?: @"",
      @"volume" : @(as.outputVolume),
      @"engineRunning" : @(_running && _engine.isRunning),
      @"engineRate" : @(inFmt ? (int)inFmt.sampleRate : 0),
      @"voiceReady" : @(_mv2Ready ? 1 : 0),
      @"sidetone" : @(_sidetoneOn ? 1 : 0),
    });
  } else if ([call.method isEqualToString:@"stop"]) {
    dispatch_async(_engineQueue, ^{
      [self stopEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else {
    result(FlutterMethodNotImplemented);
  }
}

// ---------------- v5.0.18：B 端近距离熄屏（同步 4.0.56） ----------------
//
// 原生电话的行为是系统给的：打开 UIDevice.proximityMonitoringEnabled 后，
// 传感器检测到贴近就关背光，离开就自动亮屏，触摸在熄灭期间不生效。
// 但部分系统版本对第三方 App 的熄屏接管不稳定，所以再叠一层兜底：
// 拿到 proximityState==近 的通知后自己盖一块黑幕并把亮度压到 0，
// 离开时撤幕、还原原亮度。两层叠加的结果在 XR(iOS18) 与旧机上都一致。

static UIWindow *rb_prox_key_window(void) {
  UIApplication *app = [UIApplication sharedApplication];
  // iOS 13+ 走 scene，避免用已废弃的 app.windows（新系统上 keyWindow 可能返回 nil）
  if (@available(iOS 13.0, *)) {
    for (UIScene *sc in app.connectedScenes) {
      if (![sc isKindOfClass:[UIWindowScene class]]) continue;
      for (UIWindow *w in ((UIWindowScene *)sc).windows) {
        if (w.isKeyWindow && !w.hidden) return w;
      }
    }
  }
  for (UIWindow *w in app.windows) {
    if (w.isKeyWindow) return w;
  }
  return app.windows.firstObject;
}

- (void)prox_blank:(BOOL)near {
  if (near) {
    UIWindow *w = rb_prox_key_window();
    if (w) {
      if (!_proxCover) {
        _proxCover = [[UIView alloc] initWithFrame:CGRectZero];
        _proxCover.backgroundColor = [UIColor blackColor];
        // 吃掉触摸：熄屏期间不能误碰挂断/换音色，抬手亮屏后自动可操作
        _proxCover.userInteractionEnabled = YES;
      }
      _proxCover.frame = w.bounds;
      _proxCover.autoresizingMask =
          UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
      [w addSubview:_proxCover];
      [w bringSubviewToFront:_proxCover];
    }
    if (!_proxDimmed) {
      _proxSavedBrightness = [UIScreen mainScreen].brightness;
      _proxDimmed = YES;
    }
    [UIScreen mainScreen].brightness = 0.0;
  } else {
    if (_proxCover) {
      [_proxCover removeFromSuperview];
    }
    if (_proxDimmed) {
      [UIScreen mainScreen].brightness = _proxSavedBrightness;
      _proxDimmed = NO;
    }
  }
}

- (void)prox_applyState:(BOOL)near {
  if (!_proxWant) {
    [self prox_blank:NO];
    return;
  }
  [self prox_blank:near];
}

- (void)prox_proximityChanged:(NSNotification *)note {
  BOOL near = [UIDevice currentDevice].proximityState;
  rb_flog(@"B端近距离熄屏 传感器=%@", near ? @"近" : @"远");
  [self prox_applyState:near];
}

- (void)prox_appBackground:(NSNotification *)note {
  // 切后台/来电横幅：先把黑幕和亮度还回去，别让系统界面变暗
  [self prox_blank:NO];
}

- (void)prox_appForeground:(NSNotification *)note {
  [self prox_applyState:[UIDevice currentDevice].proximityState];
}

- (void)prox_setWant:(BOOL)on {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self prox_setWant:on]; });
    return;
  }
  _proxWant = on;
  UIDevice *d = [UIDevice currentDevice];
  NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
  if (on) {
    if (!_proxObservers) {
      _proxObservers = YES;
      [nc addObserver:self selector:@selector(prox_proximityChanged:)
                 name:UIDeviceProximityStateDidChangeNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationDidEnterBackgroundNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationWillResignActiveNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appForeground:)
                 name:UIApplicationWillEnterForegroundNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appForeground:)
                 name:UIApplicationDidBecomeActiveNotification object:nil];
      // 进程被杀前最后一刻也把亮度还回去，避免整机停在最暗
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationWillTerminateNotification object:nil];
    }
    d.proximityMonitoringEnabled = YES;
    rb_flog(@"B端近距离熄屏 开（系统接管=%@）",
            d.isProximityMonitoringEnabled ? @"是" : @"否");
    [self prox_applyState:d.proximityState];
  } else {
    d.proximityMonitoringEnabled = NO;
    if (_proxObservers) {
      _proxObservers = NO;
      [nc removeObserver:self name:UIDeviceProximityStateDidChangeNotification object:nil];
      [nc removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillResignActiveNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillEnterForegroundNotification object:nil];
      [nc removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillTerminateNotification object:nil];
    }
    [self prox_blank:NO];
    rb_flog(@"B端近距离熄屏 关（亮度已还原）");
  }
}

// ---------------- 模型目录与音色切换 ----------------

/// 通话中切音色。
/// 正常情况（引擎健康）：只替换 256 维声纹 + 清空 DiT KV cache，不重建 ONNX 会话（<10ms）。
/// v5.0.6：引擎在通话中失效过（ONNX 报错降级）时，改成完整重建一次。
/// 原来这里要求 `_mv2Ready && _mv2`，引擎一挂就永远切不动 —— 4.0.42 那通日志里
/// 用户在 21:11~21:12 连点 8 次全部"引擎/模型未就绪"，界面还照旧显示切好了。
- (BOOL)liveSwitchVoice:(NSString *)voice {
  NSString *v = voice ?: @"";
  BOOL needReload = NO;
  @synchronized(self) {
    if (!(_inline && _running)) {
      rb_flog(@"通话中切音色失败：不在通话中（inline=%d running=%d）", _inline ? 1 : 0,
              _running ? 1 : 0);
      return NO;
    }
    if ([_voice isEqualToString:v] && _mv2Ready && _mv2) return YES;
    if (![v hasPrefix:@"mv_"]) {
      rb_flog(@"通话中切音色拒绝：只支持 MeanVC2 音色中间热切（收到 %@）",
              v.length ? v : @"原声");
      return NO;
    }
    needReload = !(_mv2Ready && _mv2);
  }
  NSString *dir = [self meanvc2ModelsDir];
  if (dir.length == 0) {
    rb_flog(@"通话中热切音色失败：模型目录找不到");
    [self notifyVoiceFallback:@"音色切换失败：找不到音色模型文件，这一通是原声"];
    return NO;
  }

  if (!needReload) {
    // 快路径：只换 1KB 声纹，清 DiT KV。spk 是 DiT 的输入，下一块（约 120~200ms）即生效。
    BOOL done = NO;
    @synchronized(self) {
      if (_mv2Ready && _mv2) {
        NSString *oldVoice = _voice.length ? _voice : @"原声";
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        // 锁序 self → _engLock；推理线程只持 _engLock，不持 self，不会死锁。
        // 推理线程采集回调不拿 _engLock，所以最多只等当前一个 20~30ms 推理块。
        [_engLock lock];
        int rc = rb_meanvc2_set_speaker(_mv2, dir.UTF8String, v.UTF8String);
        const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "no model";
        if (rc == 1) _voice = [v copy];
        [_engLock unlock];
        rb_flog(@"通话中热切音色 %@ → %@ 结果=%d 耗时=%.1fms err=%s",
                oldVoice, v, rc, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                err && err[0] ? err : "-");
        done = (rc == 1);
        if (!done) needReload = YES;
      } else {
        needReload = YES;
      }
    }
    if (done) return YES;
  }

  // 慢路径：引擎未就绪（运行期 ONNX 报错降级 / 从未装载）。通话中也允许重建一次，
  // 代价是 103MB 会话重编译 + 延迟线重新预缓冲，听感上约 0.3~1 秒静音，之后恢复正常变声。
  rb_flog(@"通话中重建变声引擎 → %@（当前 %@，原因：引擎未就绪）", v,
          _voice.length ? _voice : @"原声");
  CFAbsoluteTime tR = CFAbsoluteTimeGetCurrent();
  _allowReloadWhileRunning = YES;
  [self switchVoice:v];
  _allowReloadWhileRunning = NO;
  BOOL ok = NO;
  const char *lastErr = NULL;
  @synchronized(self) {
    ok = (_mv2Ready && _mv2 && [_voice isEqualToString:v]);
    if (_mv2) lastErr = rb_meanvc2_last_error(_mv2);
  }
  rb_flog(@"通话中重建变声引擎 %@ → %@ 耗时=%.0fms err=%s",
          ok ? @"成功" : @"失败", v, (CFAbsoluteTimeGetCurrent() - tR) * 1000.0,
          (lastErr && lastErr[0]) ? lastErr : "-");
  if (!ok) {
    [self notifyVoiceFallback:@"音色切换失败：变声引擎重建失败，这一通是原声"];
  }
  return ok;
}

- (NSString *)modelsDir {
  if (_modelsDir) return _modelsDir;
  NSArray<NSString *> *paths =
      NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString *docs = paths.firstObject ?: NSTemporaryDirectory();
  _modelsDir = [docs stringByAppendingPathComponent:@"rvc"];
  [[NSFileManager defaultManager] createDirectoryAtPath:_modelsDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return _modelsDir;
}

- (void)switchVoice:(NSString *)voice {
  NSString *v = voice ?: @"";
  @synchronized(self) {
    // 同一个音色已经装载成功就直接复用，避免接听时又编译一遍 103MB 模型
    BOOL same = [_voice isEqualToString:v];
    if (v.length > 0 && same && (_mv2Ready && _mv2)) return;
    // 通话运行中默认只允许"复用当前已就绪模型"，任何销毁/装载都会阻塞或打断音频。
    // v5.0.6 唯一例外：_allowReloadWhileRunning —— 用户通话中点换音色而引擎已失效，
    // 不重建就永远切不动（4.0.42 日志里连点 8 次全失败就是这么来的）。
    if (_running && _inline && !_allowReloadWhileRunning) {
      rb_flog(@"switchVoice：通话中拒绝切换 %@ → %@，下一通生效",
              _voice.length ? _voice : @"原声", v.length ? v : @"原声");
      return;
    }
    // 关键修复：MeanVC2 的 content/dit/vocoder 三套 ONNX 是所有音色共享的，
    // 换音色只动 1KB 的 spk_<短名>.f32。模型已装载时直接 set_speaker 热换声纹
    // （<10ms），绝不销毁重载 103MB 模型 —— 旧逻辑每次切音色都 1.3 秒重载，
    // 就是「音色切换延迟」的根源。
    if (_mv2Ready && _mv2 && [v hasPrefix:@"mv_"]) {
      NSString *dir = [self meanvc2ModelsDir];
      if (dir.length > 0) {
        NSString *oldVoice = _voice.length ? _voice : @"原声";
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        int rc = rb_meanvc2_set_speaker(_mv2, dir.UTF8String, v.UTF8String);
        if (rc == 1) {
          _voice = [v copy];
          _mv2Primed = NO;
          rb_flog(@"switchVoice：复用已装载模型热换声纹 %@ → %@ 耗时=%.1fms",
                  oldVoice, v, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
          return;
        }
        rb_flog(@"switchVoice：热换声纹失败 rc=%d，回退销毁重载", rc);
      }
    }
    // 先摘掉指针再销毁，音频线程/推理线程不会再摸到已释放的上下文
    rb_meanvc2 *oldMv2 = _mv2;
    [_engLock lock];
    _mv2 = NULL;
    _mv2Ready = NO;
    _mv2Primed = NO;
    if (oldMv2) rb_meanvc2_destroy(oldMv2);
    [_engLock unlock];
    if (_running && _inline) {
      // 通话中重建：把积压的旧音频丢掉，并让延迟线重新预缓冲（带软余量），
      // 由 popInlineOutput 用升余弦淡入接上 —— 不会在恢复瞬间硬切出"咔"。
      _pendN = 0;
      _zPrimed = NO;
      _zCushion = RB_MEANVC2_REPRIME_EXTRA;
      _zCushionAt = 0;
      _zTrimPending = 0;
      rb_asrc_reset(&_zAsrc); // v5.0.16：变速状态随延迟线一起复位
    }
    _voice = [v copy];
    if (_voice.length == 0) return;
    _pendDropped = 0;
    _workMsTotal = 0;
    _workBlocks = 0;

    if (![_voice hasPrefix:@"mv_"]) {
      rb_flog(@"音色 %@ 不是 MeanVC2 音色（需要 mv_ 前缀），不装载模型", _voice);
      return;
    }
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"本机系统 %@ 不支持 MeanVC2（需要 iOS 18+）", [UIDevice currentDevice].systemVersion);
      return;
    }
    NSString *dir = [self meanvc2ModelsDir];
    if (dir.length == 0) {
      rb_flog(@"MeanVC2 模型目录找不到（assets/meanvc2 或 Documents/rvc/meanvc2）");
      return;
    }
    rb_flog(@"开始装载 MeanVC2 音色 %@ ← %@", _voice, dir);
    CFAbsoluteTime _tLoad = CFAbsoluteTimeGetCurrent();
    _mv2 = rb_meanvc2_create(dir.UTF8String, _voice.UTF8String);
    _mv2Ready = (_mv2 && rb_meanvc2_is_ready(_mv2)) ? YES : NO;
    const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "alloc failed";
    rb_flog(@"MeanVC2 装载耗时 %.0fms 结果=%d err=%s",
            (CFAbsoluteTimeGetCurrent() - _tLoad) * 1000.0, (int)_mv2Ready,
            err && err[0] ? err : "-");
    _mv2Primed = NO;
    _mv2LoggedBlocks = 0;
    // 通话前调过的增益要能续上
    if (_mv2 && _mv2Gain >= 0.1f) rb_meanvc2_set_gain(_mv2, _mv2Gain);
    rb_log_footprint([NSString stringWithFormat:@"装载MeanVC2 %@ 后", v]);
  }
}

/// MeanVC2 模型目录解析。目录内需要 content_160ms.onnx / dit_120ms.onnx / vocoder.onnx
/// 以及 spk_<音色短名>.f32。优先级：
///   1. 沙盒 Documents/rvc/meanvc2（放一套同名文件可热替换，不用重装）
///   2. 包内 Flutter 3.x 实际布局 Frameworks/App.framework/flutter_assets/assets/meanvc2
///   3. 旧布局 flutter_assets/assets/meanvc2 / FlutterViewController bundle
///   4. 全包递归兜底找 content_160ms.onnx
- (NSString *)meanvc2ModelsDir {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *sandbox = [[self modelsDir] stringByAppendingPathComponent:@"meanvc2"];
  if ([fm fileExistsAtPath:[sandbox stringByAppendingPathComponent:@"content_160ms.onnx"]])
    return sandbox;

  NSString *main = [NSBundle mainBundle].bundlePath;
  NSMutableArray<NSString *> *roots = [NSMutableArray array];
  [roots addObject:[main stringByAppendingPathComponent:@"Frameworks/App.framework/flutter_assets/assets/meanvc2"]];
  [roots addObject:[main stringByAppendingPathComponent:@"flutter_assets/assets/meanvc2"]];
  Class fvc = NSClassFromString(@"FlutterViewController");
  if (fvc) {
    NSString *fw = [NSBundle bundleForClass:fvc].bundlePath;
    if (fw.length) [roots addObject:[fw stringByAppendingPathComponent:@"flutter_assets/assets/meanvc2"]];
  }
  for (NSString *r in roots) {
    if ([fm fileExistsAtPath:[r stringByAppendingPathComponent:@"content_160ms.onnx"]]) {
      rb_flog(@"MeanVC2 模型命中 %@", r);
      return r;
    }
  }
  NSDirectoryEnumerator *en = [fm enumeratorAtPath:main];
  NSInteger guard = 0;
  for (NSString *rel in en) {
    if (++guard > 20000) break;
    if ([[rel lastPathComponent] isEqualToString:@"content_160ms.onnx"]) {
      NSString *dir = [[main stringByAppendingPathComponent:rel] stringByDeletingLastPathComponent];
      rb_flog(@"MeanVC2 模型递归命中 %@", dir);
      return dir;
    }
  }
  rb_flog(@"MeanVC2 模型目录全落空（沙盒/新布局/旧布局/递归）");
  return nil;
}

// ---------------- 引擎启停 ----------------

/// 只改音频会话，不创建/重建引擎。可反复调用，代价很低。
- (void)applySessionCategory:(BOOL)activate {
  NSError *err = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  // v21：默认走听筒，不再要 DefaultToSpeaker。
  // 上一版双端都外放，各自的喇叭声音又被自己的麦克风收回去：
  // A 听到的是"自己的原声 + 自己变调后的回声"，叠在一起就是"变声极差"。
  // 听筒模式 + VoiceChat 模式本身带硬件 AEC，才是通话该有的形态。
  // 想外放的用户在通话界面点扬声器按钮即可（Zego setAudioRouteToSpeaker）。
  [session setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeVoiceChat
                options:AVAudioSessionCategoryOptionAllowBluetooth
                  error:&err];
  // 通话中这条路径必须「幂等且零副作用」：只改 category，别的一概不碰。
  // setPreferredSampleRate / setPreferredIOBufferDuration / overrideOutputAudioPort
  // 都会触发 IO 重配或路由切换，通话中调用一样会打断 Zego 的播放单元。
  if (!activate) {
    return;
  }
  [session setPreferredSampleRate:48000.0 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  [session setActive:YES error:&err];
  // 显式声明"不强制外放"：否则上一次通话切过的 Speaker 状态会被继承下来
  NSError *ovErr = nil;
  [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&ovErr];
  if (err) {
    rb_flog(@"音频会话设置告警: %@", err.localizedDescription);
  } else {
    rb_flog(@"音频会话已激活 category=PlayAndRecord mode=VoiceChat");
  }
}

// ---------------- 第三方通话（运营商来电 / 其他 VoIP）检测 ----------------

/// 统一出口：把通话事件推给 Dart。全部走主队列，Dart 侧在 UI 线程处理。
- (void)rb_emitCallEvent:(NSDictionary *)ev {
  FlutterMethodChannel *ch = _channel;
  if (!ch) return;
  NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:ev];
  m[@"at"] = @([[NSDate date] timeIntervalSince1970]);
  dispatch_async(dispatch_get_main_queue(), ^{
    [ch invokeMethod:@"callEvent" arguments:m];
  });
}

/// 会话中断：运营商来电、闹钟、Siri、其他 App 抢会话都会走到这里。
/// 通话中一旦 began，麦克风就已经被系统收走了，我们这通事实上已经没法继续。
- (void)rb_onSessionInterrupt:(NSNotification *)note {
  NSDictionary *ui = note.userInfo;
  NSNumber *type = ui[AVAudioSessionInterruptionTypeKey];
  AVAudioSessionInterruptionType t = (AVAudioSessionInterruptionType)[type integerValue];
  BOOL began = (t == AVAudioSessionInterruptionTypeBegan);
  _lastInterruptBegan = began;
  if (began) {
    _interruptCount++;
    rb_flog(@"【第三方通话】音频会话被中断（第 %d 次）引擎=%d 运营商通话=%d 路由=[%@]",
            _interruptCount, (int)_running, (int)_carrierCallAnswered,
            [self routeDescription]);
  } else {
    NSNumber *opt = ui[AVAudioSessionInterruptionOptionKey];
    BOOL shouldResume =
        ((AVAudioSessionInterruptionOptions)[opt integerValue] &
         AVAudioSessionInterruptionOptionShouldResume) != 0;
    rb_flog(@"【第三方通话】音频会话中断结束 shouldResume=%d 引擎=%d", (int)shouldResume,
            (int)_running);
  }
  [self rb_emitCallEvent:@{
    @"kind" : began ? @"sessionInterrupted" : @"sessionResumed",
    @"interruptCount" : @(_interruptCount),
    @"engineRunning" : @(_running),
  }];
}

/// CXCallObserver：系统里所有真实（蜂窝）通话的状态。来电、接通、挂断各回调一次。
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
  if (call == nil) return;
  BOOL incoming = !call.isOutgoing;
  BOOL ended = call.hasEnded;
  BOOL answered = call.hasConnected && !ended;
  if (answered) _carrierCallAnswered = YES;
  NSString *kind = @"carrierEnded";
  if (!ended && incoming && !answered) {
    kind = @"carrierIncoming";
  } else if (answered) {
    kind = @"carrierAnswered";
  } else if (!ended && !incoming) {
    // 本机自己拨出去的蜂窝通话：也算"在真实通话里"，同样要收尾
    kind = @"carrierOutgoing";
  }
  if (ended) _carrierCallAnswered = NO;
  rb_flog(@"【第三方通话】运营商通话状态 %@ 来电=%d 接通=%d 结束=%d 引擎=%d",
          kind, (int)incoming, (int)answered, (int)ended, (int)_running);
  [self rb_emitCallEvent:@{
    @"kind" : kind,
    @"incoming" : @(incoming),
    @"answered" : @(answered),
    @"ended" : @(ended),
    @"engineRunning" : @(_running),
  }];
}

/// 路由变化（插拔耳机、连上蓝牙、拔掉线）：换设备等于换时钟域，
/// 旧缓冲里的数据已经不能用了，必须丢掉并对齐。
- (void)rb_onRouteChange:(NSNotification *)note {
  NSInteger reason = 0;
  id r = note.userInfo[AVAudioSessionRouteChangeReasonKey];
  if (r) reason = [r integerValue];
  NSString *route = [self routeDescription];
  AVAudioSession *ses = [AVAudioSession sharedInstance];
  BOOL bt = [route containsString:@"Bluetooth"];
  BOOL wired = [route containsString:@"Headset"] || [route containsString:@"Headphone"] ||
               [route containsString:@"LineOut"];
  rb_flog(@"路由变化 reason=%ld 新路由=[%@] 会话率=%.0f 蓝牙=%d 有线耳机=%d 引擎=%d",
          (long)reason, route, ses.sampleRate, (int)bt, (int)wired, (int)_running);
  // 只对"真的换了设备/换了 category"做清空。RouteConfigurationChange 这类
  // 高频通知如果也清，通话会出现周期性掉音。
  BOOL realChange = (reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable ||
                     reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable ||
                     reason == AVAudioSessionRouteChangeReasonCategoryChange);
  @synchronized(self) {
    if (_zRing && realChange) {
      _zRead = 0;
      _zCount = 0;
      _zPrevTail = 0.0f;
      _zWasUnderrun = YES;
      if (_mv2) {
        [_engLock lock];
        rb_meanvc2_reset_ring(_mv2);
        [_engLock unlock];
      }
    }
    // v33：蓝牙不再强拉 90ms。这里原来写死"至少要 90ms"，但没有任何真机数据支撑，
    // 而它跟 applyInlineDelayForRate 里的 4320 是两处独立的硬编码 —— 一处改了一处
    // 没改，就会出现"蓝牙进来先被抬到 90ms，再被路由重设回 90ms"的僵局。
    // 现在统一由基准 60ms 起步，真抖就由断流自适应 +20ms 一档往上加。
    if (bt && _zDelay < 2880) {
      _zDelay = 2880;
    }
  }
  if (bt) {
    rb_flog(@"蓝牙通话耳机已接管：变声链路本身是 16k 模型，变声带宽不受影响；"
             "A 的声音会被降到 16k（像电话），端到端多 100~150ms，属正常");
  }
}

/// 会话采样率不是 48000 就重启一次会话换回来。
/// 采集链路（48k↔16k 重采样）是按 48k 写死的，跑在 44.1k 上
/// 音色会整体降 1.4 个半音，20ms 一帧也会变成 21.8ms。
/// 只在起引擎前调用（Zego 还没推流），不会打断正在进行的通话。
- (void)force48kIfNeeded {
  AVAudioSession *session = [AVAudioSession sharedInstance];
  double sr = session.sampleRate;
  if (sr > 47000.0 && sr < 49000.0) return;
  NSError *err = nil;
  rb_flog(@"会话采样率 %.0f 不是 48000，重启会话换回 48k", sr);
  [session setActive:NO
         withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
               error:&err];
  [session setPreferredSampleRate:48000.0 error:nil];
  [self applySessionCategory:YES];
  rb_flog(@"换频后会话采样率 %.0f", session.sampleRate);
}

// ==================== v5.0：VPIO 采集/渲染回调处理 ====================

/// 采集：VPIO 已做完 AEC/NS/AGC 的 float32 PCM → int16 PCM → ZEGO 自定义采集上行。
/// 跑在 VPIO 实时线程，只做拷贝和一次 objc_msgSend，不阻塞、不等待。
- (void)vpioHandleCapture:(const float *)pcm frames:(UInt32)frames {
  if (!_vpioOn || frames == 0) return;

  // v6.1：B 端本地服务器变声旁路。
  // 采集帧先按 LSV1 发给同 WiFi 的 PC，PC 变声后回传；取回变声帧再走下面的
  // int16 转换送 Zego 上行。缓冲没攒够就送静音，绝不阻塞这个实时线程。
  static float scFrame[2048];
  if (rb_sidecar_active() && frames <= 2048) {
    rb_sidecar_push(pcm, (int)frames);
    memset(scFrame, 0, (size_t)frames * sizeof(float));
    rb_sidecar_pull(scFrame, (int)frames);   // 取不到就是静音帧
    pcm = scFrame;
  }

  // v5.0.15 诊断：采集回调帧长异常 / 回调间隔抖动
  if (frames != 480) _vpioDiagCapOddFrame++;
  double cnow = CFAbsoluteTimeGetCurrent();
  if (_vpioDiagCapLastAt > 0.0) {
    double gap = (cnow - _vpioDiagCapLastAt) * 1000.0;
    if (gap > _vpioDiagCapGapMaxMs) _vpioDiagCapGapMaxMs = gap;
  }
  _vpioDiagCapLastAt = cnow;
  id engine = rb_zego_engine();
  if (!engine) return;
  if ((int)frames > _vpioCap16Cap) {
    int16_t *p = (int16_t *)realloc(_vpioCap16, (size_t)frames * sizeof(int16_t));
    if (!p) return;
    _vpioCap16 = p;
    _vpioCap16Cap = (int)frames;
  }
  for (UInt32 i = 0; i < frames; i++) {
    float v = pcm[i];
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    _vpioCap16[i] = (int16_t)(v * 32767.0f);
  }
  id param = rb_vpio_zego_param();
  if (!param) return;
  SEL sel3 = sel_registerName("sendCustomAudioCapturePCMData:dataLength:param:");
  SEL sel4 = sel_registerName("sendCustomAudioCapturePCMData:dataLength:param:channel:");
  int len = (int)(frames * sizeof(int16_t));
  if ([engine respondsToSelector:sel4]) {
    ((void (*)(id, SEL, unsigned char *, int, id, int))objc_msgSend)(
        engine, sel4, (unsigned char *)_vpioCap16, len, param, 0);
  } else if ([engine respondsToSelector:sel3]) {
    ((void (*)(id, SEL, unsigned char *, int, id))objc_msgSend)(
        engine, sel3, (unsigned char *)_vpioCap16, len, param);
  } else {
    return;
  }
  _vpioCapCallbacks++;
  _vpioCapBytes += len;
  [self vpioStatsTick];
}

/// 渲染：从 ZEGO 拉远端（B 端）语音 PCM 填进 VPIO 输出总线，按数字增益放大并软限幅。
/// 这份 PCM 同时就是 VPIO 内部 AEC 的参考信号。跑在实时线程。
- (void)vpioHandleRender:(float *)pcm frames:(UInt32)frames {
  if (!_vpioOn || !pcm || frames == 0) return;

  // ---- v5.0.15 诊断：渲染回调节拍 / 帧长（实时线程，只做整数与浮点加减）----
  double cbNow = CFAbsoluteTimeGetCurrent();
  if (_vpioDiagLastCbAt > 0.0) {
    double gap = (cbNow - _vpioDiagLastCbAt) * 1000.0;
    if (gap > _vpioDiagGapMaxMs) _vpioDiagGapMaxMs = gap;
    if (_vpioDiagGapMinMs <= 0.0 || gap < _vpioDiagGapMinMs) _vpioDiagGapMinMs = gap;
    _vpioDiagGapSumMs += gap;
    _vpioDiagGapN++;
  }
  _vpioDiagLastCbAt = cbNow;
  if (frames != 480) _vpioDiagRenOddFrame++;
  _vpioDiagFrames += (long)frames;

  if ((int)frames > _vpioRen16Cap) {
    int16_t *p = (int16_t *)realloc(_vpioRen16, (size_t)frames * sizeof(int16_t));
    if (!p) return;
    _vpioRen16 = p;
    _vpioRen16Cap = (int)frames;
    memset(_vpioRen16, 0, (size_t)frames * sizeof(int16_t));
  }
  memset(_vpioRen16, 0, (size_t)frames * sizeof(int16_t));
  id engine = rb_zego_engine();
  id param = rb_vpio_zego_param();
  int len = (int)(frames * sizeof(int16_t));
  BOOL fetched = NO;
  if (engine && param) {
    SEL sel = sel_registerName("fetchCustomAudioRenderPCMData:dataLength:param:");
    if ([engine respondsToSelector:sel]) {
      ((void (*)(id, SEL, unsigned char *, int, id))objc_msgSend)(
          engine, sel, (unsigned char *)_vpioRen16, len, param);
      fetched = YES;
    }
  }
  _vpioRenCallbacks++;
  BOOL silent = YES;
  for (UInt32 i = 0; i < frames; i++) {
    float v = (float)_vpioRen16[i] / 32768.0f;
    if (v != 0.0f) silent = NO;
    float o = v * _vpioPlayGain;
    // 软限幅（0.8 以下线性，以上 tanh 平滑压到 0.98），避免硬削波产生谐波喂回 AEC
    float a = o < 0.0f ? -o : o;
    if (_vpioDiagLimit && a > 0.8f) {
      float lim = 0.8f + 0.18f * tanhf((a - 0.8f) / 0.18f);
      o = o < 0.0f ? -lim : lim;
    }
    if (o > 1.0f) o = 1.0f;
    if (o < -1.0f) o = -1.0f;
    pcm[i] = o;
    float ao = o < 0.0f ? -o : o;
    if (ao > _vpioDiagPeak) _vpioDiagPeak = ao;
  }

  // ---- v5.0.15 诊断：接缝跳变（有声→有声之间的突变，听起来就是"啪"）----
  if (!silent) {
    if (!_vpioWasSilent) {
      float d = pcm[0] - _vpioLastOut;
      if (d > 0.25f || d < -0.25f) {
        _vpioDiagJumpCount++;
        if (d > 0.6f || d < -0.6f) _vpioDiagHugeJump++;
      }
    }
  }

  // ---- v5.0.15 诊断：连续全零（断流）段统计 ----
  if (fetched && silent) {
    if (!_vpioDiagInZero) {
      _vpioDiagInZero = YES;
      _vpioDiagZeroRuns++;
    }
    _vpioDiagZeroRun += (int)frames;
    if (_vpioDiagZeroRun > _vpioDiagZeroRunMax) _vpioDiagZeroRunMax = _vpioDiagZeroRun;
    _vpioDiagZeroFrames += (long)frames;
  } else {
    _vpioDiagInZero = NO;
    _vpioDiagZeroRun = 0;
  }

  // v5.0.5：A 端渲染断流平滑（A 端听到的"咔"有一半出在这里）。
  // Zego 的 fetchCustomAudioRenderPCMData 在缓冲空时给一整帧全零，
  // 直接输出就是「有声 → 硬跳 0」，这个方波边沿每出现一次就是一声"咔"；
  // 恢复时再从 0 硬跳到波形，又是一声"啪"。这里做 5ms 余弦出/入渐变。
  // v5.0.15：渐变长度可调（_vpioDiagFadeFrames=0 即关掉，回到 5.0.5 之前的裸输出）。
  UInt32 fadeN = (UInt32)(_vpioDiagFadeFrames > 0 ? _vpioDiagFadeFrames : 0);
  if (fadeN > frames) fadeN = frames;
  if (fetched && silent) {
    if (_vpioDiagRepeat && _vpioDiagLastFrameN == (int)frames) {
      // 模式 6：断流时重复上一帧并线性衰减，避免整帧硬静音
      for (UInt32 i = 0; i < frames; i++) {
        float a = 1.0f - (float)(i + 1) / (float)frames;
        pcm[i] = _vpioDiagLastFrame[i] * a;
      }
      _vpioLastOut = pcm[frames - 1];
    } else {
      float tail = _vpioLastOut;
      for (UInt32 i = 0; i < fadeN; i++) {
        float a = 0.5f + 0.5f * cosf((float)M_PI * (float)(i + 1) / (float)fadeN);
        pcm[i] = tail * a;
      }
      for (UInt32 i = fadeN; i < frames; i++) pcm[i] = 0.0f;
      _vpioLastOut = 0.0f;
    }
    _vpioWasSilent = YES;
    _vpioRenZero++;
  } else {
    if (_vpioWasSilent && fadeN > 0) {
      // 从断流里回来：5ms 余弦淡入
      for (UInt32 i = 0; i < fadeN; i++) {
        float a = 0.5f - 0.5f * cosf((float)M_PI * (float)i / (float)fadeN);
        pcm[i] *= a;
      }
    }
    _vpioLastOut = pcm[frames - 1];
    _vpioWasSilent = NO;
    // 记下这一帧真实输出，供模式 6 复用
    if (frames <= 1024) {
      memcpy(_vpioDiagLastFrame, pcm, (size_t)frames * sizeof(float));
      _vpioDiagLastFrameN = (int)frames;
    } else {
      _vpioDiagLastFrameN = 0;
    }
  }
  [self vpioStatsTick];
}

/// 每 3 秒打一行 VPIO 链路健康日志（从实时线程调用，仅做时间比较，开销可忽略）。
- (void)vpioStatsTick {
  // 实时线程只置标志，真正的日志由 _engineQueue 上的会话看门狗（每秒一次）节流输出，
  // 不能在音频线程里写文件（会导致周期性咔咔声）。
  if (_vpioLastStatsAt == 0) {
    _vpioLastStatsAt = CFAbsoluteTimeGetCurrent();
    return;
  }
  CFTimeInterval now = CFAbsoluteTimeGetCurrent();
  if (now - _vpioLastStatsAt >= 3.0) {
    _vpioLastStatsAt = now;
    _vpioSnapGain = _vpioPlayGain;
    _vpioStatsDue = YES;
  }
}

- (void)vpioStopInternal {
  if (_vpio) {
    [_vpio stop];
    _vpio = nil;
  }
  _vpioOn = NO;
  if (_vpioCap16) {
    free(_vpioCap16);
    _vpioCap16 = NULL;
    _vpioCap16Cap = 0;
  }
  if (_vpioRen16) {
    free(_vpioRen16);
    _vpioRen16 = NULL;
    _vpioRen16Cap = 0;
  }
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (!_engine) _running = NO;
  rb_flog(@"vpioStop 完成 采集回调=%ld 渲染回调=%ld 渲染静音=%ld",
          _vpioCapCallbacks, _vpioRenCallbacks, _vpioRenZero);
}

- (NSString *)routeDescription {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSMutableArray *outs = [NSMutableArray array];
  for (AVAudioSessionPortDescription *p in rd.outputs) {
    [outs addObject:[NSString stringWithFormat:@"%@(%@)", p.portType, p.portName]];
  }
  return [outs componentsJoinedByString:@","];
}

/// 会话看门狗。
/// 真机日志：接听时 audioplayers 停掉铃声后，它会把自己的音频会话关掉，
/// 整个 App 掉回默认的 SoloAmbient/扬声器/音量0.4——Zego 的播放和我们的
/// 耳返同时变成哑巴（拉流 Playing、首帧到了，就是没声）。
/// 所以每秒 Check 一次：category 只要不是 PlayAndRecord 就抢回来。
- (void)startSessionWatch {
  if (_sessionWatch) return;
  _sessionWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _engineQueue);
  if (!_sessionWatch) return;
  dispatch_source_set_timer(_sessionWatch,
                            dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                            1 * NSEC_PER_SEC,
                            200 * NSEC_PER_MSEC);
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_source_set_event_handler(_sessionWatch, ^{
    [weakSelf checkSession];
  });
  dispatch_resume(_sessionWatch);
}

/// 只拆采集/播放引擎，保留已装载的 MeanVC2/RVC 模型（重建后 switchVoice 会直接复用）
- (void)teardownEngineKeepModel {
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  _playFmt = nil;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  // 这几块缓冲在 inline 模式下会被 Zego 音频线程里的回调直接读写，
  // 在这里 free 会和回调撞车（挂断瞬间偶发闪退的另一个来源），只复位容量。
  _cap = 0;
  _running = NO;
}

- (void)checkSession {
  if (!_running) return;
  if (_vpioStatsDue && _vpioOn) {
    _vpioStatsDue = NO;
    double gapAvg = _vpioDiagGapN > 0 ? _vpioDiagGapSumMs / (double)_vpioDiagGapN : 0.0;
    rb_flog(@"VPIO 健康 采集回调=%ld 帧 渲染回调=%ld 帧 渲染静音=%ld 增益=%.2f 采样率=%.0f",
            _vpioCapCallbacks, _vpioRenCallbacks, _vpioRenZero, _vpioSnapGain,
            _vpio ? _vpio.sampleRate : 0.0);
    // v5.0.15 诊断行：断流形态 / 接缝跳变 / 回调抖动 / 帧长异常 / 峰值
    rb_flog(@"[VpioDiag] 档=%d 渲染帧=%ld 断流=%ld段 最长断流=%.0fms 全零帧=%ld 断流率=%.1f%%",
            _vpioDiagProfile, _vpioDiagFrames, _vpioDiagZeroRuns,
            _vpioDiagZeroRunMax * 1000.0 / (_vpio ? _vpio.sampleRate : 48000.0),
            _vpioDiagZeroFrames,
            _vpioDiagFrames > 0 ? 100.0 * (double)_vpioDiagZeroFrames / (double)_vpioDiagFrames : 0.0);
    rb_flog(@"[VpioDiag] 接缝跳变=%ld 巨跳=%ld 峰值=%.2f 渲染帧长异常=%ld 采集帧长异常=%ld",
            _vpioDiagJumpCount, _vpioDiagHugeJump, _vpioDiagPeak,
            _vpioDiagRenOddFrame, _vpioDiagCapOddFrame);
    rb_flog(@"[VpioDiag] 渲染回调间隔 min=%.1f avg=%.1f max=%.1fms 采集最大间隔=%.1fms 渐变=%d帧 限幅=%d 重复帧=%d",
            _vpioDiagGapMinMs, gapAvg, _vpioDiagGapMaxMs, _vpioDiagCapGapMaxMs,
            _vpioDiagFadeFrames, _vpioDiagLimit ? 1 : 0, _vpioDiagRepeat ? 1 : 0);
  }
  AVAudioSession *session = [AVAudioSession sharedInstance];
  BOOL ok = [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord];
  if (!ok) {
    // 幂等修复：只 setCategory，不 setActive、不碰 IO 参数、不碰引擎。
    // 这样就算铃声/别的 App 每两秒把会话打下去一次，我们也能一直纠正回来，
    // 而不会像 v15 的 setActive 抢回那样把 Zego 的输出单元反复拆掉重建。
    // 日志做 3 秒节流，避免刷屏。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - _lastRepairAt >= 3.0) {
      _lastRepairAt = now;
      _sessionFixCount++;
      rb_flog(@"会话被外部改成 %@ mode=%@ 路由=%@ → 幂等改回 PlayAndRecord（第%d次，不动 IO）",
              session.category, session.mode, [self routeDescription], _sessionFixCount);
    }
    [self applySessionCategory:NO];
    // setCategory 会隐式清掉 output override（iOS 行为），免提开着就重新切回扬声器，
    // 否则用户点过免提后，看门狗一纠正 category 路由又掉回听筒。
    if (_speakerOn) {
      NSError *ovErr = nil;
      [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&ovErr];
      if (ovErr) rb_flog(@"看门狗恢复免提失败: %@", ovErr.localizedDescription);
    }
  } else if (_sessionFixCount > 0) {
    rb_flog(@"会话已恢复 PlayAndRecord（本轮纠正 %d 次）", _sessionFixCount);
    _sessionFixCount = 0;
  }
  // 引擎被停过：只尝试拉起，绝不重搭（重搭会重置 VPIO 和整条音频链路，
  // 通话中那一下等于把对方的声音再掐一遍 —— 真机 B 端 -10868 → 重搭的那一版
  // 右侧声浪整段 0.0）。
  if (_engine && !_engine.isRunning) {
    NSError *err = nil;
    _engineRestartFails++;
    @try {
      [_engine startAndReturnError:&err];
    } @catch (NSException *ex) {
      rb_flog(@"拉起引擎抛异常：%@", ex.reason);
      err = [NSError errorWithDomain:@"rb_voice" code:-1 userInfo:nil];
    }
    if (err) {
      rb_flog(@"引擎被停过（第%d次），拉起失败：%@（不重搭）", _engineRestartFails,
              err.localizedDescription);
    } else {
      rb_flog(@"引擎被停过（第%d次），已重新拉起", _engineRestartFails);
      _engineRestartFails = 0;
      if (_sidetoneOn && _selfPlayer) {
        @try { [_selfPlayer play]; } @catch (NSException *e) {}
      }
    }
  }
}

// ==================== v20：inline 模式（挂在 Zego 采集回调上） ====================
//
// 为什么不再自建 AVAudioEngine —— 三次真机数据指向同一件事：
//   v12  A 不起引擎          → A 的「右侧声浪」15.9/24.6，能收到对方；
//   v16  A、B 都起引擎        → 两边「右侧声浪」全程 0.0，全哑；
//   v19  B 接听 12 秒后起引擎 → B 的「右侧声浪」从 10.2 直接掉到 0.0 并再没回来。
// 结论：本机只要再开一套音频 IO，Zego 的播放管线就被拆掉。
//
// 现在的做法：Zego 自己采集（AEC/AGC/NS 照常），在它的
// onProcessCapturedAudioData 回调里把 PCM 换成变声后的数据，
// 整机只有 Zego 一套 IO，不存在抢。
//
// 回调在实时线程上，MeanVC2 一块要 22ms，不能在里面等，所以做一条延迟线：
// 回调只负责「塞进去 / 取出来」，推理在 _workQueue 上异步跑，_zDelay 抹平抖动。

// ---- 运行时拿 Zego 引擎（不 import 头文件、不链接符号）----
static id rb_zego_engine(void) {
  Class cls = NSClassFromString(@"ZegoExpressEngine");
  if (!cls) return nil;
  SEL sel = sel_registerName("sharedEngine");
  if (![cls respondsToSelector:sel]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

/// ZEGO 自定义音频帧参数：48kHz 单声道 int16（与 Dart 侧 ZegoAudioFrameParam 一致）
static id rb_vpio_zego_param(void) {
  static id cached = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"ZegoAudioFrameParam");
    if (!cls) return;
    id obj = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("new"));
    if (!obj) return;
    @try {
      [obj setValue:@(48000) forKey:@"sampleRate"];
      [obj setValue:@(1) forKey:@"channel"];
    } @catch (NSException *e) {
      rb_flog(@"vpio：ZegoAudioFrameParam 字段写不进去（%@）", e.reason);
      obj = nil;
    }
    cached = obj;
  });
  return cached;
}

/// 让 ZEGO 的 PCM 帧参数采样率跟 VPIO 协商到的实际采样率一致（vpioStart 成功后调用，非实时线程）
static void rb_vpio_zego_set_rate(double sr) {
  id p = rb_vpio_zego_param();
  if (!p || sr < 8000.0 || sr > 96000.0) return;
  @try {
    [p setValue:@((int)llround(sr)) forKey:@"sampleRate"];
  } @catch (NSException *e) {
    rb_flog(@"vpio：写 ZegoAudioFrameParam.sampleRate 失败（%@）", e.reason);
  }
}

static id rb_zego_process_config(int sampleRate, int channel) {
  Class cls = NSClassFromString(@"ZegoCustomAudioProcessConfig");
  if (!cls) return nil;
  id obj = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("new"));
  if (!obj) return nil;
  @try {
    [obj setValue:@(sampleRate) forKey:@"sampleRate"];
    [obj setValue:@(channel) forKey:@"channel"];
    [obj setValue:@(0) forKey:@"samples"];
  } @catch (NSException *e) {
    rb_flog(@"inline：配置对象字段写不进去（%@），按默认值继续", e.reason);
  }
  return obj;
}

/// 把 self 挂成 Zego 的采集处理回调，并打开「采集前处理」
- (BOOL)rb_attachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) {
    rb_flog(@"inline：拿不到 ZegoExpressEngine，挂不上回调");
    return NO;
  }
  SEL setH = sel_registerName("setCustomAudioProcessHandler:");
  if ([engine respondsToSelector:setH]) {
    ((void (*)(id, SEL, id))objc_msgSend)(engine, setH, self);
  }
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  if (![engine respondsToSelector:en]) {
    rb_flog(@"inline：Zego 不支持 enableCustomAudioCaptureProcessing，挂不上回调");
    return NO;
  }
  id cfg = rb_zego_process_config(48000, 1);
  if (!cfg) {
    rb_flog(@"inline：拿不到 ZegoCustomAudioProcessConfig，挂不上回调");
    return NO;
  }
  @try {
    ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, YES, cfg);
  } @catch (NSException *e) {
    rb_flog(@"inline：开采集处理抛异常 %@", e.reason);
    return NO;
  }
  return YES;
}

- (void)rb_detachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) return;
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  id cfg = rb_zego_process_config(48000, 1);
  if (cfg && [engine respondsToSelector:en]) {
    @try {
      ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, NO, cfg);
    } @catch (NSException *e) {
      rb_flog(@"inline：关采集处理抛异常 %@", e.reason);
    }
  }
}

/// 当前输出是不是蓝牙（HFP/A2DP 都算）。蓝牙链路的抖动比有线大一个量级，
/// 而且 HFP 会把采样率压到 16k，延迟线要相应放宽。
- (BOOL)isBluetoothRoute {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSArray<AVAudioSessionPortDescription *> *ports =
      [rd.outputs arrayByAddingObjectsFromArray:rd.inputs];
  for (AVAudioSessionPortDescription *p in ports) {
    if ([p.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

/// 按回调采样率/路由重设恒定延迟：
///   有线 48k  → 60ms（够抹平 26ms 推理块的抖动）
///   蓝牙 HFP  → 90ms（蓝牙链路抖动大，60ms 会掉字）
/// v33：蓝牙那档从 90ms 降到 60ms。真机日志里蓝牙场景下并没有出现"必须垫 90ms
/// 才不断流"的证据，90ms 是拍脑袋给的；现在断流会自适应 +20ms 一档往上加，
/// 所以基准给低一档更合适——垫子不够它自己会长，垫多了没人替它收。
- (void)applyInlineDelayForRate:(int)sr bluetooth:(BOOL)bt {
  int delay = RB_MEANVC2_BASE_DELAY; // 260ms @48k 的 ASRC 目标水位；蓝牙/热降频靠自适应按需抬高
  _zDelayBase = delay;
  @synchronized(self) {
    _zTrimPending = 0;
    rb_asrc_reset(&_zAsrc); // v5.0.16：变速状态随延迟线一起复位（换格式/路由时环整体清空）
  }
  if (_zDelay != delay) {
    rb_flog(@"inline：延迟线 %d → %d 样本（%.0fms → %.0fms，蓝牙=%d）",
            _zDelay, delay, _zDelay / 48.0, delay / 48.0, bt ? 1 : 0);
    _zDelay = delay;
  }
}

- (BOOL)startInlineEngine {
  if (_running && _inline) {
    if (_shifter) rb_wsola_set_pitch(_shifter, (float)_pitch);
    rb_flog(@"inline：已在运行，复用 rate=%d 音调=%.1f（不重挂回调）", _sampleRate, _pitch);
    return YES;
  }
  if (_running) [self stopEngine];
  _inline = YES;
  _sampleRate = 48000; // inline 固定 48k；回调里若不一致会打日志并原样放过
  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  _loggedFirstBuf = NO;
  _zLoggedFirstOut = NO;
  _zPrimed = NO;
  // v5.0.5：开机第一次预缓冲也带 60ms 余量（出声后逐档收回），
  // 避免"刚出声就被 321ms 首块尖峰打穿"的那一串断流。
  _zCushion = RB_MEANVC2_REPRIME_EXTRA;
  _zCushionAt = 0;
  _autoRecoverTries = 0;
  _autoRecoverNextAt = 0;
  _autoRecoverring = NO;
  _zCallbacks = 0;
  _zLastSampleRate = 0;
  _zLastChannel = 0;
  _zUnderrun = 0;
  _zNeedEngineReset = NO;
  _zLoggedMv2Fallback = NO;

  // 这些缓冲现在跨通话复用（stopEngine 不释放），所以只在第一次分配
  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));
  if (!_zIn) _zIn = (float *)calloc(4096, sizeof(float));
  if (!_zOut) _zOut = (int16_t *)calloc(4096, sizeof(int16_t));
  if (!_zIn48) _zIn48 = (float *)calloc(16384, sizeof(float));
  if (!_zOut48) _zOut48 = (int16_t *)calloc(16384, sizeof(int16_t));
  _zResPhase = 0.0;
  _zOutGain = 1.0;
  _zOutGainSm = 1.0;
  _zInRmsSm = 0.0;
  _zGateSm = 1.0;
  _zLastGateLog = 0.0;
  _zPrevTail = 0.0f;
  _zPlcAmp = 0.0f;
  _zPlcNoise = 0.0f;
  _zPlcRng = 0x9E3779B9u;
  _zPlcSamples = 0;
  _zPlcEvents = 0;
  _zShortReads = 0;
  _zGapPads = 0;
  _zLateBlocks = 0;
  _zLastPushAt = 0.0;
  _zHardZeros = 0;
  _zJumpMax = 0.0f;
  _zPeakMax = 0.0f;
  _zPeakX1 = 0.0f;
  _zPeakX2 = 0.0f;
  _zLastSelfCheckAt = 0.0;
  _zWasUnderrun = NO;
  _zUnderrunEvents = 0;
  _zUnderrunSeen = 0;
  _agcGain = 1.0;
  _inSumSq = 0.0;
  _inN = 0;
  _outSumSq = 0.0;
  _outN = 0;
  _mv2LoggedBlocks = 0;
  _zCap = 48000; // 1 秒
  if (!_zRing) _zRing = (float *)calloc((size_t)_zCap, sizeof(float));
  _zRead = 0;
  _zCount = 0;
  // MeanVC2 120ms 预设内部按 120ms 块产出（约 160ms 一循环），
  // 外面再垫 40ms 预缓冲抹平抖动；真断流时自动 +20ms 一档并重新预缓冲。
  _zDelay = RB_MEANVC2_BASE_DELAY;
  _zDelayBase = RB_MEANVC2_BASE_DELAY;
  // v5.0.16：变速消费控制器初始化（±0.8% 速率、15ms 死区）
  rb_asrc_init(&_zAsrc, 0.008, 720);
  _zLastUnderrunAt = 0;
  _zTrimPending = 0;
  rb_asrc_reset(&_zAsrc); // v5.0.16：变速状态随延迟线一起复位
  _zOverflowDrops = 0;
  // v5.0.7：回落基准与溢丢速率基准都按通话清零，避免上一通的断流次数/溢丢
  // 影响这一通的"3 秒内断流已放缓"判定和遥测折算。
  _zUnderrunMark = 0;
  _zOverflowMark = 0;
  _zOverflowMarkAt = 0;
  _teleLastAt = 0;
  _teleCallStart = CFAbsoluteTimeGetCurrent();
  _teleMsSum = 0;
  _teleBlocks = 0;
  if (!_in16 || !_out16 || !_nsBuf || !_zIn || !_zOut || !_zRing || !_zIn48 || !_zOut48) {
    rb_flog(@"inline：缓冲分配失败");
    _running = NO;
    return NO;
  }

  // 跨通话复用 WSOLA/降噪上下文，只 reset，不销毁重建：挂断瞬间 Zego 音频
  // 线程可能还在上一帧回调的尾巴上，销毁/重建会变成 use-after-free。
  if (_shifter) {
    rb_wsola_reset(_shifter);
    rb_wsola_set_pitch(_shifter, (float)_pitch);
  } else {
    _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
    if (!_shifter) {
      rb_flog(@"inline：WSOLA 创建失败");
      _running = NO;
      return NO;
    }
  }

  if (_ns) {
    rb_ns_reset(_ns);
  } else {
    _ns = rb_ns_create(_sampleRate);
  }
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  [self switchVoice:_voice];
  // 请求了明星音色但模型没装成功（文件缺失/损坏、未知音色、内存不足）时
  // 明确失败，别让 Dart 以为引擎已启动：否则既不会回退 Zego 系统麦，也没有提示。
  if (_voice.length > 0 && (!_mv2Ready || !_mv2)) {
    const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "model unavailable";
    rb_flog(@"inline：MeanVC2 音色 %@ 装载失败（%s），拒绝启动并交回 Dart 回退原声",
            _voice, err && err[0] ? err : "-");
    _running = NO;
    return NO;
  }
  // 新一通从头开始：清掉上一通残留的积压样本与引擎流状态
  @synchronized(self) {
    _pendN = 0;
    _pendDropped = 0;
    _workMsTotal = 0;
    _workBlocks = 0;
  }
  [_engLock lock];
  if (_mv2) rb_meanvc2_reset(_mv2);
  [_engLock unlock];

  _running = YES;

  // 关键：会话看门狗原来只在 startEngine（AVAudioEngine 那条老链路）末尾启动，
  // 而 inline 模式根本不走 startEngine —— 等于现在 B 端唯一在用的这条链路
  // 全程没有"category 被改成 SoloAmbient 就抢回来"的保护。真机上接听时
  // audioplayers 停铃声把会话打回 SoloAmbient，就会出现"拉流 Playing、
  // 首帧已到、但一声不响"。这里把看门狗一起拉起来（函数内部幂等）。
  [self startSessionWatch];

  if (![self rb_attachZegoInlineHandler]) {
    rb_flog(@"inline：挂不上 Zego 采集回调（拿不到 ZegoExpressEngine / 配置对象）");
    _running = NO;
    return NO;
  }
  rb_flog(@"inline：已挂上 Zego 采集处理回调（48k 单声道，目标延迟 %.0fms）", _zDelay / 48.0);
  rb_log_footprint(@"inline 就绪");
  return YES;
}

// Zego 采集回调：进来的永远是 16bit PCM。这里把它换成变声后的数据。
// 注意：本回调在实时线程上，除了 memcpy 级别的活，别的都不要干。
- (void)onProcessCapturedAudioData:(unsigned char *)data
                        dataLength:(unsigned int)dataLength
                             param:(id)param
                         timestamp:(double)timestamp {
  if (!_inline || !_running || data == NULL || dataLength < 2) return;
  // 格式每帧都读：蓝牙耳机接通/断开、有线插拔都会在不重启通话的情况下
  // 把采样率从 48k 换成 16k（HFP），只读一次就会把 16k 的数据当 48k 解析，
  // 出来是倍速怪声。KVC 一次几十微秒，100Hz 调用完全吃得下。
  int sr = _zLastSampleRate;
  int ch = _zLastChannel;
  {
    int nsr = sr, nch = ch;
    // valueForKey 会把 int 装箱成 NSNumber（autorelease）。这个回调跑在 Zego 的
    // 音频线程上，那类线程不一定挂了 autorelease pool，每秒 100 次的小对象就会
    // 一直攒到通话结束——长通话里是几十 MB 的隐性增长。这里自带一个池。
    @autoreleasepool {
      @try {
        if (param) {
          id v = [param valueForKey:@"sampleRate"];
          if (v) nsr = [v intValue];
          id c = [param valueForKey:@"channel"];
          if (c) nch = [c intValue];
        }
      } @catch (NSException *e) {
      }
    }
    if (nch < 1) nch = 1;
    sr = nsr;
    ch = nch;
  }
  if (sr != _zLastSampleRate || ch != _zLastChannel) {
    BOOL first = (_zLastSampleRate == 0);
    _zLastSampleRate = sr;
    _zLastChannel = ch;
    _zResPhase = 0.0;
    @synchronized(self) {
      _zRead = 0;
      _zCount = 0;
      _zPrimed = NO;
      _zCushion = RB_MEANVC2_REPRIME_EXTRA;
      _zCushionAt = 0;
      _zTrimPending = 0;
      rb_asrc_reset(&_zAsrc); // v5.0.16：变速状态随延迟线一起复位
      // 不在这里碰 _engLock：Zego 回调是实时线程，推理线程一持有 _engLock
      // 就是 100ms+，会把这次回调整个卡住。只立个标记，让推理线程在下一块
      // 之前复位重采样器和内部输出环（旧格式残留 ~80ms 数据不能放到新格式里）。
      _zNeedEngineReset = YES;
    }
    [self applyInlineDelayForRate:sr bluetooth:[self isBluetoothRoute]];
    if (first) {
      rb_flog(@"inline：Zego 回调 采样率=%d 声道=%d（之后按这个解析）", sr, ch);
    } else {
      rb_flog(@"inline：回调格式变化 采样率=%d 声道=%d（蓝牙/路由切换），已重置延迟线", sr, ch);
    }
  }
  int16_t *pcm = (int16_t *)data;
  int total = (int)(dataLength / sizeof(int16_t));
  int frames = (ch > 1) ? total / ch : total;
  if (frames <= 0) return;
  if (frames > 16384) return; // 一帧超过 340ms 不合理，直接放过，别越界

  if (_zCallbacks == 0) {
    rb_flog(@"inline：首帧 %d 帧（%.0fms）", frames, sr > 0 ? frames * 1000.0 / sr : 0.0);
  }
  _zCallbacks++;
  if (_zCallbacks % 300 == 0) {
    // 同上：格式化字符串也是 autorelease 对象，音频线程上一样要自带池
    @autoreleasepool {
      // v5.0.16：ASRC 遥测 —— 水位/变速/贴限率。判读：
      //   水位贴着目标 → 控制器在跟；变速常年 ±0.8% 贴限 → 生产长期偏快/偏慢（时钟口径差）；
      //   断流仍 >0 → 目标水位还不够或者引擎真的在饿。
      rb_flog(@"inline 健康 回调=%d 次 采样率=%d 断流=%d 次 目标水位=%.0fms 当前水位=%.0fms "
              @"变速=%+.2f%%(%.2f~%.2f) 贴限=%ld/%ld 排水=%ld 补水=%ld 增益=%.2f",
              _zCallbacks, sr, _zUnderrunEvents, _zDelay / 48.0, _zCount / 48.0,
              _zAsrc.rate * 100.0, _zAsrc.stepMin, _zAsrc.stepMax, _zAsrc.satFrames,
              _zAsrc.calls, _zAsrc.upFrames, _zAsrc.downFrames, _zOutGainSm);
    }
  }
  // ---- 采样率对齐 ----
  // Zego 内部采集不保证 48k（可能按 16k 出回调），而整条变声链路是 48k。
  // 整数倍换算最省事也最准：16k 每个样本重复 3 次 → 48k，回程每 3 个取 1 个，
  // 等于原样还原，不会因为插值把语音磨糊。非整数倍（44100）走相位插值。
  const int kChunk = 960; // 20ms @48k
  const int cap48 = 16384;
  int n48 = 0;
  if (sr == 48000) {
    n48 = frames;
    if (n48 > cap48) return;
    for (int i = 0; i < n48; i++) _zIn48[i] = (float)pcm[i * ch] / 32768.0f;
  } else if (sr > 0 && 48000 % sr == 0) {
    int R = 48000 / sr;
    n48 = frames * R;
    if (n48 > cap48) return;
    for (int i = 0; i < frames; i++) {
      float v = (float)pcm[i * ch] / 32768.0f;
      for (int r = 0; r < R; r++) _zIn48[i * R + r] = v;
    }
  } else if (sr > 0) {
    // 非整数倍：相位累加 + 线性插值
    double step = (double)sr / 48000.0;
    n48 = (int)((frames - _zResPhase) / step) + 1;
    if (n48 <= 0 || n48 > cap48) return;
    for (int k = 0; k < n48; k++) {
      double pos = _zResPhase + k * step;
      int i0 = (int)pos;
      if (i0 >= frames) i0 = frames - 1; // pos 可能正好落在 frames 上，夹回来
      if (i0 < 0) i0 = 0;
      double fr = pos - i0;
      if (fr < 0) fr = 0;
      if (fr > 1) fr = 1;
      int i1 = i0 + 1 < frames ? i0 + 1 : frames - 1;
      float a = (float)pcm[i0 * ch] / 32768.0f;
      float b = (float)pcm[i1 * ch] / 32768.0f;
      _zIn48[k] = (float)(a + (b - a) * fr);
    }
    _zResPhase = _zResPhase + n48 * step - frames;
    if (_zResPhase < 0) _zResPhase = 0;
  } else {
    return;
  }

  // 水位目标自适应：真断流（引擎这一拍没喂上）就把 ASRC 的目标水位抬 40ms，
  // 连续 3 秒不再断就一档一档收回来。
  // v5.0.16：这里不再"丢样本"—— 目标水位只是控制器的一个参数，
  // 水位比目标高时 ASRC 会以 +0.8% 的速率把它读掉，全程波形连续、无接缝。
  {
    double now = CFAbsoluteTimeGetCurrent();
    if (_zUnderrunEvents != _zUnderrunSeen) {
      _zUnderrunSeen = _zUnderrunEvents;
      _zLastUnderrunAt = now;
      if (_zDelay < RB_MEANVC2_MAX_DELAY) {
        @synchronized(self) {
          _zDelay += 1920; // +40ms
          if (_zDelay > RB_MEANVC2_MAX_DELAY) _zDelay = RB_MEANVC2_MAX_DELAY;
        }
        rb_flog(@"inline：检测到断流(第%d次)，ASRC 目标水位抬到 %.0fms（水位 %.0fms 变速 %+.2f%%）",
                _zUnderrunEvents, _zDelay / 48.0, _zCount / 48.0, _zAsrc.rate * 100.0);
      }
    } else if (_zLoggedFirstOut && _zDelay >= _zDelayBase + 1920 &&
               now - _zLastUnderrunAt > 3.0) {
      // 连续 3 秒没断流：说明抖动过去了，把多抬的水位收回一档（40ms），
      // 否则一次预热导致的抬高会整通跟着走，用户感知就是"一直在拖"。
      int underSinceMark = 0;
      @synchronized(self) {
        int minDelay = (_zDelayBase > 0 ? _zDelayBase : RB_MEANVC2_BASE_DELAY);
        int newDelay = _zDelay - 1920;
        if (newDelay < minDelay) newDelay = minDelay;
        _zDelay = newDelay;
        _zTrimPending = 0; // ASRC 自己会把水位读到新目标，不需要丢样本，也不需要重置相位
        underSinceMark = _zUnderrunEvents - _zUnderrunMark;
        _zUnderrunMark = _zUnderrunEvents;
      }
      _zLastUnderrunAt = now;
      rb_flog(@"inline：3 秒无断流，ASRC 目标水位回落到 %.0fms（期间断流 %d 次，水位 %.0fms）",
              _zDelay / 48.0, underSinceMark, _zCount / 48.0);
    }
  }

  // 处理：48k 分块喂进去，再从延迟线取出 48k 结果
  int produced = 0;
  for (int off = 0; off < n48; off += kChunk) {
    int take = n48 - off;
    if (take > kChunk) take = kChunk;
    [self handleFloats:_zIn48 + off frames:take];
    [self popInlineOutput:_zOut48 + off count:take];
    produced = off + take;
  }
  (void)produced;

  // 回程：48k → 回调采样率
  if (sr == 48000) {
    // 直接从 _zOut48 写回：原来先拷进 _zOut(4096)，Zego 一旦给>4096 帧就是堆越界写
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else if (48000 % sr == 0) {
    int R = 48000 / sr;
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i * R];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else {
    // 非整数倍回程：同样按相位取最近点
    double step = (double)sr / 48000.0;
    int max48 = produced > 0 ? produced : 0;
    for (int i = 0; i < frames; i++) {
      int k = (int)(i / step);
      if (k >= max48) k = max48 > 0 ? max48 - 1 : 0;
      int16_t v = _zOut48[k];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  }
}

- (void)pushInlinePassthrough:(const float *)src count:(int)n {
  if (!_zRing || !src || n <= 0) return;
  if (n > _zCap) {
    src += (n - _zCap);
    n = _zCap;
  }
  @synchronized(self) {
    if (!_running) return;
    if (_zCount + n > _zCap) {
      int drop = _zCount + n - _zCap;
      if (drop > _zCount) drop = _zCount;
      _zRead = (_zRead + drop) % _zCap;
      _zCount -= drop;
      _zUnderrun += drop;
      _zWasUnderrun = YES;
    }
    int w = (_zRead + _zCount) % _zCap;
    for (int i = 0; i < n; i++) {
      _zRing[w] = src[i];
      w++;
      if (w >= _zCap) w = 0;
    }
    _zCount += n;
  }
}

- (void)pushInlineOutput:(const float *)src count:(int)n {
  if (!_zRing || !src || n <= 0) return;
  // v5.0.22：迟到块统计 + 写入侧时间轴保护所需的 gap。
  // 推理产出间隔 = 块长 + 余量 才算正常；超过 1.5 倍块长 + 50ms 就是被热降频/后台抢占拖了。
  double nowSec = CFAbsoluteTimeGetCurrent();
  double nominal = (double)n / 48000.0;
  double gapSec = (_zLastPushAt > 0.0) ? (nowSec - _zLastPushAt - nominal) : 0.0;
  if (gapSec > nominal * 0.5 + 0.05) _zLateBlocks++;
  _zLastPushAt = nowSec;
  if (n > _zCap) {
    src += (n - _zCap);
    n = _zCap;
  }
  // 输出电平归一：MeanVC2 出来的电平天生偏低（真机实测 -33~-43 dBFS，
  // 比输入还低 10 dB 以上），直接推给 Zego，SDK 的 AGC 会一路追着往上拉，
  // 对方听到的就是"忽大忽小 + 发闷"。这里按块算 RMS，慢速往 -18 dBFS 靠。
  if (_zOutGain <= 0.0) _zOutGain = 1.0;
  double rms = 0.0;
  for (int i = 0; i < n; i++) rms += (double)src[i] * (double)src[i];
  rms = sqrt(rms / (double)n);
  // 只在真的有人声时往上调增益：静音块（低于 -50dBFS）不调，改为逐块往 1.0 回收，
// 否则会把 MeanVC2 的残余底噪一路放大，听起来就是持续的"沙沙电流声"（v32 修正）。
  if (rms > 0.003) {
    // v5.0.7：目标 -18 → -20.5 dBFS、上限 3.5 → 2.2。5.0.6 的 XR 日志里块 RMS 只有
    // -31.3 dBFS，归一为了凑 -18 把增益顶到 3.06（+9.7dB，上限 3.5），
    // 等于把每个断流接缝/咔哒一起放大三倍，用户听感就是"咔咔声音很大"。
    // 压到 -20.5 dBFS 后正常语音只小 2.5dB（A 端还有 Zego 侧音量与免提增益），
    // 但咔哒峰值不再被线性放大到接近满刻度，配合下面 0.6 起拐的软膝限幅，
    // 接缝的听感从"啪"降到"沙"。
    double want = 0.094 / rms; // 目标 RMS 0.094 ≈ -20.5 dBFS
    if (want > 2.2) want = 2.2;
    if (want < 0.6) want = 0.6;
    _zOutGain = _zOutGain * 0.8 + want * 0.2;
    if (_zOutGain > 2.2) _zOutGain = 2.2;
    if (_zOutGain < 0.6) _zOutGain = 0.6;
    static int sGainLog = 0;
    if (++sGainLog % 512 == 0) {
      rb_flog(@"inline 输出归一 块RMS=%.1f dBFS 目标增益=%.2f（%.1f dB）",
              20.0 * log10(rms > 1e-7 ? rms : 1e-7), _zOutGain,
              20.0 * log10(_zOutGain));
    }
  } else {
    // v32：静音块不能"保持原增益"。上一句攒到 2.2 倍（+6.8dB）就永远挂着，
    // 模型的残余底噪被这 11dB 一直放大 —— 真机日志里采集 -58 dBFS、上行声浪
    // 却有 43.7，就是这么来的。这里每块回收 10%，向 1.0 靠。
    _zOutGain = _zOutGain * 0.9 + 1.0 * 0.1;
  }

  // v32：输入能量门。人没说话时直接把 MeanVC2 的输出压到 0：
  // MeanVC2 是 any-to-one 生成模型，静音喂进去也会"编"出一段似人声的东西，
  // 对方听到的就是变声器自己在喘气。
  // v4.0.3 fix：门作用在"引擎输出"上，而 MeanVC2 输入→输出有 ~210ms 算法
  // 延迟；原来 3.5ms 开 / 14ms 关是按 LLVC 低延迟设的，会在人闭嘴后 14ms
  // 就把 210ms 前还在路上的词尾整个切掉（吞字/句尾断崖）。改为开门快、关门
  // 慢（~52ms / ~174ms），配合输入 RMS 自身的 ~100ms 释放，尾音能完整通过。
  double gateTarget;
  // v4.0.20 fix：原 kSil=0.0022 / kOpen=0.0075 关门点偏高，话尾能量一落到
  // -42dBFS 就开始收，配合 RMS 只 ~100ms 的释放，每句话最后 100~200ms 被压掉，
  // 就是「话尾音量变小」。阈值整体下移 + 关门更慢，让尾音完整通过。
  const double kSil = 0.0012;  // ≈ -58 dBFS：确定没人在说话（更严格，不易误关）
  const double kOpen = 0.0050; // ≈ -46 dBFS：轻声说话也算（原 -42 偏高）
  if (_zInRmsSm <= kSil) {
    gateTarget = 0.0;
  } else if (_zInRmsSm >= kOpen) {
    gateTarget = 1.0;
  } else {
    gateTarget = (_zInRmsSm - kSil) / (kOpen - kSil);
  }
  if (_zGateSm < 0.0 || _zGateSm > 1.0) _zGateSm = gateTarget;

  @synchronized(self) {
    if (!_running) return;
    if (_zCount + n > _zCap) {
      int drop = _zCount + n - _zCap;
      if (drop > _zCount) drop = _zCount;
      _zRead = (_zRead + drop) % _zCap;
      _zCount -= drop;
      _zUnderrun += drop;
      // 丢掉最旧数据 = 接缝处一定爆音，让下次取数做一次淡入
      _zWasUnderrun = YES;
    }
    int w = (_zRead + _zCount) % _zCap;
    // 逐样本一阶平滑（时间常数约 25ms）。原来是"每个块直接换一个增益"，
    // 块长 100ms、增益能跳 5 倍，听感就是"滋啦滋啦"的电流声/抽气声。
    for (int i = 0; i < n; i++) {
      _zOutGainSm += (_zOutGain - _zOutGainSm) * 0.0008;
      // 开门 ~52ms（0.0004@48k）、关门 ~260ms（0.00008@48k）：
      // 与 MeanVC2 ~210ms 的流式延迟匹配，不削句尾，同时静音时不漏生成底噪。
      double coef = (gateTarget > _zGateSm) ? 0.0004 : 0.00008;
      _zGateSm += (gateTarget - _zGateSm) * coef;
      double g = _zOutGainSm * _zGateSm;
      double v = (double)src[i] * g;
      // v32：这里是硬限幅（|v|>0.98 直接拍平），真机日志里出现过"上行声浪 88.3"
      // —— 归一增益把峰顶推到接近满刻度，硬拍平的方波边沿听在 A 端就是持续的
      // 破音/电流。改成三次软膝限幅，代价是每次乘法。
      // v5.0.7：起拐 0.7 → 0.6。增益上限降到 2.2 之后峰值本来就低了，起拐提前到 0.6
      // 让断流接缝那种"一帧内从 0 跳到满幅"的瞬态先被软膝压住，而不是直接拍平成方波。
      double a = (v < 0) ? -v : v;
      if (a > 0.6) {
        double t = (a - 0.6) / 0.38;
        if (t > 1.0) t = 1.0;
        double comp = 0.6 + 0.38 * (1.5 * t - 0.5 * t * t * t);
        v = (v < 0) ? -comp : comp;
      }
      _zRing[w] = (float)v;
      if (++w == _zCap) w = 0;
    }
    _zCount += n;
  }
}

/// v5.0.22：输出质量计量 —— 每秒一行，判据写死在日志里。
///
/// 二阶差分 |x[n]-2x[n-1]+x[n-2]| 对"波形硬接"极敏感：正常语音多在 0.2 以下，
/// 一次硬接往往冲到 1 以上。所以它是"有没有咔"的客观指标，比耳朵可靠。
/// 「突降零」（上一拍 >0.02、这一拍直接 0）必须恒为 0 —— 那是断点的指纹；接缝峰 <0.50。
- (void)rb_meterOutput:(const int16_t *)dst count:(int)n {
  float x2 = _zPeakX2, x1 = _zPeakX1;
  float pk = _zPeakMax;
  for (int i = 0; i < n; i++) {
    float v = (float)dst[i] / 32767.0f;
    float d = fabsf(v - 2.0f * x1 + x2);
    if (d > pk) pk = d;
    // 单样本跳变 |x[n]-x[n-1]|：正常语音在 0.1 以下，硬接/补零边沿会冲到 0.3 以上。
    // （注意：平滑的过零也会经过 0，所以"某一点等于 0"不算指标，跳变幅度才算。）
    float j = fabsf(v - x1);
    if (j > _zJumpMax) _zJumpMax = j;
    x2 = x1;
    x1 = v;
  }
  _zPeakX2 = x2;
  _zPeakX1 = x1;
  _zPeakMax = pk;
  double now = CFAbsoluteTimeGetCurrent();
  if (now - _zLastSelfCheckAt >= 1.0 && _zCallbacks > 0) {
    _zLastSelfCheckAt = now;
    // 这条日志在音频线程里生成：只做字符串拼装，落盘丢给后台队列。
    // 直接 rb_flog 会在渲染回调里写文件（毫秒级阻塞），本身就能制造一次欠载。
    NSString *msg = [NSString
        stringWithFormat:@"[audio] 欠载=%d 补PLC=%d次/%dms 半块补=%d 写侧补=%d 补零=%d "
                         @"溢出丢=%d 迟到块=%d 跳变峰=%.3f 接缝峰=%.3f 水位=%.0fms 变速=%.3f~%.3f",
                         _zUnderrunEvents, _zPlcEvents, _zPlcSamples / 48, _zShortReads,
                         _zGapPads, _zHardZeros, _zOverflowDrops, _zLateBlocks, (double)_zJumpMax,
                         (double)_zPeakMax, (double)_zCount / 48.0, _zAsrc.stepMin,
                         _zAsrc.stepMax];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      rb_flog(@"%@", msg);
    });
    _zPeakMax = 0.0f;
    _zJumpMax = 0.0f;
  }
}

/// 恒延迟取数：缓冲不够 _zDelay 就先出静音，绝不把时间轴拉歪。
- (int)popInlineOutput:(int16_t *)dst count:(int)n {
  int got = 0;
  @synchronized(self) {
    // ================= v5.0.16：变速消费（ASRC）=================
    // 前面 5.0.4~5.0.15 的所有版本都在用"丢样本"纠正时钟：延迟线回落时从环头丢
    // 20ms、积压时再丢 20ms 做修剪。每一次丢都是一次波形硬接，A 端听到的"咔"就是它。
    // 5.0.14 的 XR 日志把因果钉死了：67.7 秒里 17 次丢帧 + 19 次断流，其中 14 次断流
    // 都发生在"丢帧后 0.34 秒"（收回 → 余量只剩 120ms → 尖峰吃掉 → 断流 → 又放宽），
    // 是一个自激的极限环。
    //
    // 现在换成：消费端按 ±0.8%（≈14 音分，语音里听不出）的可变速率读环，
    // 水位高读快一点、低读慢一点，用 Catmull-Rom 三次插值保持波形连续。
    // 这样"时钟偏差"被速率吸收，样本一个不丢、静音一个不填，接缝从此恒为 0。
    int needFrame = n + (n >> 5) + 8; // 本帧最坏情况要读掉的样本（步长上限约 1.016F）
    int need = _zPrimed ? needFrame : (_zDelay + needFrame);
    if (_zRing && _zCount >= need && _zCount >= 3) {
      double step = rb_asrc_update(&_zAsrc, _zCount, _zDelay, n);
      int r = _zRead;
      double frac = _zAsrc.frac;
      for (int i = 0; i < n; i++) {
        float v = rb_asrc_interp(_zRing, _zCap, r, frac);
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        dst[i] = (int16_t)(v * 32767.0f);
        frac += step;
        while (frac >= 1.0) {
          frac -= 1.0;
          if (++r == _zCap) r = 0;
          _zCount--;
        }
      }
      _zRead = r;
      _zAsrc.frac = frac;
      if (_zCount < 0) _zCount = 0; // 防御：步长上限已经保证不会读穿，这里只兜底
      got = n;
      // 从断流里恢复：从上一个样本淡入，避免波形硬接造成的"咔哒"。
      // v5.0.5：6ms 线性 → 12ms 升余弦（线性淡入在两端仍有斜率突变，听感偏"啪"）。
      // v5.0.7：12ms → 4ms（192 样本）。Zego 回调一块只有 10ms（480 样本），
      // 12ms 的淡入等于整块都在斜坡上，人声起始被"抹平"，听感是"咕—咔"；
      // 4ms 足够消掉硬接的瞬态，又不会削掉字头。配合下面 5ms 淡出，接缝总长 ≤5ms。
      if (_zWasUnderrun) {
        _zWasUnderrun = NO;
        int fade = n < 192 ? n : 192;
        for (int i = 0; i < fade; i++) {
          float a = 0.5f - 0.5f * cosf((float)M_PI * (float)i / (float)fade);
          float v = _zPrevTail * (1.0f - a) + (float)dst[i] * a;
          if (v > 0.999f) v = 0.999f;
          if (v < -0.999f) v = -0.999f;
          dst[i] = (int16_t)(v * 32767.0f);
        }
      }
      // 读满一帧 = 正常输出：把 PLC 振幅清零，下次真断流时从"当前尾部"起算，
      // 而不是沿用上一次断流遗留下来的低振幅（那会听起来先"下陷"再衰减）。
      _zPlcAmp = 0.0f;
      [self rb_meterOutput:dst count:n];
      _zPrevTail = (float)dst[n - 1] / 32767.0f;
      _zPrimed = YES;
      if (!_zLoggedFirstOut) {
        _zLoggedFirstOut = YES;
        rb_flog(@"inline：开始出变声后的声音（ASRC 目标水位 %.0fms，变速 ±%.1f%%）",
                _zDelay / 48.0, _zAsrc.maxRate * 100.0);
      }
    } else if (_zRing && _zPrimed && _zCount >= 240) {
      // ===== v5.0.22：迟到块不再整块丢弃 =====
      // 旧逻辑只有「够整帧」和「整帧断流」两种，差 2ms 也要丢掉整 10ms 块，
      // 把一个小抖动放大成一整块静音。现在把手里有的全读出来（步长锁 1.0），
      // 缺的尾巴用 PLC 补，静音洞缩到真正缺的那几毫秒。
      int r = _zRead;
      double frac = _zAsrc.frac;
      int i = 0;
      for (; i < n && _zCount > 4; i++) { // Catmull-Rom 要看 r-1..r+2，留 5 个样本当边界
        float v = rb_asrc_interp(_zRing, _zCap, r, frac);
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        dst[i] = (int16_t)(v * 32767.0f);
        frac += 1.0;
        while (frac >= 1.0) {
          frac -= 1.0;
          if (++r == _zCap) r = 0;
          _zCount--;
        }
      }
      _zRead = r;
      _zAsrc.frac = frac;
      if (_zCount < 0) _zCount = 0;
      float amp = (i > 0) ? (float)dst[i - 1] / 32767.0f : _zPrevTail;
      uint32_t rng = _zPlcRng;
      float nz = _zPlcNoise;
      for (int k = i; k < n; k++) {
        amp *= 0.9975f;
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        float w = (float)((int32_t)(rng >> 9)) / 4194304.0f - 1.0f;
        nz += 0.10f * (w - nz);
        float v = amp + nz * 0.008f;
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        dst[k] = (int16_t)(v * 32767.0f);
      }
      _zPlcNoise = nz;
      _zPlcRng = rng;
      _zPlcAmp = amp;
      if (n > i) {
        _zPlcSamples += (n - i);
        _zPlcEvents++;
      }
      _zWasUnderrun = YES; // 下一块开头升余弦接回，避免硬接
      _zShortReads++;
      _zPrevTail = (float)dst[n - 1] / 32767.0f;
      [self rb_meterOutput:dst count:n];
      got = n;
    } else {
      _zUnderrun += n;
      // 关键：起通话头几十毫秒还没攒够水位，是设计内预热，不计断流。
      // v5.0.16：**不再重新预缓冲**。旧版断流后要把水位重新攒满（260ms）才出声，
      // 于是一次 20ms 的欠载会被放大成 260ms 的静音洞 —— 那才是最响的一声"咔"。
      // 现在只要有整帧就立刻续上（上面的 _zPrimed 保持为 YES），静音洞只剩真正缺的那点。
      if (_zPrimed) {
        _zUnderrunEvents++;
        _zLastUnderrunAt = CFAbsoluteTimeGetCurrent();
      }
      _zWasUnderrun = YES;
    }
  }
  if (got == 0) {
    // ================= v5.0.22：断流用 PLC 顶过去，绝不补零 =================
    // 旧写法是「5ms 淡出 + 其余写 0」。淡出没错，错在 0：零是波形里最硬的落差，
    // 每断一次就是一声"啪"，而且下一块淡入的起点也在 0 附近，两个落差叠一起更响。
    //
    // 现在：尾音 20ms 衰 -20dB，之后按 tau≈0.5s 慢衰（长断流不会突然"死寂"），
    // 再叠一路 -58dB 的一阶低通噪声（舒适噪声，人耳习惯"有底噪"）。
    // 结果：同样的欠载，听感从"啪"变成"轻微发闷半秒"，恢复时还能从 PLC 尾音续上。
    if (_zPlcAmp <= 0.0f && _zPrevTail != 0.0f) _zPlcAmp = _zPrevTail;
    float amp = _zPlcAmp;
    uint32_t rng = _zPlcRng;
    float nz = _zPlcNoise;
    for (int i = 0; i < n; i++) {
      amp *= (i < 960) ? 0.9975f : 0.99996f; // 0~20ms 快衰，之后慢衰
      rng ^= rng << 13;
      rng ^= rng >> 17;
      rng ^= rng << 5;
      float w = (float)((int32_t)(rng >> 9)) / 4194304.0f - 1.0f; // -1~1
      nz += 0.10f * (w - nz);                                    // 一阶低通 → 低频噪声
      float v = amp + nz * 0.008f;                                // 噪声约 -60dBFS
      if (v > 0.999f) v = 0.999f;
      if (v < -0.999f) v = -0.999f;
      dst[i] = (int16_t)(v * 32767.0f);
    }
    _zPlcAmp = amp;
    _zPlcNoise = nz;
    _zPlcRng = rng;
    _zPlcSamples += n;
    _zPlcEvents++;
    _zPrevTail = (float)dst[n - 1] / 32767.0f;
    [self rb_meterOutput:dst count:n];
  }
  return got;
}

- (BOOL)startEngine {
  return [self startEngineWithSessionSetup:YES];
}

- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup {
  if (_running && _engine) {
    // 预热已经起好引擎：这里只做音调同步，不能再 setActive —— Zego 此刻正在
    // 为自己那套 IO 激活会话，两边同时 setActive 会互相等，主线程被看门狗打死就是闪退。
    if (_shifter) {
      rb_wsola_set_pitch(_shifter, (float)_pitch);
    }
    rb_flog(@"引擎已在运行，复用 rate=%d，音调同步为 %.1f 半音（不重复激活会话）",
            _sampleRate, _pitch);
    return YES;
  }
  if (_running) return YES;

  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  rb_flog(@"startEngine 开始（麦克风权限=%d，0=未决 1=拒绝 2=允许）",
          rb_perm_int());
  rb_log_footprint(@"起引擎前");
  NSError *err = nil;
  if (doSessionSetup) {
    // 只有第一次起引擎（接听前）才动会话。通话中重启引擎一律不碰会话，
    // 否则 setActive/setCategory 会把 Zego 正在用的输出单元拆掉重建，
    // 表现就是对方的声音一声都没有。
    [self applySessionCategory:YES];
  }

  _engine = [[AVAudioEngine alloc] init];
  if (!_engine) return NO;

  AVAudioInputNode *input = [_engine inputNode];

  // 系统级 VPIO：自带 AEC/AGC/NS。
  // 切到 Zego 自定义采集后，Zego 的 3A 不再作用于此链路，必须在这里补上。
  if (@available(iOS 13.0, *)) {
    if (!_vpioWanted) {
      // VoiceProcessingIO 会独占 I/O 单元。真机 09:31 的日志：拉流 Playing、
      // 路由 Receiver、系统音量 1.00，却一声都听不到——Zego 自己的播放被 VPIO
      // 掐掉了。先关掉换回正常通话，回声后面单独治。
      rb_flog(@"VPIO 已按开关关闭：裸采集（AEC 交给 Zego 侧）");
    } else {
      NSError *vpErr = nil;
      rb_flog(@"开始启用 VPIO");
      if ([input setVoiceProcessingEnabled:YES error:&vpErr]) {
        // AGC 必须留开：关掉之后 VPIO 不再把话筒抬到可用电平，采集只剩底噪级，
        // 对面听着像"没声音"，这点电平进 MeanVC2 又会被硬放大成电音。
        if ([input respondsToSelector:@selector(setVoiceProcessingAGCEnabled:)]) {
          [input setVoiceProcessingAGCEnabled:YES];
          rb_flog(@"VPIO 已启用（AEC + 系统 AGC 开）");
        } else {
          rb_flog(@"VPIO 已启用（系统 AEC/AGC/NS 默认）");
        }
      } else if (vpErr) {
        rb_flog(@"VPIO 启用失败: %@", vpErr.localizedDescription);
      } else {
        rb_flog(@"VPIO 启用失败（无错误信息）");
      }
    }
  }

  AVAudioFormat *fmt = [input inputFormatForBus:0];
  if (!fmt || fmt.channelCount == 0 || fmt.sampleRate <= 0) {
    _engine = nil;
    return NO;
  }

  if (_shifter) {
    rb_wsola_destroy(_shifter);
  }
  _sampleRate = (int)fmt.sampleRate;

  // 采样率不是 48000 时不再重建引擎（重建会重置 VPIO 和整个音频链路，
  // 通话中那一下直接让对方的声音消失）。改成：这一通不加载 MeanVC2，
  // 用 WSOLA 顶着；WSOLA 本身是按实际采样率建的，不会走音。
  if (_sampleRate != 48000) {
    rb_flog(@"采集格式 %d Hz 不是 48000：这一通不加载 MeanVC2（避免走音），走 WSOLA", _sampleRate);
  }

  _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
  if (!_shifter) {
    _engine = nil;
    return NO;
  }

  [self switchVoice:_voice];

  // 降噪：放在 WSOLA / RVC 之前，先把底噪压掉，升调后就不会连底噪一起放大
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  _ns = rb_ns_create(_sampleRate);
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));

  // 耳返通道：把变声后的 PCM 从本机扬声器/听筒放出来。
  // 单独挂一个 player node 进 mainMixer，和采集共用同一个 engine，
  // 不额外占用一套 I/O。
  if (!_playFmt) {
    _playFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:fmt.sampleRate
                                                             channels:1];
  }
  if (!_playFmt) {
    _engine = nil;
    return NO;
  }
  // 起引擎时一律只建「纯采集」图，绝不挂 player。
  // 一旦挂上，AVAudioEngine 就从纯采集变成全双工，会和 Zego 的远端播放抢同一套
  // 音频 IO（v16 真机：客户端起引擎 → 右侧声浪恒 0.0，双方全哑）。
  // 耳返只在用户真的打开时由 setSidetone 动态 attach（见下）。
  // 注意：这里不看 _sidetoneOn —— 它可能是上一通遗留的 YES，照着建就又变全双工了。

  __weak RbVoicePlugin *weakSelf = self;
  [input installTapOnBus:0
               bufferSize:480
                   format:fmt
                    block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    @autoreleasepool {
      RbVoicePlugin *strong = weakSelf;
      if (!strong || !strong->_running) return;
      [strong handleBuffer:buffer];
    }
  }];

  [_engine prepare];
  _running = YES;
  [_engine startAndReturnError:&err];
  if (err) {
    rb_flog(@"引擎启动失败: %@", err.localizedDescription);
    [input removeTapOnBus:0];
    _engine = nil;
    _running = NO;
    if (_shifter) {
      rb_wsola_destroy(_shifter);
      _shifter = NULL;
    }
    return NO;
  }
  rb_flog(@"引擎启动完成 rate=%d 耳返=%@ 输出=%d（0=仅采集，不占输出通道）",
          _sampleRate, _sidetoneOn ? @"待打开" : @"关", _selfPlayer ? 1 : 0);
  [self startSessionWatch];
  rb_log_footprint(@"起引擎后");
  return YES;
}

// ---------------- MeanVC2 输入电平归一 ----------------

/// MeanVC2 是 any-to-one，训练语料电平是固定的，喂进去的电平偏了音色就崩：
/// 低电平会被模型硬放大成电音，高电平又被输出限幅压扁。系统 AGC 的落点
/// 各机型各家环境都不一样，这里在进模型前再拉一次，目标 -20 dBFS。
/// 慢速平滑（每块 5%，约 2 秒收敛），不会出抽吸感。
- (void)normalizeForMeanvc2:(const float *)in count:(int)n out:(float *)dst {
  double sq = 0.0;
  for (int i = 0; i < n; i++) sq += (double)in[i] * (double)in[i];
  double rms = (n > 0) ? sqrt(sq / (double)n) : 0.0;
  // v32：门控用的"人到底有没有在说话"，必须取乘输入增益之前的原始电平。
  // 取完输入增益后的值会被 _agcGain 抬到 -20dBFS，门就永远是开的。
  // 上升快（0.5）、下落慢（0.2）：句首不被削，句尾跟着收。
  // v4.0.20 fix：下落 0.2→0.12（释放时间 ~100ms→~160ms），话尾 RMS 多撑一段，
  // 配合 gate 关门放缓，每句话结尾不再被门提前压掉。
  if (rms > _zInRmsSm) {
    _zInRmsSm += (rms - _zInRmsSm) * 0.5;
  } else {
    _zInRmsSm += (rms - _zInRmsSm) * 0.12;
  }
  // 只在"确实有人在说话"时调整：低于 -46dBFS 当静音处理，免得把底噪抬成噪音
  if (rms > 0.005) {
    double target = 0.10; // -20 dBFS
    double g = target / rms;
    if (g < 0.5) g = 0.5;
    // 补偿上限从 8 倍(+18dB) 收到 3 倍(+9.5dB)：8 倍是拿"听得见"换"底噪一起放大"，
    // 模型吃进抬了 18dB 的底噪，出来就是持续的电流声。
    if (g > 3.0) g = 3.0;
    if (_agcGain < 0.01) _agcGain = g;
    _agcGain += (g - _agcGain) * 0.12;
  }
  float gg = (_agcGain > 0.01) ? (float)_agcGain : 1.0f;
  for (int i = 0; i < n; i++) {
    float v = in[i] * gg;
    if (v > 0.99f) v = 0.99f;
    if (v < -0.99f) v = -0.99f;
    dst[i] = v;
  }
}

// ---------------- 耳返 ----------------

/// 把一帧变声后的 PCM 排进本地播放器。
/// 只在用户开了耳返时执行；积压超过 250ms 就丢掉这一帧，宁可少一段也不越拖越久。
- (void)feedSidetone:(const int16_t *)pcm count:(int)n {
  if (!_sidetoneOn || !_playFmt || n <= 0) return;
  // 这个方法跑在采集中断线程 / RVC 队列上，而开耳返会从 _engineQueue
  // attach/detach 同一个 node —— 必须用同一把锁，否则 iOS 上直接抛异常。
  @synchronized(self) {
    if (!_selfPlayer) return;
  if (_sidPending > _sampleRate / 4) return;
  AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_playFmt
                                                        frameCapacity:(AVAudioFrameCount)n];
  if (!buf || !buf.floatChannelData) return;
  buf.frameLength = (AVAudioFrameCount)n;
  float *dst = buf.floatChannelData[0];
  for (int i = 0; i < n; i++) dst[i] = (float)pcm[i] / 32768.0f;
  _sidPending += n;
  __weak RbVoicePlugin *weakSelf = self;
  [_selfPlayer scheduleBuffer:buf completionHandler:^{
    RbVoicePlugin *st = weakSelf;
    if (st) st->_sidPending -= n;
  }];
  }
}

/// 自检音：接听后放一声 880Hz/250ms。
/// 听不到这一声，说明本机输出链路（会话/路由/设备）有问题，跟对方无关；
/// 听得到但对方没声，就把责任明确划到对方的发送端。
/// v18：改用独立的 AVAudioPlayer + 临时 WAV，不再依赖采集引擎的 player node。
/// 因为 v17 起引擎默认只建采集图，player node 不存在，旧实现会永远「跳过」。
- (void)playProbe {
  dispatch_async(_engineQueue, ^{
    const int sr = 48000;
    const int n = sr / 4;            // 250ms
    const int fade = sr / 50;        // 20ms
    NSMutableData *wav = [NSMutableData data];
    // WAV 头（16bit / 单声道 / 48k）
    uint32_t chunkSize = 36 + n * 2;
    uint32_t fmtLen = 16;
    uint16_t fmt = 1, ch = 1, bps = 16;
    uint32_t byteRate = sr * ch * bps / 8;
    uint16_t align = ch * bps / 8;
    uint32_t dataLen = n * 2;
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&fmtLen length:4];
    [wav appendBytes:&fmt length:2];
    [wav appendBytes:&ch length:2];
    [wav appendBytes:&sr length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&align length:2];
    [wav appendBytes:&bps length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataLen length:4];
    for (int i = 0; i < n; i++) {
      double t = (double)i / (double)sr;
      float env = 1.0f;
      if (i < fade) env = (float)i / (float)fade;
      if (i > n - fade) env = (float)(n - i) / (float)fade;
      int16_t v = (int16_t)(0.22f * env * sin(2.0 * M_PI * 880.0 * t) * 32767.0f);
      [wav appendBytes:&v length:2];
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rb_probe.wav"];
    if (![wav writeToFile:path atomically:YES]) {
      rb_flog(@"自检音失败：临时 WAV 写不进去");
      return;
    }
    NSError *e = nil;
    self->_probePlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path]
                                                                error:&e];
    if (!self->_probePlayer) {
      rb_flog(@"自检音失败：%@", e.localizedDescription);
      return;
    }
    self->_probePlayer.volume = 1.0;
    [self->_probePlayer play];
    rb_flog(@"自检音已播放 880Hz/250ms（独立播放器，听不到=本机输出链路坏了）");
  });
}

// ---------------- 采集回调 ----------------

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
  int frames = (int)buffer.frameLength;
  if (frames <= 0) return;
  if (!buffer.floatChannelData) return;
  const float *src = buffer.floatChannelData[0];

  // iOS 12 的输入节点不理 bufferSize，一次就丢 4800 帧（100ms）过来；
  // 而 WSOLA / MeanVC2 的内部缓冲都按 20ms 以内设计。直接把 4800 帧
  // 塞进 rb_wsola_process 会踩坏它的内部缓冲——真机崩溃现场就是这个：
  //   Thread 30 Crashed，rb_voice +51388 / +53652 / +53792，
  //   上层是 AVFAudio 的 RealtimeMessenger.mServiceQueue，SIGSEGV。
  // 统一在入口切成 ≤960 帧（20ms @48k）再往下走，三条路径都受益。
  const int kChunk = 960;
  if (frames <= kChunk) {
    [self handleFloats:src frames:frames];
    return;
  }
  for (int off = 0; off < frames; off += kChunk) {
    int n = frames - off;
    if (n > kChunk) n = kChunk;
    [self handleFloats:src + off frames:n];
  }
}

- (void)handleFloats:(const float *)src frames:(int)frames {

  // 采集电平观测：太低对面听不见，太高 MeanVC2 会被压出电音。每 3 秒报一次均值。
  {
    double sq = 0.0;
    for (int i = 0; i < frames; i++) sq += (double)src[i] * (double)src[i];
    _inSumSq += sq;
    _inN += frames;
    if (_inN >= 48000) {
      double rms = sqrt(_inSumSq / (double)_inN);
      double db = 20.0 * log10(rms > 1e-7 ? rms : 1e-7);
      rb_flog(@"采集电平 RMS=%.1f dBFS（-45以下对面基本听不见，-12以上容易压爆）", db);
      _inSumSq = 0.0;
      _inN = 0;
    }
  }
  BOOL mv2On = (_mv2Ready && _mv2);
  BOOL wantModel = (_voice.length > 0);
  BOOL modelUnavailable = wantModel && !mv2On;
  if (modelUnavailable && !_zLoggedMv2Fallback) {
    _zLoggedMv2Fallback = YES;
    rb_flog(@"inline：MeanVC2 音色 %@ 不可用（运行期失效或未就绪），本通降级为原声直通",
            _voice);
  }
  if (!_loggedFirstBuf) {
    _loggedFirstBuf = YES;
    rb_flog(@"收到第一帧麦克风数据 frames=%d 路径=%@ 音色=%@ 降噪=%d/%d 音调=%.1f半音",
            frames,
            mv2On ? @"MeanVC2" : (modelUnavailable ? @"原声直通(MeanVC2不可用)" : @"WSOLA/原声"),
            _voice.length ? _voice : @"-", _nsOn, _nsLevel, _pitch);
    rb_log_footprint(@"首帧");
  }

  // 降噪在源头做：WSOLA 升调会把底噪一起抬上去。
  // 但 MeanVC2 不走这条：模型吃的是干净语料，前面再削一遍谱包络，
  // 气息和泛音没了，出来就是"闷、糊、像变声器"。降噪只留给老链路。
  // 降噪关时也不调用，保证原声路径不被 100Hz 高通染色。
  const float *proc = src;
  if (_nsOn && _ns && _nsBuf && !mv2On) {
    rb_ns_process(_ns, src, _nsBuf, frames);
    proc = _nsBuf;
  }

  // 原声/引擎不可用：不做 WSOLA（pitch=0 的 OLA 仍是带延迟和梳状染色的处理，不是直通）。
  // 4.0 只走 inline；这里直接写回延迟环，保留原采样值。
  if (!mv2On && _inline && (!wantModel || modelUnavailable)) {
    float tmp[1024];
    for (int off = 0; off < frames; off += 1024) {
      int m = frames - off;
      if (m > 1024) m = 1024;
      for (int i = 0; i < m; i++) tmp[i] = proc[off + i];
      [self pushInlinePassthrough:tmp count:m];
    }
    return;
  }

  if (frames > _cap) {
    int newCap = frames * 2;
    // 三个 realloc 必须逐个落地再判：连在一起写"先都 realloc 再一起判断"的话，
    // 第一个成功、第二个失败时旧指针已经被 free，而我们 return 之前没把新指针
    // 赋回去 —— 之后 _in16 就是野指针，下一次回调写进去直接崩（或 double free）。
    int16_t *a = (int16_t *)realloc(_in16, (size_t)newCap * sizeof(int16_t));
    if (!a) return;
    _in16 = a;
    int16_t *b = (int16_t *)realloc(_out16, (size_t)newCap * sizeof(int16_t));
    if (!b) return; // _in16 已升级，_cap 未变，本轮放弃处理但状态是自洽的
    _out16 = b;
    float *c = (float *)realloc(_nsBuf, (size_t)newCap * sizeof(float));
    if (!c) return;
    _nsBuf = c;
    _cap = newCap;
  }

  if (mv2On) {
    if (_nsBuf) {
      // MeanVC2 走这个：先把电平拉到 -20 dBFS 再进模型
      [self normalizeForMeanvc2:proc count:frames out:_nsBuf];
      [self enqueueFloats:_nsBuf count:frames];
    } else {
      [self enqueueFloats:proc count:frames];
    }
    return;
  }

  if (!_shifter) return;

  for (int i = 0; i < frames; i++) {
    float v = proc[i];
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    _in16[i] = (int16_t)(v * 32767.0f);
  }

  CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
  // 分块喂：rb_wsola 内部输入环只有 IN_CAP=4096，Zego 在某些机型/采样率下
  // 一次给 4800 帧，多出来的部分会被它静默丢掉（不报错、不返回错误），
  // 听感就是「上行吞字、一顿一顿」。process 是 1:1 输出，分块拼接是安全的。
  int outFrames = 0;
  {
    const int kFeedMax = 4096;
    for (int off = 0; off < frames; off += kFeedMax) {
      int n2 = frames - off;
      if (n2 > kFeedMax) n2 = kFeedMax;
      outFrames += rb_wsola_process(_shifter, _in16 + off, n2, _out16 + outFrames);
    }
  }
  double costMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
  _wsolaMsTotal += costMs;
  _wsolaBlocks++;
  if (costMs > _wsolaMaxMs) _wsolaMaxMs = costMs;
  if (_wsolaBlocks % 300 == 0) {
    // 300 块 × 10ms = 3 秒实时；平均耗时必须远小于 10ms，否则一定积压
    rb_flog(@"WSOLA 路径 平均%.2fms 峰值%.2fms / 块(预算10ms) 降噪=%d/%d",
            _wsolaMsTotal / 300.0, _wsolaMaxMs, _nsOn, _nsLevel);
    _wsolaMsTotal = 0;
    _wsolaBlocks = 0;
    _wsolaMaxMs = 0;
  }
  if (outFrames <= 0) return;

  [self feedSidetone:_out16 count:outFrames];

  if (_inline) {
    // inline：结果直接进延迟线，由 Zego 采集回调取走，不再走 Dart 中转。
    // 原来这里固定只取前 1024 个样本，而 Zego 在部分机型/采样率下一次回调
    // 是 4800 帧（100ms）——等于每帧丢掉 79% 的音频，上行严重吞字，
    // 延迟线还一路欠载（听着就是忽断忽续 + 电流感）。这里改成按 1024 分块推。
    float tmp[1024];
    for (int off2 = 0; off2 < outFrames; off2 += 1024) {
      int m = outFrames - off2;
      if (m > 1024) m = 1024;
      for (int i = 0; i < m; i++) tmp[i] = (float)_out16[off2 + i] / 32768.0f;
      [self pushInlineOutput:tmp count:m];
    }
    return;
  }

  NSData *payload = [NSData dataWithBytes:_out16
                                   length:(NSUInteger)outFrames * sizeof(int16_t)];
  // 原来投到 main queue：界面一帧卡住（列表滚动、弹窗动画），PCM 就排队，
  // 玩家听到的是越来越长的延迟。改到专用串行队列，音频链路和 UI 彻底解耦。
  FlutterMethodChannel *ch = _channel;
  dispatch_async(_pcmQueue, ^{
    if (ch) [ch invokeMethod:@"pcm" arguments:payload];
  });
}

// ---------------- MeanVC2 工作线程 ----------------

/// v5.0.5：变声链路运行期掉线的统一出口 —— 落盘 + 通知 Dart。
/// Dart 侧收到后把 voiceFallbackReason 设成这句话，B 端通话页就会出红字，
/// 不再出现"引擎 21:04 就挂了、用户 21:13 挂断都不知道"的情况。
/// v5.0.5：接听前把整条 ONNX 链空跑一遍。
/// 真机日志（5.0.4 / XR）里 `MeanVC2 路径 … 峰值=321.1ms` —— 首块的 321ms 尖峰
/// 落在通话里，48ms 的垫子必然被打穿，紧接着就是 8 次连环断流（A 端听到的"咔咔"）。
/// 这里在 prewarm（接听前 5 秒左右）用 480ms 静音把 content/DiT/vocoder 三段都跑热，
/// 再 reset 流状态，正式通话从零开始，首块不再有冷启动尖峰。
- (void)warmupEngine {
  float in[RB_WORK_CHUNK];
  memset(in, 0, sizeof(in));
  float out[RB_WORK_CHUNK * 2];
  CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
  int total = 0;
  [_engLock lock];
  rb_meanvc2 *mv2 = _mv2;
  if (mv2 && rb_meanvc2_is_ready(mv2)) {
    // 24 × 20ms = 480ms：够 fbank 出满 19 帧窗、content 跑 3 次、DiT 出 2 块、vocoder 跑 2 次
    for (int i = 0; i < 24; i++) {
      total += rb_meanvc2_process(mv2, in, RB_WORK_CHUNK, out, RB_WORK_CHUNK * 2);
    }
    rb_meanvc2_reset(mv2); // 空跑出来的流状态不能带进正式通话
    rb_meanvc2_sections(mv2, NULL, NULL, NULL, NULL, NULL, NULL, 1);
    rb_meanvc2_reset_stats(mv2);
  }
  [_engLock unlock];
  if (total > 0 || mv2) {
    rb_flog(@"prewarm：引擎空跑 480ms 完成（耗时 %.0fms，产出 %d 样本 / 温暖后复位）",
            (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, total);
  }
}

- (void)notifyVoiceFallback:(NSString *)reason {
  if (reason.length == 0) return;
  rb_flog(@"变声不可用：%@", reason);
  FlutterMethodChannel *ch = _channel;
  if (!ch) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [ch invokeMethod:@"voiceFallback" arguments:reason];
  });
}

- (void)enqueueFloats:(const float *)src count:(int)frames {
  @synchronized(self) {
    // 积压上限 1 秒（48k）：原来 4 秒，推理万一跟不上（热降频）会攒 4 秒旧语音，
    // 恢复后一口气变声出来 = 对方听到 4 秒前的自己，且环被顶到 1 秒延迟下不来。
    // v5.0.5：1 秒 → 200ms。真机日志（4.0.42 那通 12 分钟）里 RTF 一到 1.15，
    // 积压就常年顶在 48000（1 秒），B→A 端到端因此稳定多出 1 秒延迟，
    // 而且每 3 秒还要丢 2 万个样本（丢一处就是一声咔）。收到 200ms 后延迟不再随时间涨。
    const int maxPend = 9600;
    if (_pendN + frames > maxPend) {
      int drop = _pendN + frames - maxPend;
      if (drop > _pendN) drop = _pendN;
      if (drop > 0) {
        // v5.0.5：一次只丢 160 个样本（3.3ms，正好一个 fbank hop，帧对齐不会乱）。
        // 原来一次丢几十毫秒 —— 丢 20ms 语音是一个音节被剪，听感就是"咔"；
        // 丢 3.3ms 只是一点毛刺，RTF 略大于 1 时从"卡顿"降到"略微涩"。
        if (drop > 160) drop = 160;
        memmove(_pend, _pend + drop, (size_t)(_pendN - drop) * sizeof(float));
        _pendN -= drop;
        _pendDropped += drop;
      }
    }
    if (_pendCap < _pendN + frames) {
      int n = (_pendN + frames) * 2;
      float *p = (float *)realloc(_pend, (size_t)n * sizeof(float));
      if (!p) return;
      _pend = p;
      _pendCap = n;
    }
    memcpy(_pend + _pendN, src, (size_t)frames * sizeof(float));
    _pendN += frames;
    if (_busy) return;
    _busy = YES;
  }
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_async(_workQueue, ^{
    [weakSelf drainEngine];
  });
}

// 当前引擎还有多少 48k 样本可读
- (int)enginePending {
  @synchronized(self) {
    if (_mv2Ready && _mv2) return rb_meanvc2_pending(_mv2);
    return 0;
  }
}

// 当前引擎还没凑满一片的样本数
- (int)enginePartial {
  @synchronized(self) {
    if (_mv2Ready && _mv2) return rb_meanvc2_partial(_mv2);
    return 0;
  }
}

/// v5.0.6：通话中引擎失效后的自动重建（带退避）。
/// 只在 _mv2Ready=NO 且正在 inline 通话、且本通有目标音色时才动作；
/// 正常通话时每块只多一次 BOOL 判断。
- (void)autoRecoverIfNeeded {
  if (_mv2Ready && _mv2) return;
  if (!(_running && _inline)) return;
  if (_voice.length == 0) return; // 本通就是原声，不自动装模型
  if (_autoRecoverring) return;
  double now = CFAbsoluteTimeGetCurrent();
  if (_autoRecoverNextAt == 0) {
    _autoRecoverNextAt = now + 5.0; // 先给 5 秒缓冲：可能是格式切换/短时故障，别急着重装
    return;
  }
  if (now < _autoRecoverNextAt) return;
  if (_autoRecoverTries >= 3) return;
  _autoRecoverring = YES;
  _autoRecoverTries++;
  static const double back[3] = {5.0, 30.0, 120.0};
  int bi = _autoRecoverTries - 1;
  if (bi > 2) bi = 2;
  _autoRecoverNextAt = now + back[bi];
  NSString *target = [_voice copy];
  rb_flog(@"自动重建变声引擎（第 %d 次，目标 %@）", _autoRecoverTries, target);
  CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
  _allowReloadWhileRunning = YES;
  [self switchVoice:target];
  _allowReloadWhileRunning = NO;
  BOOL ok = (_mv2Ready && _mv2);
  rb_flog(@"自动重建变声引擎 %@ 耗时=%.0fms", ok ? @"成功" : @"失败",
          (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
  if (ok) {
    _autoRecoverTries = 0;
    _autoRecoverNextAt = 0;
  }
  _autoRecoverring = NO;
}

- (void)drainEngine {
  // v5.0.6：引擎在通话中失效（ONNX 报错降级）时自动重建，退避 5/30/120 秒，最多 3 次。
  // 原来引擎一挂，这一通剩下全程都是原声，用户只能等下一通 —— 4.0.42 那通 12 分钟里
  // 有 8.6 分钟处于这个状态。正常情况这里只是一次 BOOL 判断，开销可忽略。
  [self autoRecoverIfNeeded];
  int guard = 0;
  while (guard++ < 600) {
    float in[RB_WORK_CHUNK];
    int n = 0;
    BOOL needReset = NO;
    BOOL noWork = NO;
    @synchronized(self) {
      if (!_running || !(_mv2Ready && _mv2)) {
        _busy = NO;
        return;
      }
      if (_zNeedEngineReset) {
        _zNeedEngineReset = NO;
        needReset = YES;
      }
      if (_pendN > 0) {
        n = _pendN < RB_WORK_CHUNK ? _pendN : RB_WORK_CHUNK;
        memcpy(in, _pend, (size_t)n * sizeof(float));
        memmove(_pend, _pend + n, (size_t)(_pendN - n) * sizeof(float));
        _pendN -= n;
        _lastInTime = CFAbsoluteTimeGetCurrent();
      } else if ([self enginePending] <= 0) {
        _busy = NO;
        noWork = YES;
      }
    }
    if (needReset) {
      // 格式切换后的重采样器/输出环复位放在推理线程做，实时回调只立标记
      [_engLock lock];
      if (_mv2) rb_meanvc2_reset_ring(_mv2);
      [_engLock unlock];
    }
    if (noWork) return;

    float out[RB_WORK_CHUNK * 2];
    int outN = 0;
    BOOL engineBad = NO;
    char errBuf[1024] = {0};
    CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    // _workQueue 上跑推理，不阻塞 Zego 采集回调；_engLock 只和
    // "引擎复位/销毁/换音色"互斥，推理期间采集回调照常取延迟线。
    rb_meanvc2 *mv2 = NULL;
    [_engLock lock];
    mv2 = _mv2;
    @try {
      if (mv2) {
        outN = rb_meanvc2_process(mv2, n > 0 ? in : NULL, n, out, RB_WORK_CHUNK * 2);
        if (!rb_meanvc2_is_ready(mv2)) {
          engineBad = YES;
          const char *e = rb_meanvc2_last_error(mv2);
          snprintf(errBuf, sizeof(errBuf), "%s", (e && e[0]) ? e : "unknown");
        }
      }
    } @catch (NSException *e) {
      NSLog(@"[RbVoice] 处理异常: %@", e.reason);
      outN = 0;
    }
    [_engLock unlock];
    if (engineBad) {
      // v5.0.5：先自愈，不要整通降级。
      // 真机日志（4.0.42 那通 12 分钟）里 21:04:23 一次 Add 节点报错之后，
      // 后面 8.6 分钟全是原声，用户只知道"越打越差"，而且之后 5 次热切音色
      // 全部"引擎/模型未就绪"。rb_meanvc2_reset 只清流式状态（KV/cond/环/重采样器），
      // 不销毁 ONNX 会话，几毫秒就能恢复到 ready —— 先救一次，救不回来才降级。
      // 注意：原来这里只打 %.200s，真正的失败原因（shape 不匹配之类）被截掉了，
      // 这版打全量，下一次真机日志就能定位 /Add_10 到底是哪一维对不上。
      int healed = 0;
      [_engLock lock];
      if (mv2) {
        rb_meanvc2_reset(mv2);
        healed = rb_meanvc2_is_ready(mv2) ? 1 : 0;
      }
      [_engLock unlock];
      rb_flog(@"MeanVC2 推理失败（自愈 reset 结果=%d）：%s", healed, errBuf);
      if (healed) {
        // 引擎流式状态已清空：延迟环里还剩的是复位前算出来的旧音频，接新音频会硬切，
        // 所以重新预缓冲一次（带 60ms 余量），由 popInlineOutput 淡入接上。
        @synchronized(self) {
          _zPrimed = NO;
          _zCushion = RB_MEANVC2_REPRIME_EXTRA;
          _zCushionAt = 0;
          _zTrimPending = 0;
          rb_asrc_reset(&_zAsrc); // v5.0.16：变速状态随延迟线一起复位
          _mv2HealCount++;
        }
        continue;
      }
      // 真的救不回来：不能把 _mv2Ready 留在 YES（那样每一帧都会喂给 failed 引擎，
      // 输出恒为 0，对方听到整通静音）。降级回原声直通，并明确通知 Dart 出红字。
      rb_flog(@"MeanVC2 自愈失败，本通降级为原声直通（不再使用引擎）");
      @synchronized(self) {
        _mv2Ready = NO;
        _zLoggedMv2Fallback = NO; // 让下一帧的降级日志照常落盘
      }
      [self notifyVoiceFallback:@"变声引擎运行期失效（ONNX 报错），本通已切原声"];
      break;
    }
    {
      // 推理期间可能已经挂断（stopEngine 把 _running 置 NO 并清空延迟线），
      // 或回调采样率/路由切换立起了 _zNeedEngineReset；这两种情况下这块
      // 在途的旧输出都不能再推进延迟线，也不能污染新格式下的链路。
      BOOL alive = NO;
      BOOL resetPending = NO;
      @synchronized(self) {
        alive = _running && _mv2Ready;
        resetPending = _zNeedEngineReset;
      }
      if (!alive) break;
      if (resetPending) continue; // 回到循环顶部做 reset_ring，丢弃本块输出
    }
    CFTimeInterval dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    _workMsTotal += dt;
    _workBlocks++;
    _teleMsSum += dt;
    _teleBlocks++;
    {
      // v4.0.40/5.0.2：长通话遥测——热状态 + RTF + 积压/丢弃 + 延迟线，每 3 秒一行。
      // 判读：热=serious/critical 且 RTF 上升 → XR 热降频；热=nominal 但积压/丢弃涨 → 推理或调度问题。
      CFTimeInterval nowT = CFAbsoluteTimeGetCurrent();
      if (_teleLastAt == 0) _teleLastAt = nowT;
      if (nowT - _teleLastAt >= 3.0) {
        _teleLastAt = nowT;
        double avgT = _teleBlocks > 0 ? _teleMsSum / (double)_teleBlocks : 0.0;
        double rtfT = avgT / (double)(RB_WORK_CHUNK / 48.0);
        NSString *th = @"unknown";
        switch (NSProcessInfo.processInfo.thermalState) {
          case NSProcessInfoThermalStateNominal: th = @"nominal"; break;
          case NSProcessInfoThermalStateFair: th = @"fair"; break;
          case NSProcessInfoThermalStateSerious: th = @"serious"; break;
          case NSProcessInfoThermalStateCritical: th = @"critical"; break;
          default: break;
        }
        int baseD = (_zDelayBase > 0 ? _zDelayBase : RB_MEANVC2_BASE_DELAY);
        int ringMs = 0;
        @synchronized(self) {
          ringMs = (int)(_zCount / 48);
        }
        // v5.0.5：把 content/DiT/vocoder 三段的单次平均耗时一起打出来 ——
        // 只加统计不砍代码，先看真机上到底是哪一段吃掉 20ms 预算，
        // 下一版再按占比决定是给 content 开 2 线程、DiT 3→2 步、还是 vocoder 隔块跑。
        double cMs = 0, dMs = 0, vMs = 0;
        int cN = 0, dN = 0, vN = 0;
        if (_mv2) {
          [_engLock lock];
          if (_mv2) rb_meanvc2_sections(_mv2, &cMs, &cN, &dMs, &dN, &vMs, &vN, 1);
          [_engLock unlock];
        }
        rb_flog(@"长通话遥测 热=%@ RTF=%.2f 单块=%.0fms 积压=%d 丢弃=%d 溢丢=%d 延迟=%.0fms(基准%.0fms) 环余量=%dms 断流=%d 自愈=%d 已通话=%.1f分钟",
                th, rtfT, avgT, _pendN, _pendDropped, _zOverflowDrops, _zDelay / 48.0, baseD / 48.0,
                ringMs, _zUnderrunEvents, _mv2HealCount, (nowT - _teleCallStart) / 60.0);
        // v5.0.7：在分段耗时后面补两个判读用数字。
        // 1) 引擎RTF = 三段总成本 / 窗口时长（3 秒）。这是"引擎自己够不够快"的真值，
        //    和上面的 RTF（drain 单次迭代耗时/20ms）分开看：前者 >1 就一定断流。
        // 2) 溢丢/秒 = 这 3 秒内 _zOverflowDrops 的增量。稳定在 2000 左右说明是
        //    采集时钟与播放时钟相差约 0.4%（5.0.6 的 XR 日志实测 1964~2080），
        //    靠延迟线丢样本硬扛；A1 开 2 线程后如果它掉到 0，说明余量已经够用。
        double engCost = (cMs + dMs + vMs);
        double engRtf = engCost / 3000.0;
        double ovDps = 0.0;
        if (_zOverflowMarkAt > 0) {
          double span = nowT - _zOverflowMarkAt;
          if (span > 0.5) ovDps = (_zOverflowDrops - _zOverflowMark) / span;
        }
        _zOverflowMark = _zOverflowDrops;
        _zOverflowMarkAt = nowT;
        rb_flog(@"分段耗时 content=%.1fms×%d dit=%.1fms×%d voc=%.1fms×%d（3 秒窗口）引擎RTF=%.2f 溢丢/秒=%.0f",
                cN > 0 ? cMs / (double)cN : 0.0, cN,
                dN > 0 ? dMs / (double)dN : 0.0, dN,
                vN > 0 ? vMs / (double)vN : 0.0, vN, engRtf, ovDps);
        _teleMsSum = 0.0;
        _teleBlocks = 0;
      }
    }
    if (_workBlocks % 50 == 0) {
      // 每 50 次推理调用（约 1 秒音频）汇报一次单次耗时
      double rtf = (_workMsTotal / 50.0) / (RB_WORK_CHUNK / 48.0);
      rb_flog(@"MeanVC2 RTF=%.2f 单块=%.0fms 丢弃样本=%d 积压=%d",
              rtf, _workMsTotal / 50.0, _pendDropped, _pendN);
      rb_log_footprint(@"推理中");
      _workMsTotal = 0.0;
      _workBlocks = 0;
    }
    if (outN <= 0) continue;
    {
      double sq = 0.0;
      for (int i = 0; i < outN; i++) sq += (double)out[i] * (double)out[i];
      _outSumSq += sq;
      _outN += outN;
    }

    if (_mv2Ready && _mv2) {
      double avgMs = 0, maxMs = 0;
      int blocks = 0;
      int pendingNow = 0;
      @synchronized(self) {
        if (_mv2) {
          rb_meanvc2_stats(_mv2, &avgMs, &maxMs, &blocks);
          pendingNow = rb_meanvc2_pending(_mv2);
        }
      }
      if (blocks >= _mv2LoggedBlocks + 256) {
        _mv2LoggedBlocks = blocks;
        double outRms = _outN > 0 ? sqrt(_outSumSq / (double)_outN) : 0.0;
        double outDb = 20.0 * log10(outRms > 1e-7 ? outRms : 1e-7);
        _outSumSq = 0.0;
        _outN = 0;
        rb_flog(@"MeanVC2 路径 调用=%d 平均%.1fms 峰值%.1fms 缓冲=%.0fms 输出=%.1f dBFS 输入=%.1f dBFS 门=%.2f 输出增益=%.2f",
                blocks, avgMs, maxMs, pendingNow / 48.0, outDb,
                20.0 * log10(_zInRmsSm > 1e-7 ? _zInRmsSm : 1e-7), _zGateSm, _zOutGainSm);
        rb_log_footprint(@"MeanVC2推理中");
      }
    }

    // 切成 20ms 帧回吐，Zego 自定义采集就是这个粒度
    int off = 0;
    while (off < outN) {
      int take = (outN - off < RB_FRAME_OUT) ? (outN - off) : RB_FRAME_OUT;
      int16_t pcm[RB_FRAME_OUT];
      for (int i = 0; i < take; i++) {
        float v = out[off + i];
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        pcm[i] = (int16_t)(v * 32767.0f);
      }
      [self feedSidetone:pcm count:take];
      if (_inline) {
        // inline：写回延迟线，Zego 采集回调会把它当成"采集到的声音"发出去
        float f[RB_FRAME_OUT];
        for (int i = 0; i < take; i++) f[i] = (float)pcm[i] / 32768.0f;
        [self pushInlineOutput:f count:take];
        off += take;
        continue;
      }
      NSData *payload = [NSData dataWithBytes:pcm
                                       length:(NSUInteger)take * sizeof(int16_t)];
      FlutterMethodChannel *ch = _channel;
      dispatch_async(_pcmQueue, ^{
        if (ch) [ch invokeMethod:@"pcm" arguments:payload];
      });
      off += take;
    }
  }
  @synchronized(self) {
    _busy = NO;
  }
}

- (void)stopEngine {
  rb_flog(@"stopEngine 开始");
  // v33：收尾时把这一通的延迟体检结论打一行，下次真机排查直接看这句，
  // 不用再从几百行 RTF 里算。断流次数多 = 垫子不够；一直在 base+40ms = 抖动长。
  if (_zCallbacks > 0) {
    // v5.0.16：把这一通 ASRC 的表现一并落盘 —— 与旧版"待丢弃/溢丢"对照看，
    // 这两个量应该恒为 0（一个样本都不丢）才算这条路线走通。
    rb_flog(@"inline 收尾 回调=%d 次 最终目标水位=%.0fms（基准 %.0fms）断流=%d 次 "
            @"变速=%.2f~%.2f 贴限=%ld/%ld 水位区间=%.0f~%.0fms 丢帧=%d 溢丢=%d 输出增益=%.2f",
            _zCallbacks, _zDelay / 48.0, _zDelayBase / 48.0, _zUnderrunEvents,
            _zAsrc.stepMin, _zAsrc.stepMax, _zAsrc.satFrames, _zAsrc.calls,
            _zAsrc.errMin / 48.0 + _zDelay / 48.0, _zAsrc.errMax / 48.0 + _zDelay / 48.0,
            _zTrimPending, _zOverflowDrops, _zOutGainSm);
    rb_flog(@"inline 断点自检 补PLC=%d次/%dms 补零=%d 接缝峰=%.2f 跳变峰=%.3f（判据：补零=0、接缝峰<0.50、跳变峰<0.20）",
            _zPlcEvents, _zPlcSamples / 48, _zHardZeros, (double)_zPeakMax, (double)_zJumpMax);
  }
  if (_inline) {
    // 顺序很重要：先把闸门关掉（回调进来会立刻 return），再去撤销 SDK 回调，
    // 最后才销毁模型。反过来的话，Zego 音频线程可能在销毁 model 的同时还在跑一条。
    _inline = NO;
    _running = NO;
    [self rb_detachZegoInlineHandler];
    rb_flog(@"inline：已关闭 Zego 采集处理回调");
  }
  _playFmt = nil;
  if (_probePlayer) {
    @try { [_probePlayer stop]; } @catch (NSException *e) {}
    _probePlayer = nil;
  }
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  // 注意：_shifter / _ns / _nsBuf / _in16 / _out16 不在 stopEngine 里释放。
  // Zego 音频线程可能还停在上一帧 handleFloats 的半路（WSOLA 兜底路径会直接用
  // 它们），跨通话复用、startInlineEngine 里 reset，dealloc 统一销毁。
  // 销毁模型要等当前这一块推理跑完（_engLock），但采集回调不参与这把锁，
  // 所以这里最坏只等 26ms，不会像原来那样把音频线程连坐。
  // 锁序统一 self → _engLock（推理线程拿锁时并不持有 self），不会反序。
  // 模型跨通话保留（与前面 switchVoice 的复用设计一致）：只复位流状态，
  // 不销毁 103MB 的 ONNX 会话。否则挂断后再接听要重新装载 1~3 秒，
  // Dart 侧 enable 的超时会把这一通直接打回原声。
  // 真正销毁在 dealloc 或切到原声/换音色时由 switchVoice 完成。
  @synchronized(self) {
    [_engLock lock];
    if (_mv2) rb_meanvc2_reset(_mv2);
    [_engLock unlock];
  }
  // _nsBuf/_in16/_out16/_ns 同理由 dealloc 统一释放（见上）
  if (_zIn) {
    free(_zIn);
    _zIn = NULL;
  }
  if (_zOut) {
    free(_zOut);
    _zOut = NULL;
  }
  // v23：inline 的回调跑在 Zego 的音频线程上，stopEngine 返回的那一刻它可能还在半路。
  // 这里不再 free 这几块缓冲（合计不到 300KB），只复位游标，真正的释放在 dealloc。
  // 原来这里 free 掉 _zRing/_zIn48/_zOut48，理论上存在「挂断瞬间偶发闪退」的窗口。
  _zResPhase = 0.0;
  _zPrevTail = 0.0f;
  _zWasUnderrun = YES;
  @synchronized(self) {
    _zRead = 0;
    _zCount = 0;
    _zUnderrun = 0;
    _zCallbacks = 0;
    _zLoggedFirstOut = NO;
  }
  @synchronized(self) {
    if (_pend) {
      free(_pend);
      _pend = NULL;
    }
    _pendN = 0;
    _pendCap = 0;
    _busy = NO;
  }
  _cap = 0;
  _running = NO;
}

- (void)dealloc {
  // v5.0.18：漏关一次近距离熄屏会让整个 App 贴脸黑屏，析构时无条件还原
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [UIDevice currentDevice].proximityMonitoringEnabled = NO;
  [_proxCover removeFromSuperview];
  if (_proxDimmed) [UIScreen mainScreen].brightness = _proxSavedBrightness;
  _proxCover = nil;
  // 顺序很重要：先摘回调、停引擎，再释放采集回调会碰到的缓冲。
  // 原来先 free 后 stopEngine，最后那一小段时间里 Zego 音频线程还能读写已释放内存。
  [self stopEngine];
  @synchronized(self) {
    [_engLock lock];
    if (_mv2) {
      rb_meanvc2_destroy(_mv2);
      _mv2 = NULL;
    }
    _mv2Ready = NO;
    _mv2Primed = NO;
    [_engLock unlock];
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  if (_in16) free(_in16);
  if (_out16) free(_out16);
  if (_nsBuf) free(_nsBuf);
  if (_zIn) free(_zIn);
  if (_zOut) free(_zOut);
  if (_zIn48) free(_zIn48);
  if (_zOut48) free(_zOut48);
  if (_zRing) free(_zRing);
  if (_zRouteObserverOn) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:AVAudioSessionRouteChangeNotification
                                                  object:nil];
    _zRouteObserverOn = NO;
  }
}

@end
