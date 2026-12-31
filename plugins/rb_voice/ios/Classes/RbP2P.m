#import "RbP2P.h"
#import <MultipeerConnectivity/MultipeerConnectivity.h>
#import <sys/stat.h>

#define RB_P2P_TYPE_AUDIO  1
#define RB_P2P_TYPE_SIGNAL 2
#define RB_P2P_SERVICE @"rbvoice-p2p"

/// App 是沙盒进程，读写 /var/tmp 会被沙盒拦；日志与开关优先落在 App 自己容器的
/// Documents 里（headless 直接跑二进制时 home=/var/mobile，仍回退 /var/tmp）
static NSString *rb_p2p_home_dir(void) { return NSHomeDirectory() ?: @"/var/mobile"; }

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

static void rb_p2p_append(NSString *line) {
  NSString *s = [NSString stringWithFormat:@"%.3f %@\n",
                 [[NSDate date] timeIntervalSince1970], line];
  NSString *path = rb_p2p_log_path();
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
}

BOOL RbP2PFlag(void) {
  struct stat st;
  NSString *inDoc = [rb_p2p_home_dir() stringByAppendingPathComponent:@"Documents/rb_p2p"];
  if (stat(inDoc.fileSystemRepresentation, &st) == 0) return YES;
  return stat("/var/tmp/rb_p2p", &st) == 0;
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
@end

static RbP2P *gP2P = nil;
static dispatch_queue_t gSendQ = nil;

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
  RbP2PLog(@"start role=%@ name=%@ service=%@", self.role, name, RB_P2P_SERVICE);
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser
didReceiveInvitationFromPeer:(MCPeerID *)peerID
       withContext:(NSData *)context
 invitationHandler:(void (^)(BOOL, MCSession *))invitationHandler {
  BOOL accept = (self.session.connectedPeers.count == 0);
  RbP2PLog(@"invite from %@ accept=%d connected=%lu", peerID.displayName, accept,
            (unsigned long)self.session.connectedPeers.count);
  invitationHandler(accept, self.session);
}

- (void)browser:(MCNearbyServiceBrowser *)browser foundPeer:(MCPeerID *)peerID
  withDiscoveryInfo:(NSDictionary<NSString *, NSString *> *)info {
  RbP2PLog(@"found %@ role=%@", peerID.displayName, info[@"role"] ?: @"?");
  self.found[peerID.displayName] = peerID;
  if (self.session.connectedPeers.count > 0) return;
  // A 端主动邀请；B 端等着被邀，避免两边同时邀请撞车
  if ([self.role isEqualToString:@"A"]) {
    [browser invitePeer:peerID toSession:self.session withContext:nil timeout:20];
  }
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
  if (state == MCSessionStateConnected) {
    RbP2PLog(@"CONNECTED peers=%lu", (unsigned long)session.connectedPeers.count);
  }
}

- (void)session:(MCSession *)session didReceiveData:(NSData *)data fromPeer:(MCPeerID *)peerID {
  if (data.length < 1) return;
  uint8_t type = ((const uint8_t *)data.bytes)[0];
  if (type == RB_P2P_TYPE_AUDIO) {
    self.rxAudio++;
    if (self.rxAudio == 1 || self.rxAudio % 500 == 0) {
      RbP2PLog(@"rx audio frames=%ld", (long)self.rxAudio);
    }
  } else if (type == RB_P2P_TYPE_SIGNAL) {
    self.rxSignal++;
    NSString *s = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(1, data.length - 1)]
                                        encoding:NSUTF8StringEncoding];
    RbP2PLog(@"rx signal %@", s);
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
