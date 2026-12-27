// rbckprobe.m —— 路线 A（CallKit）可行性探针 V0.2（rootful / rootless 双版）
//
// 目的：一次实验回答三个问题，决定 A 端要不要走 CallKit
//   1) callservicesd 是否接受「MobilePhone 进程」作为 CallKit 客户端（发起通话能否真的出现系统通话界面）
//   2) 探针通话期间真实来电打进来，系统是否给出原生的「保留并接听 / 拒绝」界面
//   3) 接听真实通话后，系统是否给我们的 provider 下发 CXSetHeldCallAction(isOnHold=YES)，
//      真实通话挂断后是否自动下发 isOnHold=NO（这决定了「保持/恢复」能不能白拿）
//
// 安全性：探针不改变电话 App 任何原生行为，只额外注册一个 provider 并发起一通"假号码"通话；
//   默认 10 分钟后自动挂断自己，避免忘记清理。
// 日志：/var/mobile/Library/Logs/rbck/ck.log
// 停用：touch /var/mobile/Library/rbck.off   （下一次进程启动即不启动探针）
// 常驻：touch /var/mobile/Library/rbck.keep   （不自动挂断，留给手动做来电实验）

#import <Foundation/Foundation.h>
#import <CallKit/CallKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <stdio.h>
#include <stdarg.h>

// ---------------- 日志 ----------------

static NSString *gLogPath = nil;
static FILE *gFp = NULL;
static int gLines = 0;
#define MAXL 4000

static void L(NSString *fmt, ...) {
  if (gLines > MAXL) return;
  va_list ap;
  va_start(ap, fmt);
  NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  if (!gFp) gFp = fopen([gLogPath UTF8String], "a");
  if (!gFp) return;
  NSDateFormatter *df = [[NSDateFormatter alloc] init];
  df.dateFormat = @"HH:mm:ss.SSS";
  fprintf(gFp, "[%s] %s\n", [[df stringFromDate:[NSDate date]] UTF8String], [m UTF8String]);
  fflush(gFp);
  gLines++;
  NSLog(@"[rbckprobe] %@", m);
}

// ---------------- 自身权限探测 ----------------

// SecTask 是私有的，编译器不给声明，这里自己声明（运行期符号在 Security 框架里）
extern void *SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(void *task, CFStringRef entitlement, CFErrorRef *error);

static void dumpEntitlements(void) {
  void *task = SecTaskCreateFromSelf(NULL);
  if (!task) {
    L(@"!! SecTaskCreateFromSelf 失败，无法读自身 entitlements");
    return;
  }
  NSArray *keys = @[
    @"application-identifier",
    @"com.apple.developer.callkit",          // 理论上不存在，验证一下
    @"com.apple.coretelephony.Calls.allow",  // 电话 App 应该有
    @"com.apple.coretelephony.Identity.get",
    @"com.apple.private.telephony",
  ];
  for (NSString *k in keys) {
    CFTypeRef v = SecTaskCopyValueForEntitlement(task, (__bridge CFStringRef)k, NULL);
    L(@"entitlement %@ = %@", k, v ? (__bridge id)v : @"(无)");
    if (v) CFRelease(v);
  }
  CFRelease(task);
  L(@"bundle=%@ pid=%d", [[NSBundle mainBundle] bundleIdentifier], (int)getpid());
  L(@"系统=%@ 机型=%@", [UIDevice currentDevice].systemVersion,
    [UIDevice currentDevice].model);
  BOOL rl = access("/var/jb", F_OK) == 0;
  L(@"越狱形态=%@（/var/jb %@，编译位 RB_ROOTLESS=%d）",
    rl ? @"rootless" : @"rootful", rl ? @"存在" : @"不存在", RB_ROOTLESS);
  L(@"bundle 路径=%@", [[NSBundle mainBundle] bundlePath]);
}

// ---------------- provider ----------------

@interface RBProbe : NSObject <CXProviderDelegate>
@property(nonatomic, strong) CXProvider *provider;
@property(nonatomic, strong) CXCallController *controller;
@property(nonatomic, strong) CXCallObserver *observer;
@property(nonatomic, strong) NSUUID *uuid;
@property(nonatomic, assign) BOOL audioActive;
@end

@implementation RBProbe

- (void)logSessionState:(NSString *)tag {
  AVAudioSession *s = [AVAudioSession sharedInstance];
  NSMutableString *outs = [NSMutableString string];
  for (AVAudioSessionPortDescription *p in s.currentRoute.outputs)
    [outs appendFormat:@"%@(%@) ", p.portType, p.portName];
  L(@"会话[%@] category=%@ mode=%@ 采样率=%.0f IO=%.1fms 输出=[%@]",
    tag, s.category, s.mode, s.sampleRate, s.IOBufferDuration * 1000.0, outs);
}

- (void)start {
  if (access("/var/mobile/Library/rbck.off", F_OK) == 0) {
    L(@"发现 rbck.off，探针不启动");
    return;
  }
  dumpEntitlements();

  CXProviderConfiguration *cfg =
      [[CXProviderConfiguration alloc] initWithLocalizedName:@"RB探针"];
  cfg.supportsVideo = NO;
  // 注意：iOS 12 的 CXProviderConfiguration 没有 supportsHolding 等字段，
  // 「可被保持 / 不可合并」是在 per-call 的 CXCallUpdate 上声明的（见 performStartCallAction 里下发的 CXCallUpdate）
  cfg.maximumCallGroups = 1;
  cfg.maximumCallsPerCallGroup = 1;
  cfg.supportedHandleTypes = [NSSet setWithObject:@(CXHandleTypePhoneNumber)];

  self.provider = [[CXProvider alloc] initWithConfiguration:cfg];
  [self.provider setDelegate:self queue:dispatch_get_main_queue()];
  self.controller = [[CXCallController alloc] initWithQueue:dispatch_get_main_queue()];
  L(@"provider 已创建，开始 CXStartCallAction");

  self.uuid = [NSUUID UUID];
  CXHandle *h = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:@"10000000000"];
  CXStartCallAction *act = [[CXStartCallAction alloc] initWithCallUUID:self.uuid handle:h];
  act.contactIdentifier = @"RB探针";
  __weak RBProbe *ws = self;
  [self.controller requestTransaction:[[CXTransaction alloc] initWithActions:@[ act ]]
                           completion:^(NSError *err) {
                             RBProbe *ss = ws;
                             if (err) {
                               // 这一步报错就是「callservicesd 不接受我们」，路线 A 直接判死
                               L(@"!! CXStartCallAction 失败：%@ (code=%ld domain=%@)",
                                 err.localizedDescription, (long)err.code, err.domain);
                               if (err.userInfo.count)
                                 L(@"   失败详情：%@", err.userInfo);
                             } else {
                               L(@"CXStartCallAction 已受理，等系统画界面");
                             }
                             [ss scheduleAutoEnd];
                           }];

  // 独立观察器：看系统是否真的把这通当"通话"，以及来电时是否出现第二个 call
  self.observer = [[CXCallObserver alloc] init];
  [self.observer setDelegate:(id<CXCallObserverDelegate>)self queue:dispatch_get_main_queue()];
}

- (void)scheduleAutoEnd {
  if (access("/var/mobile/Library/rbck.keep", F_OK) == 0) {
    L(@"发现 rbck.keep：不自动挂断，留着做来电实验");
    return;
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   L(@"10 分钟到，探针自动挂断");
                   CXEndCallAction *e = [[CXEndCallAction alloc] initWithCallUUID:self.uuid];
                   [self.controller requestTransaction:[[CXTransaction alloc] initWithActions:@[ e ]]
                                            completion:^(NSError *err) {
                                              L(@"自动挂断结果：%@",
                                                err ? err.localizedDescription : @"ok");
                                            }];
                 });
}

// ---------------- CXCallObserverDelegate ----------------

- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
  if (!call) return;
  L(@"观察器：uuid=%@ 来电=%d 拨出=%d 接通=%d 结束=%d 保持=%d 我们这通=%d",
    call.UUID, (int)!call.isOutgoing, (int)call.isOutgoing, (int)call.hasConnected,
    (int)call.hasEnded, (int)call.isOnHold, (int)[call.UUID isEqual:self.uuid]);
}

// ---------------- CXProviderDelegate ----------------

- (void)providerDidReset:(CXProvider *)provider {
  L(@"providerDidReset（系统重置了 provider，说明它没把我们当正常客户端）");
}

- (void)provider:(CXProvider *)provider performStartCallAction:(CXStartCallAction *)action {
  L(@"performStartCallAction 收到 handle=%@", action.handle.value);
  CXCallUpdate *up = [[CXCallUpdate alloc] init];
  up.supportsHolding = YES;   // 关键：让系统在真实来电话时可以「保持」我们这通
  up.supportsGrouping = NO;   // 跨媒体无法合并，与运营商不支持三方时的原生表现一致
  up.supportsDTMF = YES;
  [provider reportCallWithUUID:action.callUUID updated:up];
  [provider reportOutgoingCallWithUUID:action.callUUID startedConnectingAtDate:[NSDate date]];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   [provider reportOutgoingCallWithUUID:action.callUUID connectedAtDate:[NSDate date]];
                   L(@"已上报 connectedAt，系统应转为通话中计时");
                   [self logSessionState:@"接通"];
                 });
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
  L(@"performAnswerCallAction（我们这通是拨出，正常不该走到这里）");
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
  L(@"performEndCallAction");
  [self logSessionState:@"结束"];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetHeldCallAction:(CXSetHeldCallAction *)action {
  // ★ 就是这一行决定"保持/恢复"能不能白拿
  L(@"★ performSetHeldCallAction isOnHold=%d uuid=%@", (int)action.isOnHold, action.callUUID);
  [self logSessionState:action.isOnHold ? @"被保持" : @"恢复"];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetMutedCallAction:(CXSetMutedCallAction *)action {
  L(@"performSetMutedCallAction muted=%d", (int)action.isMuted);
  [action fulfill];
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession {
  self.audioActive = YES;
  L(@"★ didActivateAudioSession —— 真实实现里，VPIO/AudioUnit 必须从这里启动");
  [self logSessionState:@"系统激活会话"];
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession {
  self.audioActive = NO;
  L(@"★ didDeactivateAudioSession —— 这里只停 AudioUnit，不要 setActive:NO（系统会管）");
  [self logSessionState:@"系统停用会话"];
}

- (void)provider:(CXProvider *)provider
    timedOutPerformingAction:(CXAction *)action {
  L(@"!! 动作超时：%@", NSStringFromClass([action class]));
}

@end

// ---------------- 入口 ----------------

__attribute__((constructor)) static void rbckprobe_init(void) {
  @autoreleasepool {
    NSString *dir = @"/var/mobile/Library/Logs/rbck";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    gLogPath = [dir stringByAppendingPathComponent:@"ck.log"];
    L(@"================ rbckprobe 启动 pid=%d ================", (int)getpid());
    // 等进程起来再注册，避免与电话 App 自己初始化抢时序
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     static RBProbe *probe = nil;
                     probe = [[RBProbe alloc] init];
                     [probe start];
                   });
  }
}
