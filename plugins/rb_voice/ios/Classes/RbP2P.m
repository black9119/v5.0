#import "RbP2P.h"
#import <Foundation/Foundation.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>

// ==================== 5.1.0：传输层从 MPC 换成自研 UDP ====================
// 2027-01-02 实测结论：iOS 18 的 MultipeerConnectivity 与 iOS 12 完全不互通——
//   A(18) 发起邀请：抓包 0 个包发往对端，只有 mDNS 解析往返，MPC 内部 20s "Invite timeout"；
//   B(12) 发起邀请：6P 发 SYN，XR 回 SYN+ACK 紧跟 RST，握手后立刻被掐。
// 两边都失败，且与网段、TCC 授权无关（前台 App 形态同样不通）。苹果 2026 已弃用 MPC。
// 所以这里彻底不用 MPC：Bonjour 发布/浏览（NSNetService）做发现，音频/信令直接走 UDP 单播。
// 好处：与 iOS 版本无关；重连、超时、分片、学习对端地址全部自己控制，不再有黑盒。

#define RB_P2P_TYPE_HELLO  0
#define RB_P2P_TYPE_AUDIO  1
#define RB_P2P_TYPE_SIGNAL 2

#define RB_UDP_PORT_A      47820
#define RB_UDP_PORT_B      47821
#define RB_BONJOUR_TYPE    @"_rbvoice-p2p._udp."
#define RB_HDR             8      // magic[2] pktId[2] idx[1] total[1] len[2]
#define RB_CHUNK           1200   // 单个 UDP 分片负载，留足 MTU 余量
#define RB_MAX_PAYLOAD     4096
#define RB_RX_SLOTS        8
#define RB_PEER_TIMEOUT    3.0    // 3 秒没收到对端任何包就判掉线

NSString *const RbP2PSignalNotification = @"RbP2PSignalNotification";

// ==================== v5.0.24 音频参数（保持不变） ====================
// 48k / 16bit / 单声道，一帧 480 采样(10ms)，两帧合一个 20ms 的包。
#define RB_AUDIO_RATE        48000
#define RB_AUDIO_CHUNK       960     // 20ms
#define RB_RING_FRAMES       65536
#define RB_RING_MASK         (RB_RING_FRAMES - 1)
#define RB_TX_ACCUM_MAX      8192

static int16_t gRxRing[RB_RING_FRAMES];
static volatile int64_t gRxW = 0;
static volatile int64_t gRxR = 0;
static volatile int32_t gJitterTarget = 2880;
static volatile int32_t gRxPlaying = 0;

static int16_t gTxAccum[RB_TX_ACCUM_MAX];
static int32_t gTxN = 0;
static int16_t gTxPrev[RB_AUDIO_CHUNK];
static int32_t gTxPrevN = 0;
static uint32_t gTxSeq = 0;

static volatile int32_t gStRxPkts = 0, gStRxLost = 0, gStTxPkts = 0, gStUnderruns = 0,
                       gStDropOld = 0, gStBadPkt = 0;
static uint32_t gStLastSeq = 0;
static int32_t gStHasSeq = 0;

static BOOL rb_rt_log_due(double minGap) {
  static double last = 0.0;
  double now = CFAbsoluteTimeGetCurrent();
  if (last > 0.0 && now - last < minGap) return NO;
  last = now;
  return YES;
}

static inline void rb_ring_push(const int16_t *src, int n) {
  int64_t w = gRxW;
  if (w - gRxR > RB_RING_FRAMES - n) {
    gRxR = w - (RB_RING_FRAMES - n);
    gStDropOld++;
  }
  for (int i = 0; i < n; i++) gRxRing[(w + i) & RB_RING_MASK] = src[i];
  gRxW = w + n;
}

// ==================== 日志 / 角色文件（沿用） ====================
static NSString *rb_p2p_home_dir(void) {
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
  NSLog(@"[RbP2P] %@", msg);
}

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

// ==================== UDP 传输 ====================
static int gSock = -1;
static int gPort = 0;
static dispatch_queue_t gNetQ = nil;
static dispatch_source_t gRxSrc = nil;
static dispatch_source_t gTick = nil;
static dispatch_source_t gStatTimer = nil;

static struct sockaddr_in gPeer;
static volatile int32_t gPeerKnown = 0;
static volatile int32_t gConnected = 0;
static volatile double gLastRx = 0.0;
static volatile int32_t gTxAudio = 0, gRxAudio = 0, gRxSignal = 0;

// 分片重组（只在网络串行队列里用，不需要锁）
typedef struct {
  int used;
  uint16_t pktId;
  int total;
  int got;
  int len;
  uint8_t map;
  double t;
  uint8_t buf[RB_MAX_PAYLOAD];
} rb_rx_slot;
static rb_rx_slot gSlots[RB_RX_SLOTS];
static uint16_t gTxPktId = 1;
static uint32_t gRxUdpPkts = 0, gRxUdpBad = 0, gRxLostFrag = 0;

static NSString *rb_own_ipv4(void) {
  struct ifaddrs *ifs = NULL;
  NSString *fallback = nil;
  if (getifaddrs(&ifs) != 0) return nil;
  for (struct ifaddrs *p = ifs; p; p = p->ifa_next) {
    if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
    struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
    char ip[64] = {0};
    if (!inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof ip)) continue;
    if (strncmp(ip, "127.", 4) == 0) continue;
    if (strncmp(ip, "169.254.", 8) == 0) continue;
    NSString *s = [NSString stringWithUTF8String:ip];
    if (p->ifa_name && strcmp(p->ifa_name, "en0") == 0) {
      fallback = s;  // en0 优先
      break;
    }
    if (!fallback) fallback = s;
  }
  freeifaddrs(ifs);
  return fallback;
}

static void rb_set_peer(NSString *ip, int port, const char *why) {
  if (ip.length == 0 || port <= 0) return;
  struct sockaddr_in sin;
  memset(&sin, 0, sizeof sin);
  sin.sin_family = AF_INET;
  sin.sin_port = htons((uint16_t)port);
  if (inet_pton(AF_INET, ip.UTF8String, &sin.sin_addr) != 1) return;
  if (gPeerKnown && sin.sin_addr.s_addr == gPeer.sin_addr.s_addr &&
      sin.sin_port == gPeer.sin_port) {
    return;
  }
  gPeer = sin;
  gPeerKnown = 1;
  RbP2PLog(@"peer set %@:%d (%s)", ip, port, why);
}

static void rb_send_payload(const uint8_t *buf, int len) {
  if (gSock < 0 || !gPeerKnown || len <= 0 || len > RB_MAX_PAYLOAD) return;
  uint8_t dgram[RB_HDR + RB_CHUNK];
  int total = (len + RB_CHUNK - 1) / RB_CHUNK;
  if (total > 255) total = 255;
  uint16_t pktId = gTxPktId++;
  for (int i = 0; i < total; i++) {
    int off = i * RB_CHUNK;
    int n = len - off;
    if (n > RB_CHUNK) n = RB_CHUNK;
    dgram[0] = 'R';
    dgram[1] = 'B';
    memcpy(dgram + 2, &pktId, 2);
    dgram[4] = (uint8_t)i;
    dgram[5] = (uint8_t)total;
    uint16_t plen = (uint16_t)n;
    memcpy(dgram + 6, &plen, 2);
    memcpy(dgram + RB_HDR, buf + off, n);
    ssize_t sent = sendto(gSock, dgram, RB_HDR + n, 0, (struct sockaddr *)&gPeer, sizeof gPeer);
    if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
      if (rb_rt_log_due(2.0)) RbP2PLog(@"!! sendto errno=%d", errno);
    }
  }
}

static void rb_send_hello(void) {
  uint8_t dgram[RB_HDR];
  dgram[0] = 'R';
  dgram[1] = 'B';
  uint16_t pktId = gTxPktId++;
  memcpy(dgram + 2, &pktId, 2);
  dgram[4] = 0;
  dgram[5] = 1;
  uint16_t plen = 0;
  memcpy(dgram + 6, &plen, 2);
  if (gSock >= 0 && gPeerKnown) {
    sendto(gSock, dgram, RB_HDR, 0, (struct sockaddr *)&gPeer, sizeof gPeer);
  }
}

// 收到一帧完整负载后的处理（原 MCSession didReceiveData 的逻辑）
static void rb_handle_payload(const uint8_t *bp, int len) {
  if (len < 1) return;
  uint8_t type = bp[0];
  if (type == RB_P2P_TYPE_AUDIO) {
    if (len < 1 + 4 + 1 + 2 + 2) { gStBadPkt++; return; }
    uint32_t seq = 0;
    uint16_t curLen = 0, prevLen = 0;
    memcpy(&seq, bp + 1, 4);
    memcpy(&curLen, bp + 6, 2);
    memcpy(&prevLen, bp + 8, 2);
    int need = 1 + 4 + 1 + 2 + 2 + curLen + prevLen;
    if (len < need || curLen == 0) { gStBadPkt++; return; }
    const int16_t *cur = (const int16_t *)(bp + 10);
    const int16_t *prev = prevLen > 0 ? (const int16_t *)(bp + 10 + curLen) : NULL;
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
      // 重复包，丢
    } else if ((int32_t)(seq - gStLastSeq) > 1) {
      int gap = (int32_t)(seq - gStLastSeq) - 1;
      if (gap == 1 && prev && prevN == curN) rb_ring_push(prev, prevN);
      gStRxLost += gap;
      rb_ring_push(cur, curN);
      gStRxPkts++;
    } else {
      gStBadPkt++;
      return;
    }
    gStLastSeq = seq;
    if (gRxAudio == 0) RbP2PLog(@"rx audio 第一包 seq=%u len=%u+%u", seq, curLen, prevLen);
    gRxAudio++;
  } else if (type == RB_P2P_TYPE_SIGNAL) {
    gRxSignal++;
    NSString *s = [[NSString alloc] initWithBytes:bp + 1
                                           length:(NSUInteger)(len - 1)
                                         encoding:NSUTF8StringEncoding];
    RbP2PLog(@"rx signal %@", s);
    if (s.length > 0) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:RbP2PSignalNotification
                                                            object:nil
                                                          userInfo:@{@"json" : s}];
      });
    }
  }
}

static void rb_on_connected(const char *why) {
  if (gConnected) return;
  gConnected = 1;
  gRxR = gRxW = 0;
  gJitterTarget = 2880;
  gRxPlaying = 0;
  gTxSeq = 0;
  gStHasSeq = 0;
  gStRxPkts = gStRxLost = gStUnderruns = gStBadPkt = gStDropOld = 0;
  RbP2PLog(@"CONNECTED peers=1 state=connected (%s)", why);
}

static void rb_rx_drain(void) {
  uint8_t dgram[2048];
  for (;;) {
    struct sockaddr_in from;
    socklen_t fl = sizeof from;
    ssize_t n = recvfrom(gSock, dgram, sizeof dgram, 0, (struct sockaddr *)&from, &fl);
    if (n <= 0) break;
    if (n < RB_HDR) { gRxUdpBad++; continue; }
    if (dgram[0] != 'R' || dgram[1] != 'B') { gRxUdpBad++; continue; }
    uint16_t pktId = 0, plen = 0;
    memcpy(&pktId, dgram + 2, 2);
    uint8_t idx = dgram[4], total = dgram[5];
    memcpy(&plen, dgram + 6, 2);
    if (total == 0 || idx >= total || plen > RB_CHUNK || RB_HDR + plen > n) { gRxUdpBad++; continue; }

    // 学习对端地址：谁给我发包，回包就发谁（这样单边发现也能双向通）
    if (!gPeerKnown || from.sin_addr.s_addr != gPeer.sin_addr.s_addr ||
        from.sin_port != gPeer.sin_port) {
      char ip[64] = {0};
      inet_ntop(AF_INET, &from.sin_addr, ip, sizeof ip);
      rb_set_peer([NSString stringWithUTF8String:ip], ntohs(from.sin_port), "learned");
    }
    gLastRx = CFAbsoluteTimeGetCurrent();
    gRxUdpPkts++;
    if (plen == 0) continue;  // hello：只用来维持"在线"

    if (total == 1) {
      rb_handle_payload(dgram + RB_HDR, plen);
      rb_on_connected("single");
      continue;
    }
    // 分片重组
    rb_rx_slot *slot = NULL;
    for (int i = 0; i < RB_RX_SLOTS; i++) {
      if (gSlots[i].used && gSlots[i].pktId == pktId && gSlots[i].total == total) {
        slot = &gSlots[i];
        break;
      }
    }
    if (!slot) {
      for (int i = 0; i < RB_RX_SLOTS; i++) {
        if (!gSlots[i].used) { slot = &gSlots[i]; break; }
      }
      if (!slot) {  // 满了：踢掉最旧的
        double oldest = 1e18;
        for (int i = 0; i < RB_RX_SLOTS; i++) {
          if (gSlots[i].t < oldest) { oldest = gSlots[i].t; slot = &gSlots[i]; }
        }
        if (slot && slot->got > 0) gRxLostFrag++;
      }
      if (!slot) continue;
      slot->used = 1;
      slot->pktId = pktId;
      slot->total = total;
      slot->got = 0;
      slot->len = 0;
      slot->map = 0;
      slot->t = CFAbsoluteTimeGetCurrent();
    }
    int off = idx * RB_CHUNK;
    if (off + plen > RB_MAX_PAYLOAD) { slot->used = 0; gRxUdpBad++; continue; }
    uint8_t bit = (uint8_t)(1u << (idx & 7));
    if (!(slot->map & bit)) {
      slot->map |= bit;
      slot->got++;
      memcpy(slot->buf + off, dgram + RB_HDR, plen);
      if (off + plen > slot->len) slot->len = off + plen;
    }
    if (slot->got >= slot->total) {
      slot->used = 0;
      rb_on_connected("frag");
      rb_handle_payload(slot->buf, slot->len);
    }
  }
}

static void rb_open_socket(int port) {
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) { RbP2PLog(@"!! socket() errno=%d", errno); return; }
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  int buf = 512 * 1024;
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof buf);
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof buf);
  struct sockaddr_in me;
  memset(&me, 0, sizeof me);
  me.sin_family = AF_INET;
  me.sin_addr.s_addr = htonl(INADDR_ANY);
  me.sin_port = htons((uint16_t)port);
  if (bind(fd, (struct sockaddr *)&me, sizeof me) != 0) {
    RbP2PLog(@"!! bind %d 失败 errno=%d（可能另一个实例已占用）", port, errno);
    close(fd);
    return;
  }
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
  gSock = fd;
  gPort = port;
  if (!gNetQ) gNetQ = dispatch_queue_create("rb.p2p.net", DISPATCH_QUEUE_SERIAL);
  gRxSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, gNetQ);
  dispatch_source_set_event_handler(gRxSrc, ^{
    rb_rx_drain();
  });
  dispatch_resume(gRxSrc);
}

// 手动对端：Documents/rb_peer_ip，内容 "192.168.2.203" 或 "192.168.2.203:47821"
static BOOL rb_load_manual_peer(int defaultPort) {
  NSString *p = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents/rb_peer_ip"];
  NSString *raw = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
  if (!raw) raw = [NSString stringWithContentsOfFile:@"/var/tmp/rb_peer_ip"
                                            encoding:NSUTF8StringEncoding
                                               error:nil];
  if (!raw) return NO;
  NSString *t = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (t.length == 0) return NO;
  NSArray *parts = [t componentsSeparatedByString:@":"];
  NSString *ip = parts.firstObject;
  int port = defaultPort;
  if (parts.count > 1) port = [parts[1] intValue];
  rb_set_peer(ip, port, "manual file");
  return gPeerKnown != 0;
}

@interface RbP2P : NSObject <NSNetServiceDelegate, NSNetServiceBrowserDelegate>
@property (nonatomic, strong) NSString *role;
@property (nonatomic, strong) NSString *name;
@property (nonatomic, assign) int port;
@property (nonatomic, assign) int peerPort;
@property (nonatomic, strong) NSNetService *pub;
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSMutableArray<NSNetService *> *services;
@property (nonatomic, assign) BOOL started;
@end

static RbP2P *gP2P = nil;
static volatile long gLastPeerState = 0;

@implementation RbP2P

+ (instancetype)shared {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    gP2P = [[RbP2P alloc] init];
    gP2P.services = [NSMutableArray array];
  });
  return gP2P;
}

- (int)portForRole:(NSString *)role {
  return [role isEqualToString:@"B"] ? RB_UDP_PORT_B : RB_UDP_PORT_A;
}

- (void)startWithRole:(NSString *)role {
  if (self.started) return;
  self.started = YES;
  self.role = role.length ? role : @"A";
  self.port = [self portForRole:self.role];
  self.peerPort = [self.role isEqualToString:@"B"] ? RB_UDP_PORT_A : RB_UDP_PORT_B;
  NSString *uuid = [[NSUUID UUID] UUIDString];
  self.name = [NSString stringWithFormat:@"rbp2p-%@-%@", self.role, [uuid substringToIndex:6]];

  NSString *selfIP = rb_own_ipv4() ?: @"?";
  rb_open_socket(self.port);
  RbP2PLog(@"udp start role=%@ name=%@ port=%d self=%@ bonjour=%@",
           self.role, self.name, self.port, selfIP, RB_BONJOUR_TYPE);

  // 手动对端优先（越狱机可 SSH 直接写文件，不依赖 Bonjour 权限）
  rb_load_manual_peer(self.peerPort);

  // 发布服务：TXT 带上自己的 IPv4/端口，对端拿到就能直连，不用再做 SRV/A 解析
  NSNetService *pub = [[NSNetService alloc] initWithDomain:@"local."
                                                      type:RB_BONJOUR_TYPE
                                                      name:self.name
                                                      port:self.port];
  self.pub = pub;
  pub.delegate = self;
  NSDictionary *txt = @{@"role" : self.role,
                        @"ip" : selfIP,
                        @"port" : [NSString stringWithFormat:@"%d", self.port]};
  [pub setTXTRecordData:[NSNetService dataFromTXTRecordDictionary:txt]];
  [pub publish];

  NSNetServiceBrowser *br = [[NSNetServiceBrowser alloc] init];
  self.browser = br;
  br.delegate = self;
  [br searchForServicesOfType:RB_BONJOUR_TYPE inDomain:@"local."];

  RbP2P *__weak wself = self;
  if (!gTick) {
    gTick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gNetQ);
    dispatch_source_set_timer(gTick, dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC),
                              400 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gTick, ^{
      RbP2P *s = wself;
      if (!s) return;
      double now = CFAbsoluteTimeGetCurrent();
      // 掉线判定
      if (gConnected && now - gLastRx > RB_PEER_TIMEOUT) {
        gConnected = 0;
        RbP2PLog(@"state peer -> disconnected (last rx %.1fs ago)", now - gLastRx);
      }
      // 未连上时每 400ms 敲一次 hello；连上后每 ~2s 也留一个心跳，便于单向静音时维持在线
      if (!gConnected || (now - gLastRx > 2.0)) rb_send_hello();
    });
    dispatch_resume(gTick);
  }

  if (!gStatTimer) {
    gStatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_main_queue());
    dispatch_source_set_timer(gStatTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(gStatTimer, ^{
      int64_t avail = gRxW - gRxR;
      RbP2PLog(@"stat rx=%d lost=%d tx=%d under=%d bad=%d old=%d depth=%dms target=%dms "
                "peers=%d state=%ld udp=%u ufrag=%u ubad=%u peer=%d",
               gStRxPkts, gStRxLost, gStTxPkts, gStUnderruns, gStBadPkt, gStDropOld,
               (int)(avail * 1000 / RB_AUDIO_RATE), (int)(gJitterTarget * 1000 / RB_AUDIO_RATE),
               gConnected, gLastPeerState, gRxUdpPkts, gRxLostFrag, gRxUdpBad, gPeerKnown);
      gStRxPkts = gStRxLost = gStTxPkts = gStUnderruns = gStBadPkt = gStDropOld = 0;
      gRxUdpPkts = gRxLostFrag = gRxUdpBad = 0;
    });
    dispatch_resume(gStatTimer);
  }
}

- (void)tryResolve:(NSNetService *)svc {
  if (svc.port > 0) {
    // 已解析：优先用 TXT 里的 ip/port（避开 IPv6 link-local / AWDL 地址带来的不确定性）
    NSData *d = svc.TXTRecordData;
    NSDictionary *txt = d ? [NSNetService dictionaryFromTXTRecordData:d] : nil;
    NSString *ip = txt[@"ip"] ? [[NSString alloc] initWithData:txt[@"ip"] encoding:NSUTF8StringEncoding] : nil;
    NSString *ps = txt[@"port"] ? [[NSString alloc] initWithData:txt[@"port"] encoding:NSUTF8StringEncoding] : nil;
    NSString *role = txt[@"role"] ? [[NSString alloc] initWithData:txt[@"role"] encoding:NSUTF8StringEncoding] : nil;
    int port = ps.length ? [ps intValue] : (int)svc.port;
    RbP2PLog(@"found %@ role=%@ txtip=%@ port=%d", svc.name, role ?: @"?", ip ?: @"-", port);
    if (ip.length > 0) rb_set_peer(ip, port, "bonjour txt");
    return;
  }
  [svc resolveWithTimeout:5.0];
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
  int port = (int)sender.port;
  NSData *d = sender.TXTRecordData;
  NSDictionary *txt = d ? [NSNetService dictionaryFromTXTRecordData:d] : nil;
  NSString *ip = txt[@"ip"] ? [[NSString alloc] initWithData:txt[@"ip"] encoding:NSUTF8StringEncoding] : nil;
  if (ip.length > 0) {
    rb_set_peer(ip, port, "resolved txt");
    return;
  }
  for (NSData *addr in sender.addresses) {
    const struct sockaddr *sa = (const struct sockaddr *)addr.bytes;
    if (!sa || sa->sa_family != AF_INET) continue;
    char buf[64] = {0};
    const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
    if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof buf)) continue;
    if (strncmp(buf, "127.", 4) == 0) continue;
    if (strncmp(buf, "169.254.", 8) == 0) continue;
    rb_set_peer([NSString stringWithUTF8String:buf], port, "resolved sockaddr");
    return;
  }
  RbP2PLog(@"resolved %@ 但没拿到 IPv4（只有 v6/link-local）", sender.name);
}

- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary<NSString *, NSNumber *> *)err {
  RbP2PLog(@"!! resolve 失败 %@ err=%@", sender.name, err);
}

- (void)netServiceWillPublish:(NSNetService *)sender {}
- (void)netServiceDidPublish:(NSNetService *)sender {
  RbP2PLog(@"bonjour 已发布 %@:%d", sender.name, (int)sender.port);
}
- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)err {
  RbP2PLog(@"!! bonjour 发布失败 %@ err=%@", sender.name, err);
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
           didFindService:(NSNetService *)service
               moreComing:(BOOL)moreComing {
  NSString *role = nil;
  NSData *d = service.TXTRecordData;
  if (d) {
    NSDictionary *txt = [NSNetService dictionaryFromTXTRecordData:d];
    NSData *rv = txt[@"role"];
    if (rv) role = [[NSString alloc] initWithData:rv encoding:NSUTF8StringEncoding];
  }
  RbP2PLog(@"found %@ role=%@", service.name, role ?: @"?");
  if (role.length > 0 && [role isEqualToString:self.role]) {
    RbP2PLog(@"skip same-role %@", service.name);
    return;
  }
  service.delegate = self;
  [self.services addObject:service];
  [self tryResolve:service];
  // 兜底：发现后即便 resolve 没回，也按角色默认端口直连（TXT 通常随发现一起到）
  if (!gPeerKnown) {
    NSString *ip = nil;
    if (d) {
      NSDictionary *txt = [NSNetService dictionaryFromTXTRecordData:d];
      NSData *iv = txt[@"ip"];
      if (iv) ip = [[NSString alloc] initWithData:iv encoding:NSUTF8StringEncoding];
    }
    if (ip.length > 0) rb_set_peer(ip, self.peerPort, "found txt");
  }
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
         didRemoveService:(NSNetService *)service
               moreComing:(BOOL)moreComing {
  RbP2PLog(@"lost %@", service.name);
  [self.services removeObject:service];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser
       didNotSearch:(NSDictionary<NSString *, NSNumber *> *)errorDict {
  RbP2PLog(@"!! bonjour 搜索失败 err=%@", errorDict);
}

@end

BOOL RbP2PConnected(void) { return gConnected != 0 && gPeerKnown != 0; }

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
  if (!gConnected) return;
  uint8_t buf[RB_MAX_PAYLOAD];
  if (len + 1 > RB_MAX_PAYLOAD) { RbP2PLog(@"!! signal 过长 %d", len); return; }
  buf[0] = type;
  if (bytes && len > 0) memcpy(buf + 1, bytes, (size_t)len);
  rb_send_payload(buf, len + 1);
  if (type == RB_P2P_TYPE_SIGNAL) RbP2PLog(@"tx signal len=%d", len + 1);
}

BOOL RbP2PAudioEnabled(void) { return RbP2PFlag(); }

void RbP2PSendPCM(const int16_t *pcm, int frames) {
  if (!pcm || frames <= 0) return;
  if (!RbP2PConnected()) return;
  int off = 0;
  while (off < frames) {
    int space = RB_TX_ACCUM_MAX - gTxN;
    if (space <= 0) gTxN = 0;
    int take = frames - off;
    if (take > space) take = space;
    memcpy(gTxAccum + gTxN, pcm + off, (size_t)take * sizeof(int16_t));
    gTxN += take;
    off += take;
    while (gTxN >= RB_AUDIO_CHUNK) {
      uint32_t seq = gTxSeq++;
      uint16_t curLen = RB_AUDIO_CHUNK * 2;
      uint16_t prevLen = (uint16_t)(gTxPrevN * 2);
      uint8_t flags = 0;
      uint8_t buf[10 + RB_AUDIO_CHUNK * 2 + RB_AUDIO_CHUNK * 2];
      int n = 0;
      buf[n++] = RB_P2P_TYPE_AUDIO;
      memcpy(buf + n, &seq, 4); n += 4;
      buf[n++] = flags;
      memcpy(buf + n, &curLen, 2); n += 2;
      memcpy(buf + n, &prevLen, 2); n += 2;
      memcpy(buf + n, gTxAccum, curLen); n += curLen;
      if (prevLen > 0) { memcpy(buf + n, gTxPrev, prevLen); n += prevLen; }

      memcpy(gTxPrev, gTxAccum, (size_t)curLen);
      gTxPrevN = RB_AUDIO_CHUNK;

      gTxN -= RB_AUDIO_CHUNK;
      if (gTxN > 0) memmove(gTxAccum, gTxAccum + RB_AUDIO_CHUNK, (size_t)gTxN * sizeof(int16_t));

      if (gConnected) {
        gTxAudio++;
        gStTxPkts++;
        rb_send_payload(buf, n);
      }
    }
  }
}

int RbP2PPullPCM(int16_t *out, int frames) {
  if (!out || frames <= 0) return 0;
  int64_t avail = gRxW - gRxR;
  if (avail > RB_AUDIO_RATE / 2) {
    gRxR = gRxW - 5760;
    avail = 5760;
    gStDropOld++;
  }
  if (!gRxPlaying) {
    if (avail < gJitterTarget) return 0;
    gRxPlaying = 1;
    if (rb_rt_log_due(1.0))
      RbP2PLog(@"jitter 起播 depth=%lld 目标=%d", (long long)avail, gJitterTarget);
  }
  if (avail < frames) {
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
