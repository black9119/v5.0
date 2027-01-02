#import "RbP2P.h"
#import <MultipeerConnectivity/MultipeerConnectivity.h>
#import <sys/stat.h>

#define RB_P2P_TYPE_AUDIO  1
#define RB_P2P_TYPE_SIGNAL 2
#define RB_P2P_SERVICE @"rbvoice-p2p"

NSString *const RbP2PSignalNotification = @"RbP2PSignalNotification";

// ==================== v5.0.24 音频参数 ====================
// 48k / 16bit / 单声道，一帧 480 采样(10ms)，两帧合一个 20ms 的包。
// 单声道 960 采样 = 1920B，加一份上一包冗余 = 3840B，50 包/秒 ≈ 1.5Mbps，
// AWDL 几十 Mbps 完全吃得下，所以不做压缩、不降采样（客观音质零损失）。
#define RB_AUDIO_RATE        48000
#define RB_AUDIO_CHUNK       960     // 20ms
#define RB_RING_FRAMES       65536   // 1.36s，2 的幂，靠掩码取模
#define RB_RING_MASK         (RB_RING_FRAMES - 1)
#define RB_TX_ACCUM_MAX      8192

/// 抖动缓冲：单生产者（网络线程）/ 单消费者（音频线程）无锁环形缓冲。
/// gW/gR 是单调递增的写/读计数，差值就是可用帧数。
static int16_t gRxRing[RB_RING_FRAMES];
static volatile int64_t gRxW = 0;
static volatile int64_t gRxR = 0;
/// 目标深度（帧）。60ms 起步，每断流一次 +20ms，120ms 封顶
static volatile int32_t gJitterTarget = 2880;
/// 是否已进入"正式播放"（攒够目标深度才开始，避免边播边断）
static volatile int32_t gRxPlaying = 0;

/// 发送侧累积缓冲 + 上一包冗余
static int16_t gTxAccum[RB_TX_ACCUM_MAX];
static int32_t gTxN = 0;
static int16_t gTxPrev[RB_AUDIO_CHUNK];
static int32_t gTxPrevN = 0;
static uint32_t gTxSeq = 0;

/// 统计（只在 5s 心跳里读，不参与实时判断）
static volatile int32_t gStRxPkts = 0, gStRxLost = 0, gStTxPkts = 0, gStUnderruns = 0,
                       gStDropOld = 0, gStBadPkt = 0;
static int64_t gStLastRxW = 0;
static uint32_t gStLastSeq = 0;
static int32_t gStHasSeq = 0;

/// 实时线程里写日志要节流（文件 IO 会拖音频线程）
static BOOL rb_rt_log_due(double minGap) {
  static double last = 0.0;
  double now = CFAbsoluteTimeGetCurrent();
  if (last > 0.0 && now - last < minGap) return NO;
  last = now;
  return YES;
}

static inline void rb_ring_push(const int16_t *src, int n) {
  int64_t w = gRxW;
  if (w - gRxR > RB_RING_FRAMES - n) {  // 满了：丢最旧的，保最新
    gRxR = w - (RB_RING_FRAMES - n);
    gStDropOld++;
  }
  for (int i = 0; i < n; i++) gRxRing[(w + i) & RB_RING_MASK] = src[i];
  gRxW = w + n;
}

/// App 是沙盒进程，读写 /var/tmp 会被沙盒拦；日志与开关优先落在 App 自己容器的
/// Documents 里（headless 直接跑二进制时 home=/var/mobile，仍回退 /var/tmp）
static NSString *rb_p2p_home_dir(void) {
  // Root 守护形态下 NSHomeDirectory() 是 /var/root（不可写），兄弟日志 rb_flog 用的是
  // NSSearchPathForDirectoriesInDomains —— 它无论谁拉起都解析到 App 自己容器的 Documents。
  // 这里跟着用同一个 API，保证可见 App 与无界面守护写的是同一份 rb_p2p / rbp2p.log。
  static NSString *cached = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (docs.length > 0) cached = [docs stringByDeletingLastPathComponent];
  });
  if (cached.length > 0) return cached;
  return NSHomeDirectory() ?: @"/var/mobile";
}

static NSString *rb_p2p_log_path(void) {
  static NSString *cached = nil;
  if (cached) return cached;
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *inDoc = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents/rbp2p.log"];
  NSString *docDir = [inDoc stringByDeletingLastPathComponent];
  if (![fm fileExistsAtPath:docDir]) {
    [fm createDirectoryAtPath:docDir withIntermediateDirectories:YES attributes:nil error:nil];
  }
  if ([fm fileExistsAtPath:inDoc] || [fm createFileAtPath:inDoc contents:nil attributes:nil]) {
    cached = inDoc;
  } else {
    cached = @"/var/tmp/rbp2p.log";
  }
  return cached;
}

/// 日志滚动：超过 2MB 改名 .1（只留一份）。P2P 长期挂着跑，日志不能无限涨。
static void rb_p2p_rotate(NSString *path) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
  if (!attr || [attr fileSize] < 2 * 1024 * 1024) return;
  NSString *bak = [path stringByAppendingString:@".1"];
  [fm removeItemAtPath:bak error:nil];
  [fm moveItemAtPath:path toPath:bak error:nil];
}

static void rb_p2p_append(NSString *line) {
  NSString *s = [NSString stringWithFormat:@"%.3f %@\n",
                 [[NSDate date] timeIntervalSince1970], line];
  NSString *path = rb_p2p_log_path();
  rb_p2p_rotate(path);
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!fh) {
    [s writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
    return;
  }
  @try {
    [fh seekToEndOfFile];
    [fh writeData:[s dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
  } @catch (NSException *e) {
  }
}

void RbP2PLog(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  rb_p2p_append(msg);
  // 2027-01-02：同时写系统日志。iPhone 6 Plus 未越狱，容器里的 rbp2p.log 拿不到，
  // 之前 6P 侧完全瞎跑（发现到了却连不上，看不出是被拒还是没收到）。NSLog 一行就能查。
  NSLog(@"[RbP2P] %@", msg);
}

/// 音频回调每 10ms 都会问一次"是不是 P2P 模式"，所以这里绝对不能分配对象：
/// 实时线程没有 autorelease pool，每次 stringByAppendingPathComponent 造出来的
/// autoreleased NSString 都会永久泄漏（实测涨 6MB/分钟，两小时就能把守护撑爆）。
/// 改成路径只拼一次、结果缓存起来，只有"还没启用"时才最多每 2 秒回查一次。
BOOL RbP2PFlag(void) {
  static NSString *inDoc = nil;
  static BOOL enabled = NO;
  static double lastCheck = 0.0;
  if (enabled) return YES;
  if (!inDoc) {
    inDoc = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents/rb_p2p"];
  }
  double now = CFAbsoluteTimeGetCurrent();
  if (lastCheck > 0.0 && now - lastCheck < 2.0) return NO;
  lastCheck = now;
  struct stat st;
  if (stat(inDoc.fileSystemRepresentation, &st) == 0) { enabled = YES; return YES; }
  if (stat("/var/tmp/rb_p2p", &st) == 0) { enabled = YES; return YES; }
  return NO;
}

@interface RbP2P : NSObject <MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate>
@property (nonatomic, strong) MCPeerID *me;
@property (nonatomic, strong) MCSession *session;
@property (nonatomic, strong) MCNearbyServiceAdvertiser *advertiser;
@property (nonatomic, strong) MCNearbyServiceBrowser *browser;
@property (nonatomic, strong) NSString *role;
@property (nonatomic, strong) NSMutableDictionary<NSString *, MCPeerID *> *found;
@property (nonatomic, assign) NSInteger rxAudio;
@property (nonatomic, assign) NSInteger txAudio;
@property (nonatomic, assign) NSInteger rxSignal;
@property (nonatomic, assign) NSInteger txSignal;
@property (nonatomic, strong) MCPeerID *lastPeer;
@property (nonatomic, assign) BOOL retrying;
@end

static RbP2P *gP2P = nil;
static volatile long gLastPeerState = 0;  // 0=未连 1=连接中 2=已连（MCSession 没有 state 属性，自己记）
static dispatch_queue_t gSendQ = nil;
static dispatch_source_t gStatTimer = nil;  // 5 秒统计心跳，必须存住（ARC 会回收局部变量）

@implementation RbP2P

+ (instancetype)shared {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    gP2P = [[RbP2P alloc] init];
    gP2P.found = [NSMutableDictionary dictionary];
    gSendQ = dispatch_queue_create("rb.p2p.send", DISPATCH_QUEUE_SERIAL);
  });
  return gP2P;
}

- (void)startWithRole:(NSString *)role {
  if (self.session) return;
  self.role = role ?: @"A";
  NSString *uuid = [[NSUUID UUID] UUIDString];
  NSString *name = [NSString stringWithFormat:@"rbp2p-%@-%@", self.role,
                    [uuid substringToIndex:6]];
  self.me = [[MCPeerID alloc] initWithDisplayName:name];
  self.session = [[MCSession alloc] initWithPeer:self.me
                                securityIdentity:nil
                            encryptionPreference:MCEncryptionNone];
  self.session.delegate = self;
  // 两端都既广播又浏览：谁先发现谁就连，简单可靠，重复连接由状态机挡掉
  self.advertiser = [[MCNearbyServiceAdvertiser alloc] initWithPeer:self.me
                                                     discoveryInfo:@{@"role": self.role}
                                                       serviceType:RB_P2P_SERVICE];
  self.advertiser.delegate = self;
  [self.advertiser startAdvertisingPeer];
  self.browser = [[MCNearbyServiceBrowser alloc] initWithPeer:self.me
                                                  serviceType:RB_P2P_SERVICE];
  self.browser.delegate = self;
  [self.browser startBrowsingForPeers];
  RbP2PLog(@"start role=%@ name=%@ service=%@ enc=none", self.role, name, RB_P2P_SERVICE);
  // 音频统计只在心跳里读数，不放进音频实时线程
  // 注意：dispatch_source_t 在 ARC 下是对象，必须存在静态变量里；局部变量会在方法返回时
  // 被释放，定时器直接消失（曾经就是这样导致 rbp2p.log 里一条 stat 都没有）。
  gStatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                      dispatch_get_main_queue());
  dispatch_source_set_timer(gStatTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                            5 * NSEC_PER_SEC, NSEC_PER_SEC);
  RbP2P *__weak wself = self;
  dispatch_source_set_event_handler(gStatTimer, ^{
    RbP2P *s2 = wself;
    if (!s2) return;
    int64_t avail = gRxW - gRxR;
    RbP2PLog(@"stat rx=%d lost=%d tx=%d under=%d bad=%d old=%d depth=%dms target=%dms peers=%lu state=%ld",
             gStRxPkts, gStRxLost, gStTxPkts, gStUnderruns, gStBadPkt, gStDropOld,
             (int)(avail * 1000 / RB_AUDIO_RATE), (int)(gJitterTarget * 1000 / RB_AUDIO_RATE),
             (unsigned long)s2.session.connectedPeers.count, gLastPeerState);
    gStRxPkts = gStRxLost = gStTxPkts = gStUnderruns = gStBadPkt = gStDropOld = 0;
  });
  dispatch_resume(gStatTimer);
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser
didReceiveInvitationFromPeer:(MCPeerID *)peerID
       withContext:(NSData *)context
 invitationHandler:(void (^)(BOOL, MCSession *))invitationHandler {
  // 2027-01-02：以前是 connectedPeers.count == 0 才接受。实测 XR 侧邀请后
  // 直接 disconnected、从未进 connecting，怀疑 6P 会话里挂着陈旧对端所以一直拒绝。
  // 演示只有两台机，一律接受；重复邀请由 MCSession 自己幂等处理。
  RbP2PLog(@"invite-recv from %@ state=%ld peers=%lu role=%@",
           peerID.displayName, gLastPeerState,
           (unsigned long)self.session.connectedPeers.count, self.role);
  NSUInteger have = self.session.connectedPeers.count;
  if (have > 0) {
    RbP2PLog(@"invite from %@：会话里已有 %lu 个对端（可能已陈旧），仍接受",
             peerID.displayName, (unsigned long)have);
  } else {
    RbP2PLog(@"invite from %@：会话空闲，接受", peerID.displayName);
  }
  invitationHandler(YES, self.session);
}

- (void)browser:(MCNearbyServiceBrowser *)browser foundPeer:(MCPeerID *)peerID
  withDiscoveryInfo:(NSDictionary<NSString *, NSString *> *)info {
  NSString *peerRole = info[@"role"];
  RbP2PLog(@"found %@ role=%@", peerID.displayName, peerRole ?: @"?");
  // 同角色（两台 A / 两台 B）永远连不出结果，还会互相抢邀请把状态机搅乱，直接跳过
  if (peerRole.length > 0 && [peerRole isEqualToString:self.role]) {
    RbP2PLog(@"skip same-role %@", peerID.displayName);
    return;
  }
  self.found[peerID.displayName] = peerID;
  self.lastPeer = peerID;
  if (self.session.connectedPeers.count > 0) return;
  // A 端主动邀请；B 端等着被邀，避免两边同时邀请撞车
  if ([self.role isEqualToString:@"A"]) {
    RbP2PLog(@"invite %@", peerID.displayName);
    [browser invitePeer:peerID toSession:self.session withContext:nil timeout:8];
    RbP2P *__weak w = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      RbP2P *s2 = w;
      if (!s2) return;
      if (s2.session.connectedPeers.count > 0) return;
      if (s2.session.connectedPeers.count > 0) return;
      RbP2PLog(@"invite-retry %@ (state=%ld)", peerID.displayName, gLastPeerState);
      [s2.browser invitePeer:peerID toSession:s2.session withContext:nil timeout:8];
    });
  } else {
    // B 端多一条腿：以前 B 只等被邀，A 的邀请一旦丢包就永远连不上。
    // 3 秒后还没连上，B 也主动邀一次 A。
    RbP2P *__weak w = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      RbP2P *s2 = w;
      if (!s2) return;
      if (s2.session.connectedPeers.count > 0) return;
      if (s2.session.connectedPeers.count > 0) return;
      RbP2PLog(@"b-invite %@ (state=%ld)", peerID.displayName, gLastPeerState);
      [s2.browser invitePeer:peerID toSession:s2.session withContext:nil timeout:8];
    });
  }
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser
didNotStartAdvertisingPeer:(NSError *)error {
  RbP2PLog(@"!! advertiser start failed: %@", error.localizedDescription);
}

- (void)browser:(MCNearbyServiceBrowser *)browser didNotStartBrowsingForPeers:(NSError *)error {
  RbP2PLog(@"!! browser start failed: %@", error.localizedDescription);
}

- (void)browser:(MCNearbyServiceBrowser *)browser lostPeer:(MCPeerID *)peerID {
  RbP2PLog(@"lost %@", peerID.displayName);
  [self.found removeObjectForKey:peerID.displayName];
}

- (void)session:(MCSession *)session peer:(MCPeerID *)peerID
 didChangeState:(MCSessionState)state {
  NSString *s = state == MCSessionStateConnected ? @"connected"
              : state == MCSessionStateConnecting ? @"connecting" : @"disconnected";
  RbP2PLog(@"state %@ -> %@", peerID.displayName, s);
  gLastPeerState = (long)state;
  if (state == MCSessionStateConnected) {
    self.retrying = NO;
    RbP2PLog(@"CONNECTED peers=%lu state=%ld", (unsigned long)session.connectedPeers.count);
    // 新链路清场：抖动缓冲回到 60ms，环形缓冲清空，序号从零对
    gRxR = gRxW = 0;
    gJitterTarget = 2880;
    gRxPlaying = 0;
    gTxSeq = 0;
    gStHasSeq = 0;
    gStRxPkts = gStRxLost = gStUnderruns = gStBadPkt = gStDropOld = 0;
    return;
  }
  if (state == MCSessionStateNotConnected && session.connectedPeers.count == 0) {
    [self scheduleReconnect];
  }
}

/// AWDL 很容易掉（切飞行、Wi-Fi 图标变灰、两台机离远一点）。以前掉线后再也不重启发现，
/// 演示到一半就永久哑掉；这里重启广播/浏览并按需重邀一次。
- (void)scheduleReconnect {
  if (self.retrying) return;
  self.retrying = YES;
  RbP2PLog(@"schedule reconnect");
  RbP2P *__weak w = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    RbP2P *s = w;
    if (!s) return;
    [s.advertiser stopAdvertisingPeer];
    [s.browser stopBrowsingForPeers];
    [s.advertiser startAdvertisingPeer];
    [s.browser startBrowsingForPeers];
    RbP2PLog(@"discovery restarted");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      RbP2P *s2 = w;
      if (!s2) return;
      s2.retrying = NO;
      if (s2.session.connectedPeers.count > 0) return;
      if (![s2.role isEqualToString:@"A"]) return;
      MCPeerID *p = s2.lastPeer;
      if (!p) return;
      RbP2PLog(@"re-invite %@", p.displayName);
      [s2.browser invitePeer:p toSession:s2.session withContext:nil timeout:8];
    });
  });
}

- (void)session:(MCSession *)session didReceiveData:(NSData *)data fromPeer:(MCPeerID *)peerID {
  if (data.length < 1) return;
  const uint8_t *bp = (const uint8_t *)data.bytes;
  uint8_t type = bp[0];
  if (type == RB_P2P_TYPE_AUDIO) {
    // 包格式：[type][seq:u32][flags:u8][curLen:u16][prevLen:u16][cur PCM][prev PCM]
    if (data.length < 1 + 4 + 1 + 2 + 2) {
      gStBadPkt++;
      return;
    }
    uint32_t seq = 0;
    uint16_t curLen = 0, prevLen = 0;
    memcpy(&seq, bp + 1, 4);
    memcpy(&curLen, bp + 6, 2);
    memcpy(&prevLen, bp + 8, 2);
    int need = 1 + 4 + 1 + 2 + 2 + curLen + prevLen;
    if (data.length < need || curLen == 0) {
      gStBadPkt++;
      return;
    }
    const int16_t *cur = (const int16_t *)(bp + 10);
    const int16_t *prev = curLen > 0 ? (const int16_t *)(bp + 10 + curLen) : NULL;
    int curN = curLen / 2, prevN = prevLen / 2;

    if (!gStHasSeq) {
      gStHasSeq = 1;
      gStLastSeq = seq;
      rb_ring_push(cur, curN);
      gStRxPkts++;
      return;
    }
    uint32_t expect = gStLastSeq + 1;
    if (seq == expect) {
      rb_ring_push(cur, curN);
      gStRxPkts++;
    } else if (seq == gStLastSeq) {
      // 乱序重复包，丢
    } else if ((int32_t)(seq - gStLastSeq) > 1) {
      // 中间缺包：本包携带的 prev 正好补上丢的那一包（丢 1 包时完全无损）
      int gap = (int32_t)(seq - gStLastSeq) - 1;
      if (gap == 1 && prev && prevN == curN) {
        rb_ring_push(prev, prevN);
      }
      gStRxLost += gap;
      rb_ring_push(cur, curN);
      gStRxPkts++;
    } else {
      // 更早的迟到包，丢
      gStBadPkt++;
      return;
    }
    gStLastSeq = seq;
    if (self.rxAudio == 0) RbP2PLog(@"rx audio 第一包 seq=%u len=%u+%u", seq, curLen, prevLen);
    self.rxAudio++;
  } else if (type == RB_P2P_TYPE_SIGNAL) {
    self.rxSignal++;
    NSString *s = [[NSString alloc]
        initWithData:[data subdataWithRange:NSMakeRange(1, data.length - 1)]
            encoding:NSUTF8StringEncoding];
    RbP2PLog(@"rx signal %@", s);
    if (s.length > 0) {
      // 投到主线程，由 RbVoicePlugin 转发给 Dart（不能在 MC 回调线程直接碰 MethodChannel）
      dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:RbP2PSignalNotification
                                                            object:nil
                                                          userInfo:@{@"json" : s}];
      });
    }
  }
}

- (void)session:(MCSession *)session didReceiveStream:(NSStream *)stream
       withName:(NSString *)streamName fromPeer:(MCPeerID *)peerID {}
- (void)session:(MCSession *)session didStartReceivingResourceWithName:(NSString *)n
       fromPeer:(MCPeerID *)p withProgress:(NSProgress *)prog {}
- (void)session:(MCSession *)session didFinishReceivingResourceWithName:(NSString *)n
       fromPeer:(MCPeerID *)p atURL:(NSURL *)u withError:(NSError *)e {}
- (void)session:(MCSession *)session didReceiveCertificate:(NSArray *)cert
       fromPeer:(MCPeerID *)p certificateHandler:(void (^)(BOOL))h {
  if (h) h(YES);
}

@end

BOOL RbP2PConnected(void) {
  RbP2P *p = [RbP2P shared];
  return p.session != nil && p.session.connectedPeers.count > 0;
}

NSString *RbP2PRoleInFile(void) {
  NSString *inDoc = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents/rb_p2p"];
  NSString *raw = [NSString stringWithContentsOfFile:inDoc encoding:NSUTF8StringEncoding error:nil];
  if (!raw) raw = [NSString stringWithContentsOfFile:@"/var/tmp/rb_p2p" encoding:NSUTF8StringEncoding error:nil];
  if (!raw) return nil;
  NSString *t = [[raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
  if (t.length == 0) return @"A";
  return [t hasPrefix:@"B"] ? @"B" : @"A";
}

void RbP2PStart(NSString *role) {
  if (!RbP2PFlag()) return;
  [[RbP2P shared] startWithRole:role];
}

void RbP2PSendRaw(uint8_t type, const void *bytes, int len) {
  RbP2P *p = [RbP2P shared];
  MCSession *s = p.session;
  if (!s || s.connectedPeers.count == 0) return;
  NSMutableData *d = [NSMutableData dataWithCapacity:len + 1];
  [d appendBytes:&type length:1];
  if (bytes && len > 0) [d appendBytes:bytes length:(NSUInteger)len];
  NSArray *peers = [s.connectedPeers copy];
  if (type == RB_P2P_TYPE_AUDIO) p.txAudio++; else p.txSignal++;
  dispatch_async(gSendQ, ^{
    [s sendData:d toPeers:peers withMode:MCSessionSendDataUnreliable error:nil];
    if (type == RB_P2P_TYPE_SIGNAL) {
      RbP2PLog(@"tx signal len=%lu", (unsigned long)d.length);
    }
  });
}

// ==================== v5.0.24：M2 音频通道 / M3 信令桥 ====================

BOOL RbP2PAudioEnabled(void) { return RbP2PFlag(); }
/// 采集侧：累积到 20ms 就发一个包，并附带上一包做冗余。
/// VAD 不做——电话场景对方必须听到连续底噪/环境音，"静音就不发包"会被听成断线。
void RbP2PSendPCM(const int16_t *pcm, int frames) {
  if (!pcm || frames <= 0) return;
  if (!RbP2PConnected()) return;  // 没连上就攒着毫无意义，直接丢，避免延迟越积越大
  int off = 0;
  while (off < frames) {
    int space = RB_TX_ACCUM_MAX - gTxN;
    if (space <= 0) gTxN = 0;  // 病了就重置，不能让它卡死
    int take = frames - off;
    if (take > space) take = space;
    memcpy(gTxAccum + gTxN, pcm + off, (size_t)take * sizeof(int16_t));
    gTxN += take;
    off += take;
    while (gTxN >= RB_AUDIO_CHUNK) {
      // 组包：[type][seq][flags][curLen][prevLen][cur][prev]
      uint32_t seq = gTxSeq++;
      uint16_t curLen = RB_AUDIO_CHUNK * 2;
      uint16_t prevLen = (uint16_t)(gTxPrevN * 2);
      uint8_t flags = 0;
      NSMutableData *d = [NSMutableData dataWithCapacity:10 + curLen + prevLen];
      uint8_t type = RB_P2P_TYPE_AUDIO;
      [d appendBytes:&type length:1];
      [d appendBytes:&seq length:4];
      [d appendBytes:&flags length:1];
      [d appendBytes:&curLen length:2];
      [d appendBytes:&prevLen length:2];
      [d appendBytes:gTxAccum length:curLen];
      if (prevLen > 0) [d appendBytes:gTxPrev length:prevLen];

      // 记住这一包，作为下一包的冗余
      memcpy(gTxPrev, gTxAccum, (size_t)curLen);
      gTxPrevN = RB_AUDIO_CHUNK;

      gTxN -= RB_AUDIO_CHUNK;
      if (gTxN > 0) memmove(gTxAccum, gTxAccum + RB_AUDIO_CHUNK, (size_t)gTxN * sizeof(int16_t));

      RbP2P *p = [RbP2P shared];
      MCSession *s = p.session;
      if (s && s.connectedPeers.count > 0) {
        NSArray *peers = [s.connectedPeers copy];
        p.txAudio++;
        gStTxPkts++;
        // 音频包走 Unreliable：宁可丢一包（有冗余+PLC兜底），也不要 TCP 式重传把延迟顶起来
        dispatch_async(gSendQ, ^{
          [s sendData:d toPeers:peers withMode:MCSessionSendDataUnreliable error:nil];
        });
      }
    }
  }
}

int RbP2PPullPCM(int16_t *out, int frames) {
  if (!out || frames <= 0) return 0;
  int64_t avail = gRxW - gRxR;
  // 积压超过 500ms 说明链路卡过一大截，继续播只会越拖越晚，直接掐掉只留 120ms
  if (avail > RB_AUDIO_RATE / 2) {
    gRxR = gRxW - 5760;
    avail = 5760;
    gStDropOld++;
  }
  if (!gRxPlaying) {
    if (avail < gJitterTarget) return 0;  // 攒够目标深度再开播
    gRxPlaying = 1;
    if (rb_rt_log_due(1.0))
      RbP2PLog(@"jitter 起播 depth=%lld 目标=%d", (long long)avail, gJitterTarget);
  }
  if (avail < frames) {
    // 断流：这一帧交给调用方补静音/PLC；并把目标深度上调一档，下次多攒一点
    gRxPlaying = 0;
    gStUnderruns++;
    if (gJitterTarget < 5760) gJitterTarget += 960;
    if (rb_rt_log_due(1.0))
      RbP2PLog(@"jitter 断流 target->%d underruns=%d", gJitterTarget, gStUnderruns);
    return 0;
  }
  int64_t r = gRxR;
  for (int i = 0; i < frames; i++) out[i] = gRxRing[(r + i) & RB_RING_MASK];
  gRxR = r + frames;
  return frames;
}

int RbP2PJitterFrames(void) { return gJitterTarget; }

void RbP2PSendSignal(NSString *json) {
  if (json.length == 0) return;
  NSData *b = [json dataUsingEncoding:NSUTF8StringEncoding];
  RbP2PSendRaw(RB_P2P_TYPE_SIGNAL, b.bytes, (int)b.length);
}

BOOL RbP2PSetRoleInFile(NSString *role) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *dir = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents"];
  if (![fm fileExistsAtPath:dir]) {
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
  }
  NSString *path = [dir stringByAppendingPathComponent:@"rb_p2p"];
  NSString *t = [role stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (t.length == 0) {
    [fm removeItemAtPath:path error:nil];
    RbP2PLog(@"role file removed");
    return YES;
  }
  BOOL ok = [t writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
  RbP2PLog(@"role file set %@ ok=%d path=%@", t, ok, path);
  return ok;
}
