#import "LibretroNetplayEngine.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static NSString *const kDefaultLobbyBaseURL = @"http://lobby.libretro.com/";
static NSString *const kCompatRetroArchVersion = @"1.22.2";
static NSString *const kFrontendIdent = @"RewindBox iOS";

enum { kDeltaRingSize = 64 };
static const uint32_t kMaxStallFrames = 60;
static const NSUInteger kMaxChatHistory = 24;
static const NSUInteger kMaxPeerSlots = 8;
static const size_t kMaxRollbackStateBytes = 32u * 1024u * 1024u;
static const int64_t kAnnounceIntervalUs = 20LL * 1000LL * 1000LL;
static const int64_t kPingIntervalUs = 3LL * 1000LL * 1000LL;

static int64_t MonotonicNowUs(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return (int64_t)tv.tv_sec * 1000000LL + (int64_t)tv.tv_usec;
}

static void SetNonBlockingAndNoDelay(int fd) {
  if (fd < 0) return;
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  int one = 1;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, (socklen_t)sizeof(one));
  (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one));
}

static BOOL SendAllBlockingTimeout(int fd, const void *buf, size_t len, int timeoutMs) {
  const uint8_t *p = (const uint8_t *)buf;
  size_t sent = 0;
  int64_t deadline = MonotonicNowUs() + (int64_t)timeoutMs * 1000LL;
  while (sent < len) {
    ssize_t n = send(fd, p + sent, len - sent, 0);
    if (n > 0) {
      sent += (size_t)n;
      continue;
    }
    if (n < 0 && (errno == EINTR)) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      int64_t rem = (deadline - MonotonicNowUs()) / 1000LL;
      if (rem <= 0) return NO;
      struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
      int pr = poll(&pfd, 1, (int)(rem > 250 ? 250 : rem));
      if (pr < 0 && errno != EINTR) return NO;
      continue;
    }
    return NO;
  }
  return YES;
}

static BOOL RecvAllBlockingTimeout(int fd, void *buf, size_t len, int timeoutMs) {
  uint8_t *p = (uint8_t *)buf;
  size_t got = 0;
  int64_t deadline = MonotonicNowUs() + (int64_t)timeoutMs * 1000LL;
  while (got < len) {
    ssize_t n = recv(fd, p + got, len - got, 0);
    if (n > 0) {
      got += (size_t)n;
      continue;
    }
    if (n == 0) return NO;
    if (errno == EINTR) continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      int64_t rem = (deadline - MonotonicNowUs()) / 1000LL;
      if (rem <= 0) return NO;
      struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
      int pr = poll(&pfd, 1, (int)(rem > 250 ? 250 : rem));
      if (pr < 0 && errno != EINTR) return NO;
      continue;
    }
    return NO;
  }
  return YES;
}

static int ConnectTCPWithTimeout(NSString *host,
                                 uint16_t port,
                                 int timeoutMs,
                                 struct sockaddr_storage *outAddr,
                                 socklen_t *outAddrLen) {
  if (host.length == 0 || port == 0) return -1;
  struct addrinfo hints;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  char portBuf[16];
  snprintf(portBuf, sizeof(portBuf), "%u", (unsigned)port);
  struct addrinfo *res = NULL;
  if (getaddrinfo(host.UTF8String, portBuf, &hints, &res) != 0 || res == NULL) {
    return -1;
  }
  int connectedFd = -1;
  for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
    int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) continue;
    SetNonBlockingAndNoDelay(fd);
    int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
    BOOL ok = (rc == 0);
    if (!ok && errno == EINPROGRESS) {
      struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
      int pr = poll(&pfd, 1, timeoutMs);
      if (pr > 0) {
        int err = 0;
        socklen_t errLen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0) {
          ok = YES;
        }
      }
    }
    if (ok) {
      if (outAddr != NULL && outAddrLen != NULL && ai->ai_addrlen <= sizeof(*outAddr)) {
        memcpy(outAddr, ai->ai_addr, ai->ai_addrlen);
        *outAddrLen = ai->ai_addrlen;
      }
      connectedFd = fd;
      break;
    }
    close(fd);
  }
  freeaddrinfo(res);
  return connectedFd;
}

static int StartNonBlockingTCPConnect(const struct sockaddr_storage *addr, socklen_t addrLen) {
  if (addr == NULL || addrLen == 0) return -1;
  int fd = socket(addr->ss_family, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  SetNonBlockingAndNoDelay(fd);
  int rc = connect(fd, (const struct sockaddr *)addr, addrLen);
  if (rc == 0 || errno == EINPROGRESS) return fd;
  close(fd);
  return -1;
}

static NSString *URLEncodeComponent(NSString *value) {
  NSMutableCharacterSet *allowed = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
  [allowed removeCharactersInString:@"&+=?/#%"];
  return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

#pragma mark - Model Classes

@implementation LibretroNetplayRoom

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _username = @"";
    _country = @"";
    _gameName = @"";
    _gameCRC = @"00000000";
    _coreName = @"";
    _coreVersion = @"";
    _subsystemName = @"N/A";
    _retroarchVersion = @"";
    _frontend = @"";
    _ip = @"";
    _mitmIP = @"";
    _mitmSession = @"";
    _port = LIBRETRO_NETPLAY_DEFAULT_PORT;
  }
  return self;
}

- (NSDictionary<NSString *, id> *)toDictionary {
  return @{
    @"id": @(self.roomId),
    @"username": self.username ?: @"",
    @"country": self.country ?: @"",
    @"gameName": self.gameName ?: @"",
    @"gameCRC": self.gameCRC ?: @"",
    @"coreName": self.coreName ?: @"",
    @"coreVersion": self.coreVersion ?: @"",
    @"subsystemName": self.subsystemName ?: @"N/A",
    @"retroarchVersion": self.retroarchVersion ?: @"",
    @"frontend": self.frontend ?: @"",
    @"ip": self.ip ?: @"",
    @"port": @(self.port),
    @"mitmIP": self.mitmIP ?: @"",
    @"mitmPort": @(self.mitmPort),
    @"mitmSession": self.mitmSession ?: @"",
    @"hostMethod": @(self.hostMethod),
    @"hasPassword": @(self.hasPassword),
    @"hasSpectatePassword": @(self.hasSpectatePassword),
    @"connectable": @(self.connectable),
    @"isLan": @(self.isLan),
    @"playerCount": @(self.playerCount),
    @"spectatorCount": @(self.spectatorCount),
  };
}

+ (nullable instancetype)roomFromLobbyDictionary:(NSDictionary *)dict {
  if (![dict isKindOfClass:[NSDictionary class]]) return nil;
  NSDictionary *fields = [dict[@"fields"] isKindOfClass:[NSDictionary class]] ? dict[@"fields"] : dict;
  LibretroNetplayRoom *room = [LibretroNetplayRoom new];
  room.roomId = [fields[@"id"] respondsToSelector:@selector(integerValue)] ? [fields[@"id"] integerValue] : 0;
  room.username = [fields[@"username"] isKindOfClass:[NSString class]] ? fields[@"username"] : @"";
  room.country = [fields[@"country"] isKindOfClass:[NSString class]] ? fields[@"country"] : @"";
  room.gameName = [fields[@"game_name"] isKindOfClass:[NSString class]] ? fields[@"game_name"] : @"";
  room.gameCRC = [fields[@"game_crc"] isKindOfClass:[NSString class]] ? fields[@"game_crc"] : @"00000000";
  room.coreName = [fields[@"core_name"] isKindOfClass:[NSString class]] ? fields[@"core_name"] : @"";
  room.coreVersion = [fields[@"core_version"] isKindOfClass:[NSString class]] ? fields[@"core_version"] : @"";
  room.subsystemName = [fields[@"subsystem_name"] isKindOfClass:[NSString class]] ? fields[@"subsystem_name"] : @"N/A";
  room.retroarchVersion =
      [fields[@"retroarch_version"] isKindOfClass:[NSString class]] ? fields[@"retroarch_version"] : @"";
  room.frontend = [fields[@"frontend"] isKindOfClass:[NSString class]] ? fields[@"frontend"] : @"";
  room.ip = [fields[@"ip"] isKindOfClass:[NSString class]] ? fields[@"ip"] : @"";
  room.port = [fields[@"port"] respondsToSelector:@selector(integerValue)] ? [fields[@"port"] integerValue]
                                                                           : LIBRETRO_NETPLAY_DEFAULT_PORT;
  room.mitmIP = [fields[@"mitm_ip"] isKindOfClass:[NSString class]] ? fields[@"mitm_ip"] : @"";
  room.mitmPort = [fields[@"mitm_port"] respondsToSelector:@selector(integerValue)] ? [fields[@"mitm_port"] integerValue]
                                                                                    : 0;
  room.mitmSession = [fields[@"mitm_session"] isKindOfClass:[NSString class]] ? fields[@"mitm_session"] : @"";
  room.hostMethod =
      [fields[@"host_method"] respondsToSelector:@selector(integerValue)] ? [fields[@"host_method"] integerValue] : 0;
  room.hasPassword = [fields[@"has_password"] boolValue];
  room.hasSpectatePassword = [fields[@"has_spectate_password"] boolValue];
  room.connectable = fields[@"connectable"] != nil ? [fields[@"connectable"] boolValue] : YES;
  room.playerCount =
      [fields[@"player_count"] respondsToSelector:@selector(integerValue)] ? [fields[@"player_count"] integerValue] : -1;
  room.spectatorCount = [fields[@"spectator_count"] respondsToSelector:@selector(integerValue)]
                            ? [fields[@"spectator_count"] integerValue]
                            : -1;
  if (room.coreName.length == 0 && room.gameName.length == 0) return nil;
  return room;
}

+ (instancetype)roomFromLanAdPacket:(const LibretroNetplayAdPacket *)packet address:(NSString *)address {
  LibretroNetplayRoom *room = [LibretroNetplayRoom new];
  room.isLan = YES;
  room.connectable = YES;
  room.ip = address ?: @"";
  room.port = packet->port > 0 ? packet->port : (NSInteger)LIBRETRO_NETPLAY_DEFAULT_PORT;
  room.hasPassword = (packet->hasPassword & 1u) != 0;
  room.hasSpectatePassword = (packet->hasPassword & 2u) != 0;
  room.username = [NSString stringWithUTF8String:packet->nick] ?: @"";
  room.frontend = [NSString stringWithUTF8String:packet->frontend] ?: @"";
  room.coreName = [NSString stringWithUTF8String:packet->core] ?: @"";
  room.coreVersion = [NSString stringWithUTF8String:packet->coreVersion] ?: @"";
  room.retroarchVersion = [NSString stringWithUTF8String:packet->retroarchVersion] ?: @"";
  room.gameName = [NSString stringWithUTF8String:packet->content] ?: @"";
  room.subsystemName = [NSString stringWithUTF8String:packet->subsystemName] ?: @"N/A";
  room.gameCRC = [NSString stringWithFormat:@"%08X", (unsigned)(uint32_t)packet->contentCRC];
  room.playerCount = 1;
  room.spectatorCount = 0;
  return room;
}

@end

@implementation LibretroNetplayPeerInfo
@end

@implementation LibretroNetplayChatEntry
@end

@implementation LibretroNetplayConfig

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _role = LibretroNetplayRoleInactive;
    _nickname = @"RewindBox";
    _hostAddress = @"";
    _port = LIBRETRO_NETPLAY_DEFAULT_PORT;
    _useRelay = YES;
    _relayServer = @"madrid";
    _customRelayAddress = @"";
    _mitmSession = @"";
    _password = @"";
    _spectatePassword = @"";
    _publicRoom = YES;
    _allowSpectators = YES;
    _allowPausing = YES;
    _maxPlayers = 2;
    _inputLatencyFrames = 1;
    _coreId = @"";
    _coreName = @"";
    _coreVersion = @"";
    _gameName = @"";
    _lobbyBaseURL = kDefaultLobbyBaseURL;
  }
  return self;
}

+ (instancetype)configFromDictionary:(NSDictionary *)dict {
  LibretroNetplayConfig *cfg = [LibretroNetplayConfig new];
  if (![dict isKindOfClass:[NSDictionary class]]) return cfg;
  NSString *role = [dict[@"role"] isKindOfClass:[NSString class]] ? dict[@"role"] : @"";
  if ([role isEqualToString:@"host"]) cfg.role = LibretroNetplayRoleHost;
  else if ([role isEqualToString:@"client"]) cfg.role = LibretroNetplayRoleClient;
  else if ([role isEqualToString:@"spectator"] || [role isEqualToString:@"spectate"])
    cfg.role = LibretroNetplayRoleSpectator;
  if ([dict[@"nickname"] isKindOfClass:[NSString class]] && [dict[@"nickname"] length] > 0)
    cfg.nickname = dict[@"nickname"];
  if ([dict[@"hostAddress"] isKindOfClass:[NSString class]]) cfg.hostAddress = dict[@"hostAddress"];
  if ([dict[@"port"] respondsToSelector:@selector(integerValue)]) {
    NSInteger p = [dict[@"port"] integerValue];
    if (p > 0 && p <= 65535) cfg.port = (uint16_t)p;
  }
  if (dict[@"useRelay"] != nil) cfg.useRelay = [dict[@"useRelay"] boolValue];
  if ([dict[@"relayServer"] isKindOfClass:[NSString class]] && [dict[@"relayServer"] length] > 0)
    cfg.relayServer = dict[@"relayServer"];
  if ([dict[@"customRelayAddress"] isKindOfClass:[NSString class]]) cfg.customRelayAddress = dict[@"customRelayAddress"];
  if ([dict[@"mitmSession"] isKindOfClass:[NSString class]]) cfg.mitmSession = dict[@"mitmSession"];
  if ([dict[@"password"] isKindOfClass:[NSString class]]) cfg.password = dict[@"password"];
  if ([dict[@"spectatePassword"] isKindOfClass:[NSString class]]) cfg.spectatePassword = dict[@"spectatePassword"];
  if (dict[@"publicRoom"] != nil) cfg.publicRoom = [dict[@"publicRoom"] boolValue];
  if (dict[@"allowSpectators"] != nil) cfg.allowSpectators = [dict[@"allowSpectators"] boolValue];
  if (dict[@"allowPausing"] != nil) cfg.allowPausing = [dict[@"allowPausing"] boolValue];
  if ([dict[@"maxPlayers"] respondsToSelector:@selector(integerValue)]) {
    NSInteger mp = [dict[@"maxPlayers"] integerValue];
    cfg.maxPlayers = MAX(2, MIN((NSInteger)kMaxPeerSlots, mp));
  }
  if ([dict[@"inputLatencyFrames"] respondsToSelector:@selector(integerValue)]) {
    NSInteger lat = [dict[@"inputLatencyFrames"] integerValue];
    cfg.inputLatencyFrames = MAX(0, MIN(10, lat));
  }
  if ([dict[@"coreId"] isKindOfClass:[NSString class]]) cfg.coreId = dict[@"coreId"];
  if ([dict[@"coreName"] isKindOfClass:[NSString class]]) cfg.coreName = dict[@"coreName"];
  if ([dict[@"coreVersion"] isKindOfClass:[NSString class]]) cfg.coreVersion = dict[@"coreVersion"];
  if ([dict[@"gameName"] isKindOfClass:[NSString class]]) cfg.gameName = dict[@"gameName"];
  if ([dict[@"contentCRC"] respondsToSelector:@selector(unsignedIntValue)]) {
    cfg.contentCRC = [dict[@"contentCRC"] unsignedIntValue];
  }
  if ([dict[@"lobbyBaseURL"] isKindOfClass:[NSString class]] && [dict[@"lobbyBaseURL"] length] > 0) {
    cfg.lobbyBaseURL = dict[@"lobbyBaseURL"];
  }
  return cfg;
}

@end

@implementation LibretroNetplayStatus
@end

#pragma mark - Internal Peer & Delta Frame Structures

typedef NS_ENUM(NSInteger, PeerPhase) {
  PeerPhaseHeader = 0,
  PeerPhasePreNick = 1,
  PeerPhasePreInfo = 2,
  PeerPhasePreSync = 3,
  PeerPhaseSpectating = 4,
  PeerPhasePlaying = 5,
};

@interface NetplayPeerConnection : NSObject {
 @public
  int fd;
  uint32_t clientId;
  PeerPhase phase;
  uint32_t protocol;
  uint32_t compression;
  uint32_t salt;
  BOOL passwordChecked;
  BOOL canPlay;
  uint32_t deviceMask;
  uint32_t readFrame;
  int64_t pingSentUs;
  BOOL pingInFlight;
  NSInteger pingMs;
  NSMutableData *recvBuf;
  NSMutableData *sendBuf;
  NSString *nickname;
  NSString *coreName;
  NSString *coreVersion;
  uint32_t contentCRC;
}
@end

@implementation NetplayPeerConnection
- (instancetype)initWithFd:(int)socketFd clientId:(uint32_t)cid {
  self = [super init];
  if (self != nil) {
    fd = socketFd;
    clientId = cid;
    phase = PeerPhaseHeader;
    protocol = LIBRETRO_NETPLAY_PROTOCOL_HIGH;
    compression = LIBRETRO_NETPLAY_COMPRESSION_NONE;
    pingMs = -1;
    recvBuf = [NSMutableData dataWithCapacity:4096];
    sendBuf = [NSMutableData dataWithCapacity:4096];
    nickname = @"";
    coreName = @"";
    coreVersion = @"";
  }
  return self;
}
- (void)closeSocket {
  if (fd >= 0) {
    close(fd);
    fd = -1;
  }
}
- (void)dealloc {
  [self closeSocket];
}
@end

typedef struct {
  BOOL valid;
  uint32_t frame;
  uint32_t receivedMask;  // bit i = real input received for client i
  uint32_t words[LIBRETRO_MAX_PORTS][3];
  uint32_t predictedWords[LIBRETRO_MAX_PORTS][3];
} NetplayDeltaSlot;

typedef struct {
  int fd;
  BOOL hasAddr;
  LibretroNetplayMitmId linkId;
  int64_t timeoutUs;
} NetplayPendingMitmLink;

#pragma mark - Engine Implementation

@implementation LibretroNetplayEngine {
  NSLock *_lock;
  LibretroNetplayConfig *_config;
  LibretroNetplayRole _role;
  LibretroNetplayState _state;
  BOOL _rollbackActive;
  BOOL _needsRollbackProbe;
  BOOL _relayActive;
  BOOL _publicAnnounced;
  BOOL _spectating;
  BOOL _replaying;
  BOOL _forceSendSavestate;
  BOOL _needsInitialState;
  BOOL _dirtyStatus;

  uint32_t _selfClientId;
  uint32_t _selfDeviceMask;
  uint32_t _connectedPlayersMask;
  uint32_t _configDevices[LIBRETRO_NETPLAY_MAX_DEVICES];
  uint8_t _shareModes[LIBRETRO_NETPLAY_MAX_DEVICES];
  uint32_t _deviceClients[LIBRETRO_NETPLAY_MAX_DEVICES];

  uint32_t _currentFrame;
  uint32_t _serverFrame;
  uint32_t _syncFrame;
  NSInteger _rollbackCount;
  NSInteger _stallCount;

  // Sockets (owned by engine, non-blocking after setup).
  int _listenFd;
  int _lanAdFd;
  int _mitmControlFd;
  NSString *_mitmAddress;
  uint16_t _mitmPort;
  NSString *_mitmSession;
  struct sockaddr_storage _mitmSockAddr;
  socklen_t _mitmSockAddrLen;
  NSMutableData *_mitmCtrlBuf;
  NetplayPendingMitmLink _mitmPending[8];

  NSMutableArray<NetplayPeerConnection *> *_peers;
  NSMutableArray<LibretroNetplayChatEntry *> *_chat;

  // Rollback delta ring buffer (state stored in NSArray of NSData/NSNull).
  NetplayDeltaSlot _ring[kDeltaRingSize];
  NSMutableArray *_ringStates;
  LibretroInputSnapshot _activeInput;
  LibretroInputSnapshot _lastKnownPortInputs;

  NSString *_resolvedCoreName;
  NSString *_resolvedCoreVersion;
  NSString *_resolvedGameName;
  uint32_t _resolvedCRC;
  NSString *_errorMessage;

  int64_t _nextAnnounceUs;
  int64_t _nextPingUs;
  BOOL _announceInFlight;
  uint32_t _generation;
}

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _lock = [NSLock new];
    _listenFd = -1;
    _lanAdFd = -1;
    _mitmControlFd = -1;
    _mitmAddress = @"";
    _mitmSession = @"";
    _mitmCtrlBuf = [NSMutableData dataWithCapacity:256];
    for (int i = 0; i < 8; i++) _mitmPending[i].fd = -1;
    _peers = [NSMutableArray array];
    _chat = [NSMutableArray array];
    _ringStates = [NSMutableArray arrayWithCapacity:kDeltaRingSize];
    for (NSUInteger i = 0; i < kDeltaRingSize; i++) [_ringStates addObject:[NSNull null]];
    _resolvedCoreName = @"";
    _resolvedCoreVersion = @"";
    _resolvedGameName = @"";
  }
  return self;
}

- (void)dealloc {
  [self stopLocked];
}

- (BOOL)isReplaying {
  return _replaying;
}

- (BOOL)isActive {
  [_lock lock];
  BOOL active = (_state == LibretroNetplayStateConnecting || _state == LibretroNetplayStateHosting ||
                 _state == LibretroNetplayStateConnected);
  [_lock unlock];
  return active;
}

#pragma mark - Status & Notifications

- (void)notifyStatusChanged {
  LibretroNetplayStatus *snap = [self statusSnapshot];
  void (^handler)(LibretroNetplayStatus *) = self.statusChangedHandler;
  if (handler != nil) {
    dispatch_async(dispatch_get_main_queue(), ^{
      handler(snap);
    });
  }
}

- (void)emitNotice:(NSString *)message {
  if (message.length == 0) return;
  void (^handler)(NSString *) = self.noticeHandler;
  if (handler != nil) {
    dispatch_async(dispatch_get_main_queue(), ^{
      handler(message);
    });
  }
}

- (LibretroNetplayStatus *)statusSnapshot {
  [_lock lock];
  LibretroNetplayStatus *s = [LibretroNetplayStatus new];
  s.role = _role;
  s.state = _state;
  s.rollbackActive = _rollbackActive;
  s.relayActive = _relayActive;
  s.publicAnnounced = _publicAnnounced;
  s.spectating = _spectating;
  s.currentFrame = _currentFrame;
  s.rollbackCount = _rollbackCount;
  s.stallCount = _stallCount;
  s.nickname = _config.nickname ?: @"RewindBox";
  s.hostAddress = _config.hostAddress ?: @"";
  s.port = _config.port ?: LIBRETRO_NETPLAY_DEFAULT_PORT;
  s.mitmAddress = _mitmAddress ?: @"";
  s.mitmPort = _mitmPort;
  s.mitmSession = _mitmSession ?: @"";
  s.coreName = _resolvedCoreName ?: @"";
  s.coreVersion = _resolvedCoreVersion ?: @"";
  s.gameName = _resolvedGameName ?: @"";
  s.contentCRC = _resolvedCRC;
  s.errorMessage = _errorMessage;

  NSString *inviteHost = (_relayActive && _mitmAddress.length > 0) ? _mitmAddress : s.hostAddress;
  uint16_t invitePort = (_relayActive && _mitmPort > 0) ? _mitmPort : s.port;
  if (_state == LibretroNetplayStateHosting || _state == LibretroNetplayStateConnected) {
    s.inviteCode = [LibretroNetplayEngine encodeInviteCodeWithHost:inviteHost
                                                              port:invitePort
                                                       mitmSession:(_relayActive ? _mitmSession : nil)
                                                            coreId:_config.coreId
                                                          coreName:_resolvedCoreName
                                                          gameName:_resolvedGameName
                                                        contentCRC:_resolvedCRC
                                                       hasPassword:(_config.password.length > 0)];
  } else {
    s.inviteCode = @"";
  }

  NSMutableArray<LibretroNetplayPeerInfo *> *peerInfos = [NSMutableArray array];
  LibretroNetplayPeerInfo *selfInfo = [LibretroNetplayPeerInfo new];
  selfInfo.clientId = _selfClientId;
  selfInfo.nickname = s.nickname;
  selfInfo.playing = !_spectating;
  selfInfo.deviceMask = _selfDeviceMask;
  selfInfo.pingMs = 0;
  selfInfo.isSelf = YES;
  [peerInfos addObject:selfInfo];

  NSInteger bestPing = -1;
  for (NetplayPeerConnection *peer in _peers) {
    if (peer->fd < 0) continue;
    LibretroNetplayPeerInfo *pi = [LibretroNetplayPeerInfo new];
    pi.clientId = peer->clientId;
    pi.nickname = peer->nickname.length > 0 ? peer->nickname : [NSString stringWithFormat:@"P%u", peer->clientId + 1];
    pi.playing = (peer->phase == PeerPhasePlaying);
    pi.deviceMask = peer->deviceMask;
    pi.pingMs = peer->pingMs;
    pi.isSelf = NO;
    [peerInfos addObject:pi];
    if (peer->pingMs >= 0 && (bestPing < 0 || peer->pingMs > bestPing)) {
      bestPing = peer->pingMs;
    }
  }
  s.pingMs = bestPing;
  s.peers = [peerInfos copy];
  s.chat = [_chat copy];
  [_lock unlock];
  return s;
}

#pragma mark - Start / Stop

- (void)resetDeltaRingLocked {
  memset(_ring, 0, sizeof(_ring));
  memset(&_activeInput, 0, sizeof(_activeInput));
  memset(&_lastKnownPortInputs, 0, sizeof(_lastKnownPortInputs));
  for (NSUInteger i = 0; i < kDeltaRingSize; i++) {
    _ringStates[i] = [NSNull null];
  }
  _currentFrame = 0;
  _serverFrame = 0;
  _syncFrame = 0;
  _rollbackCount = 0;
  _stallCount = 0;
}

- (void)stopLocked {
  _generation++;
  // Send polite disconnect to active peers before closing.
  uint8_t discHdr[8];
  LibretroNetplayEncodeCommandHeader(discHdr, LibretroNetplayCmdDisconnect, 0u);
  for (NetplayPeerConnection *peer in _peers) {
    if (peer->fd >= 0) {
      (void)send(peer->fd, discHdr, sizeof(discHdr), 0);
      [peer closeSocket];
    }
  }
  [_peers removeAllObjects];
  if (_listenFd >= 0) {
    close(_listenFd);
    _listenFd = -1;
  }
  if (_lanAdFd >= 0) {
    close(_lanAdFd);
    _lanAdFd = -1;
  }
  if (_mitmControlFd >= 0) {
    close(_mitmControlFd);
    _mitmControlFd = -1;
  }
  for (int i = 0; i < 8; i++) {
    if (_mitmPending[i].fd >= 0) {
      close(_mitmPending[i].fd);
      _mitmPending[i].fd = -1;
    }
  }
  [_mitmCtrlBuf setLength:0];
  _mitmAddress = @"";
  _mitmPort = 0;
  _mitmSession = @"";
  memset(&_mitmSockAddr, 0, sizeof(_mitmSockAddr));
  _mitmSockAddrLen = 0;
  _needsRollbackProbe = NO;
  _relayActive = NO;
  _publicAnnounced = NO;
  _announceInFlight = NO;
  _forceSendSavestate = NO;
  _needsInitialState = NO;
  _role = LibretroNetplayRoleInactive;
  _state = LibretroNetplayStateDisconnected;
  _errorMessage = nil;
  [self resetDeltaRingLocked];
}

- (void)stop {
  [_lock lock];
  [self stopLocked];
  [_lock unlock];
  [self notifyStatusChanged];
}

- (void)startWithConfig:(LibretroNetplayConfig *)config {
  if (config == nil || config.role == LibretroNetplayRoleInactive) {
    [self stop];
    return;
  }
  [_lock lock];
  [self stopLocked];
  uint32_t gen = _generation;
  _config = config;
  _role = config.role;
  _state = LibretroNetplayStateConnecting;
  _spectating = (config.role == LibretroNetplayRoleSpectator);
  _errorMessage = nil;
  [_chat removeAllObjects];

  id<LibretroNetplayCoreAdapter> adapter = self.coreAdapter;
  _resolvedCoreName = config.coreName.length > 0 ? config.coreName : ([adapter netplayCoreName] ?: @"");
  _resolvedCoreVersion = config.coreVersion.length > 0 ? config.coreVersion : ([adapter netplayCoreVersion] ?: @"");
  _resolvedGameName = config.gameName ?: @"";
  _resolvedCRC = config.contentCRC;

  // Savestate rollback capability is probed lazily on the emulation thread in
  // preFrameWithLocalInput: so startWithConfig: can safely be called from main.
  _rollbackActive = YES;
  _needsRollbackProbe = YES;

  // Configure default devices: up to LIBRETRO_MAX_PORTS standard analog-capable joypads.
  memset(_configDevices, 0, sizeof(_configDevices));
  memset(_shareModes, 0, sizeof(_shareModes));
  memset(_deviceClients, 0, sizeof(_deviceClients));
  for (uint32_t p = 0; p < LIBRETRO_MAX_PORTS; p++) {
    _configDevices[p] = RETRO_DEVICE_ANALOG;
  }
  if (config.role == LibretroNetplayRoleHost) {
    _selfClientId = 0u;
    _selfDeviceMask = (1u << 0);
    _connectedPlayersMask = (1u << 0);
    _deviceClients[0] = (1u << 0);
  } else {
    _selfClientId = 1u;
    _selfDeviceMask = 0u;
    _connectedPlayersMask = (1u << 0);
  }
  [_lock unlock];
  [self notifyStatusChanged];

  __weak LibretroNetplayEngine *weakSelf = self;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    LibretroNetplayEngine *engine = weakSelf;
    if (engine == nil) return;
    if (config.role == LibretroNetplayRoleHost) {
      [engine setupHostBackgroundWithConfig:config generation:gen];
    } else {
      [engine setupClientBackgroundWithConfig:config generation:gen];
    }
  });
}

#pragma mark - Host Setup (Direct + MITM Relay + LAN Responder)

- (BOOL)openLanResponderLockedOnPort:(uint16_t)tcpPort {
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) return NO;
  int one = 1;
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, (socklen_t)sizeof(one));
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, (socklen_t)sizeof(one));
  (void)setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, (socklen_t)sizeof(one));
  SetNonBlockingAndNoDelay(fd);
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_ANY);
  addr.sin_port = htons(LIBRETRO_NETPLAY_DEFAULT_PORT);
  if (bind(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
    close(fd);
    return NO;
  }
  (void)tcpPort;
  _lanAdFd = fd;
  return YES;
}

- (int)openDirectListenerOnPort:(uint16_t)port boundPort:(uint16_t *)outPort {
  int fd = socket(AF_INET6, SOCK_STREAM, 0);
  BOOL ipv6 = (fd >= 0);
  if (fd < 0) fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  int zero = 0;
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, (socklen_t)sizeof(one));
  if (ipv6) {
    (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero));
    struct sockaddr_in6 a6;
    memset(&a6, 0, sizeof(a6));
    a6.sin6_family = AF_INET6;
    a6.sin6_addr = in6addr_any;
    a6.sin6_port = htons(port);
    if (bind(fd, (struct sockaddr *)&a6, (socklen_t)sizeof(a6)) != 0) {
      close(fd);
      return -1;
    }
    socklen_t alen = sizeof(a6);
    if (getsockname(fd, (struct sockaddr *)&a6, &alen) == 0 && outPort != NULL) {
      *outPort = ntohs(a6.sin6_port);
    }
  } else {
    struct sockaddr_in a4;
    memset(&a4, 0, sizeof(a4));
    a4.sin_family = AF_INET;
    a4.sin_addr.s_addr = htonl(INADDR_ANY);
    a4.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&a4, (socklen_t)sizeof(a4)) != 0) {
      close(fd);
      return -1;
    }
    socklen_t alen = sizeof(a4);
    if (getsockname(fd, (struct sockaddr *)&a4, &alen) == 0 && outPort != NULL) {
      *outPort = ntohs(a4.sin_port);
    }
  }
  if (listen(fd, 16) != 0) {
    close(fd);
    return -1;
  }
  SetNonBlockingAndNoDelay(fd);
  return fd;
}

- (BOOL)resolveRelayServerForConfig:(LibretroNetplayConfig *)config
                         outAddress:(NSString *_Nullable *_Nonnull)outAddr
                            outPort:(uint16_t *)outPort {
  if ([config.relayServer isEqualToString:@"custom"] && config.customRelayAddress.length > 0) {
    NSArray<NSString *> *parts = [config.customRelayAddress componentsSeparatedByString:@":"];
    *outAddr = parts.firstObject;
    *outPort = (parts.count > 1 && [parts[1] integerValue] > 0)
                   ? (uint16_t)[parts[1] integerValue]
                   : (uint16_t)LIBRETRO_NETPLAY_DEFAULT_PORT;
    return (*outAddr).length > 0;
  }
  NSString *base = config.lobbyBaseURL.length > 0 ? config.lobbyBaseURL : kDefaultLobbyBaseURL;
  if (![base hasSuffix:@"/"]) base = [base stringByAppendingString:@"/"];
  NSString *handle = config.relayServer.length > 0 ? config.relayServer : @"madrid";
  NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@tunnel?name=%@", base, URLEncodeComponent(handle)]];
  if (url == nil) return NO;

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSData *respData = nil;
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:8.0];
  [req setValue:@"RetroArch" forHTTPHeaderField:@"User-Agent"];
  NSURLSessionDataTask *task =
      [NSURLSession.sharedSession dataTaskWithRequest:req
                                    completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                                      NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
                                      if (err == nil && http.statusCode == 200 && data.length > 0) {
                                        respData = data;
                                      }
                                      dispatch_semaphore_signal(sem);
                                    }];
  [task resume];
  (void)dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9 * NSEC_PER_SEC)));

  if (respData.length > 0) {
    NSString *body = [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding];
    NSString *foundAddr = nil;
    uint16_t foundPort = LIBRETRO_NETPLAY_DEFAULT_PORT;
    for (NSString *line in [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
      NSRange eq = [line rangeOfString:@"="];
      if (eq.location == NSNotFound) continue;
      NSString *k = [line substringToIndex:eq.location];
      NSString *v = [[line substringFromIndex:eq.location + 1]
          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
      if ([k isEqualToString:@"tunnel_addr"] && v.length > 0) foundAddr = v;
      else if ([k isEqualToString:@"tunnel_port"] && [v integerValue] > 0) foundPort = (uint16_t)[v integerValue];
    }
    if (foundAddr.length > 0) {
      *outAddr = foundAddr;
      *outPort = foundPort;
      return YES;
    }
  }
  // Known official RetroArch relay fallback map if tunnel query is temporarily unreachable.
  NSDictionary<NSString *, NSString *> *fallbacks = @{
    @"nyc": @"us-east1.relay.retroarch.com",
    @"madrid": @"europe-west1.relay.retroarch.com",
    @"saopaulo": @"southamerica-east1.relay.retroarch.com",
    @"singapore": @"asia-southeast1.relay.retroarch.com",
  };
  NSString *fb = fallbacks[handle];
  if (fb.length > 0) {
    *outAddr = fb;
    *outPort = LIBRETRO_NETPLAY_DEFAULT_PORT;
    return YES;
  }
  return NO;
}

- (void)setupHostBackgroundWithConfig:(LibretroNetplayConfig *)config generation:(uint32_t)gen {
  // Always open a local TCP listener (supports direct LAN joins even when MITM relay is active).
  uint16_t boundPort = config.port;
  int directFd = [self openDirectListenerOnPort:config.port boundPort:&boundPort];

  int mitmFd = -1;
  NSString *mitmAddr = @"";
  uint16_t mitmPort = 0;
  NSString *mitmSessionStr = @"";
  struct sockaddr_storage mitmSockAddr;
  socklen_t mitmSockAddrLen = 0;
  memset(&mitmSockAddr, 0, sizeof(mitmSockAddr));
  NSString *relayError = nil;

  if (config.useRelay) {
    NSString *resolvedHost = nil;
    uint16_t resolvedPort = LIBRETRO_NETPLAY_DEFAULT_PORT;
    if ([self resolveRelayServerForConfig:config outAddress:&resolvedHost outPort:&resolvedPort]) {
      int fd = ConnectTCPWithTimeout(resolvedHost, resolvedPort, 8000, &mitmSockAddr, &mitmSockAddrLen);
      if (fd >= 0) {
        LibretroNetplayMitmId reqId;
        memset(&reqId, 0, sizeof(reqId));
        reqId.magic = LIBRETRO_NETPLAY_MITM_SESSION;
        uint8_t wire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
        LibretroNetplayEncodeMitmId(wire, &reqId);
        uint8_t respWire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
        if (SendAllBlockingTimeout(fd, wire, sizeof(wire), 5000) &&
            RecvAllBlockingTimeout(fd, respWire, sizeof(respWire), 5000)) {
          LibretroNetplayMitmId respId;
          LibretroNetplayDecodeMitmId(respWire, &respId);
          BOOL nonZero = NO;
          for (size_t i = 0; i < LIBRETRO_NETPLAY_MITM_UNIQUE_LEN; i++) {
            if (respId.unique[i] != 0) nonZero = YES;
          }
          if (respId.magic == LIBRETRO_NETPLAY_MITM_SESSION && nonZero) {
            char b64[17];
            LibretroNetplayBase64Encode12(respId.unique, b64);
            mitmSessionStr = [NSString stringWithUTF8String:b64] ?: @"";
            mitmAddr = resolvedHost;
            mitmPort = resolvedPort;
            mitmFd = fd;
            SetNonBlockingAndNoDelay(mitmFd);
          } else {
            close(fd);
            relayError = @"Relay server returned invalid session token";
          }
        } else {
          close(fd);
          relayError = @"Relay tunnel handshake timed out";
        }
      } else {
        relayError = [NSString stringWithFormat:@"Unable to reach relay server %@", resolvedHost];
      }
    } else {
      relayError = @"Unable to resolve RetroArch relay server";
    }
  }

  [_lock lock];
  if (gen != _generation) {
    if (directFd >= 0) close(directFd);
    if (mitmFd >= 0) close(mitmFd);
    [_lock unlock];
    return;
  }
  if (directFd < 0 && mitmFd < 0) {
    _state = LibretroNetplayStateError;
    _errorMessage = relayError ?: [NSString stringWithFormat:@"Unable to bind Netplay port %u", config.port];
    [_lock unlock];
    [self notifyStatusChanged];
    return;
  }
  _listenFd = directFd;
  if (boundPort > 0) _config.port = boundPort;
  _mitmControlFd = mitmFd;
  _mitmAddress = mitmAddr;
  _mitmPort = mitmPort;
  _mitmSession = mitmSessionStr;
  _mitmSockAddr = mitmSockAddr;
  _mitmSockAddrLen = mitmSockAddrLen;
  _relayActive = (mitmFd >= 0);
  (void)[self openLanResponderLockedOnPort:_config.port];
  _state = LibretroNetplayStateHosting;
  _nextAnnounceUs = config.publicRoom ? (MonotonicNowUs() + 1500000LL) : -1;
  _nextPingUs = MonotonicNowUs() + kPingIntervalUs;
  [_lock unlock];

  [self notifyStatusChanged];
  if (relayError != nil && directFd >= 0) {
    [self emitNotice:[NSString stringWithFormat:@"relay_fallback:%u", boundPort]];
  }
}

#pragma mark - Client Setup (Direct or MITM Relay)

- (void)setupClientBackgroundWithConfig:(LibretroNetplayConfig *)config generation:(uint32_t)gen {
  NSString *targetHost = config.hostAddress;
  uint16_t targetPort = config.port ?: LIBRETRO_NETPLAY_DEFAULT_PORT;
  int fd = ConnectTCPWithTimeout(targetHost, targetPort, 10000, NULL, NULL);
  if (fd < 0) {
    [_lock lock];
    if (gen == _generation) {
      _state = LibretroNetplayStateError;
      _errorMessage = [NSString stringWithFormat:@"Unable to connect to %@:%u", targetHost, targetPort];
    }
    [_lock unlock];
    [self notifyStatusChanged];
    return;
  }

  BOOL usingRelay = NO;
  if (config.mitmSession.length == 16) {
    LibretroNetplayMitmId mitm;
    mitm.magic = LIBRETRO_NETPLAY_MITM_SESSION;
    if (!LibretroNetplayBase64Decode12(config.mitmSession.UTF8String, mitm.unique)) {
      close(fd);
      [_lock lock];
      if (gen == _generation) {
        _state = LibretroNetplayStateError;
        _errorMessage = @"Invalid relay session token";
      }
      [_lock unlock];
      [self notifyStatusChanged];
      return;
    }
    uint8_t wire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
    LibretroNetplayEncodeMitmId(wire, &mitm);
    if (!SendAllBlockingTimeout(fd, wire, sizeof(wire), 5000)) {
      close(fd);
      [_lock lock];
      if (gen == _generation) {
        _state = LibretroNetplayStateError;
        _errorMessage = @"Relay session link failed";
      }
      [_lock unlock];
      [self notifyStatusChanged];
      return;
    }
    usingRelay = YES;
  }

  // Send client 24-byte RANP handshake header (protocol 5 base, max 8 in salt slot).
  LibretroNetplayHandshakeHeader hdr;
  hdr.magic = LIBRETRO_NETPLAY_MAGIC;
  hdr.platformMagic = LibretroNetplayPlatformMagic();
  hdr.compressionSupported = LIBRETRO_NETPLAY_COMPRESSION_ZLIB;
  hdr.saltOrMaxProtocol = LIBRETRO_NETPLAY_PROTOCOL_HIGH;
  hdr.protocolVersion = LIBRETRO_NETPLAY_PROTOCOL_LOW;
  hdr.implMagic = LibretroNetplayImplMagic(kCompatRetroArchVersion.UTF8String, LIBRETRO_NETPLAY_PROTOCOL_HIGH);
  uint8_t hdrWire[24];
  LibretroNetplayEncodeHandshake(hdrWire, &hdr);
  if (!SendAllBlockingTimeout(fd, hdrWire, sizeof(hdrWire), 5000)) {
    close(fd);
    [_lock lock];
    if (gen == _generation) {
      _state = LibretroNetplayStateError;
      _errorMessage = @"Failed to send Netplay handshake";
    }
    [_lock unlock];
    [self notifyStatusChanged];
    return;
  }

  SetNonBlockingAndNoDelay(fd);
  [_lock lock];
  if (gen != _generation) {
    close(fd);
    [_lock unlock];
    return;
  }
  NetplayPeerConnection *hostPeer = [[NetplayPeerConnection alloc] initWithFd:fd clientId:0u];
  hostPeer->phase = PeerPhaseHeader;
  hostPeer->pingSentUs = MonotonicNowUs();
  [_peers addObject:hostPeer];
  _relayActive = usingRelay;
  if (usingRelay) {
    _mitmAddress = targetHost;
    _mitmPort = targetPort;
    _mitmSession = config.mitmSession;
  }
  _needsInitialState = YES;
  _nextPingUs = MonotonicNowUs() + kPingIntervalUs;
  [_lock unlock];
  [self notifyStatusChanged];
}

#pragma mark - Wire Packet Queuing & Flushing

- (void)queueBytes:(const void *)bytes length:(size_t)len toPeer:(NetplayPeerConnection *)peer {
  if (peer == nil || peer->fd < 0 || len == 0) return;
  [peer->sendBuf appendBytes:bytes length:len];
}

- (void)queueCommand:(uint32_t)cmd payload:(const void *_Nullable)payload length:(uint32_t)len toPeer:(NetplayPeerConnection *)peer {
  uint8_t hdr[8];
  LibretroNetplayEncodeCommandHeader(hdr, cmd, len);
  [self queueBytes:hdr length:sizeof(hdr) toPeer:peer];
  if (payload != NULL && len > 0) [self queueBytes:payload length:len toPeer:peer];
}

- (BOOL)flushPeer:(NetplayPeerConnection *)peer {
  if (peer->fd < 0) return NO;
  while (peer->sendBuf.length > 0) {
    ssize_t n = send(peer->fd, peer->sendBuf.bytes, peer->sendBuf.length, 0);
    if (n > 0) {
      [peer->sendBuf replaceBytesInRange:NSMakeRange(0, (NSUInteger)n) withBytes:NULL length:0];
      continue;
    }
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return YES;
    return NO;
  }
  return YES;
}

- (BOOL)readPeer:(NetplayPeerConnection *)peer {
  if (peer->fd < 0) return NO;
  uint8_t tmp[16384];
  for (int iter = 0; iter < 8; iter++) {
    ssize_t n = recv(peer->fd, tmp, sizeof(tmp), 0);
    if (n > 0) {
      [peer->recvBuf appendBytes:tmp length:(NSUInteger)n];
      continue;
    }
    if (n == 0) return NO;
    if (errno == EINTR) continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return YES;
    return NO;
  }
  return YES;
}

#pragma mark - Handshake & Command Processing

- (void)sendNickToPeer:(NetplayPeerConnection *)peer {
  uint8_t nick[LIBRETRO_NETPLAY_NICK_LEN];
  memset(nick, 0, sizeof(nick));
  const char *src = (_config.nickname.length > 0 ? _config.nickname : @"RewindBox").UTF8String;
  if (src != NULL) {
    size_t len = strlen(src);
    if (len >= sizeof(nick)) len = sizeof(nick) - 1u;
    memcpy(nick, src, len);
  }
  [self queueCommand:LibretroNetplayCmdNick payload:nick length:(uint32_t)sizeof(nick) toPeer:peer];
}

- (void)sendInfoToPeer:(NetplayPeerConnection *)peer {
  LibretroNetplayInfoPayload info;
  memset(&info, 0, sizeof(info));
  info.contentCRC = _resolvedCRC;
  strlcpy(info.coreName, (_resolvedCoreName ?: @"").UTF8String, sizeof(info.coreName));
  strlcpy(info.coreVersion, (_resolvedCoreVersion ?: @"").UTF8String, sizeof(info.coreVersion));
  uint8_t wire[LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES];
  LibretroNetplayEncodeInfo(wire, &info);
  [self queueCommand:LibretroNetplayCmdInfo payload:wire length:(uint32_t)sizeof(wire) toPeer:peer];
}

- (void)sendSyncToPeer:(NetplayPeerConnection *)peer {
  LibretroNetplaySyncHeader sync;
  memset(&sync, 0, sizeof(sync));
  sync.frame = _currentFrame;
  sync.clientNum = peer->clientId;
  memcpy(sync.devices, _configDevices, sizeof(sync.devices));
  memcpy(sync.shareModes, _shareModes, sizeof(sync.shareModes));
  memcpy(sync.deviceClients, _deviceClients, sizeof(sync.deviceClients));
  strlcpy(sync.nick, (peer->nickname ?: @"").UTF8String, sizeof(sync.nick));

  NSData *sram = [self.coreAdapter netplayReadSaveRAM];
  uint8_t hdrWire[LIBRETRO_NETPLAY_SYNC_HEADER_BYTES];
  LibretroNetplayEncodeSyncHeader(hdrWire, &sync);
  NSMutableData *payload = [NSMutableData dataWithBytes:hdrWire length:sizeof(hdrWire)];
  if (sram.length > 0 && sram.length <= 2 * 1024 * 1024) {
    [payload appendData:sram];
  }
  [self queueCommand:LibretroNetplayCmdSync payload:payload.bytes length:(uint32_t)payload.length toPeer:peer];

  // Protocol >= 6 settings.
  if (peer->protocol >= 6u) {
    uint8_t allowBuf[4];
    LibretroNetplayWriteBE32(allowBuf, _config.allowPausing ? 1u : 0u);
    [self queueCommand:LibretroNetplayCmdSettingAllowPausing payload:allowBuf length:4u toPeer:peer];

    uint8_t latBuf[8];
    LibretroNetplayWriteBE32(latBuf + 0, (uint32_t)_config.inputLatencyFrames);
    LibretroNetplayWriteBE32(latBuf + 4, (uint32_t)_config.inputLatencyFrames);
    [self queueCommand:LibretroNetplayCmdSettingInputLatencyFrames payload:latBuf length:8u toPeer:peer];
  }
}

- (void)broadcastModeForClient:(uint32_t)clientId
                       playing:(BOOL)playing
                    deviceMask:(uint32_t)devices
                      nickname:(NSString *)nick {
  for (NetplayPeerConnection *target in _peers) {
    if (target->fd < 0 || target->phase < PeerPhaseSpectating) continue;
    LibretroNetplayModePayload mp;
    memset(&mp, 0, sizeof(mp));
    mp.frame = _currentFrame;
    mp.mode = (clientId & 0xFFFFu) | (playing ? LIBRETRO_NETPLAY_MODE_BIT_PLAYING : 0u) |
              (target->clientId == clientId ? LIBRETRO_NETPLAY_MODE_BIT_YOU : 0u);
    mp.devices = devices;
    memcpy(mp.shareModes, _shareModes, sizeof(mp.shareModes));
    strlcpy(mp.nick, (nick ?: @"").UTF8String, sizeof(mp.nick));
    uint8_t wire[LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES];
    LibretroNetplayEncodeMode(wire, &mp);
    [self queueCommand:LibretroNetplayCmdMode payload:wire length:(uint32_t)sizeof(wire) toPeer:target];
  }
}

- (uint32_t)assignFreePlayerPortLockedForClient:(uint32_t)clientId {
  uint32_t maxSlots = (uint32_t)MIN((NSInteger)LIBRETRO_MAX_PORTS, MAX(2, _config.maxPlayers));
  for (uint32_t port = 0; port < maxSlots; port++) {
    if (_deviceClients[port] == 0u) {
      _deviceClients[port] = (1u << clientId);
      return (1u << port);
    }
  }
  return 0u;
}

- (void)releasePortsLockedForClient:(uint32_t)clientId {
  uint32_t bit = (1u << clientId);
  for (uint32_t port = 0; port < LIBRETRO_NETPLAY_MAX_DEVICES; port++) {
    _deviceClients[port] &= ~bit;
  }
  _connectedPlayersMask &= ~bit;
}

- (void)sendSavestateToPeersLocked:(NSData *)rawState {
  if (rawState.length == 0 || rawState.length > kMaxRollbackStateBytes) return;
  uint8_t *compressed = NULL;
  size_t compLen = 0;
  BOOL haveZlib = LibretroNetplayZlibCompress((const uint8_t *)rawState.bytes, rawState.length, &compressed, &compLen);

  for (NetplayPeerConnection *peer in _peers) {
    if (peer->fd < 0 || peer->phase < PeerPhaseSpectating) continue;
    BOOL useZlib = haveZlib && ((peer->compression & LIBRETRO_NETPLAY_COMPRESSION_ZLIB) != 0u);
    const uint8_t *body = useZlib ? compressed : (const uint8_t *)rawState.bytes;
    size_t bodyLen = useZlib ? compLen : rawState.length;

    uint8_t prefix[16];
    LibretroNetplayWriteBE32(prefix + 0, LibretroNetplayCmdLoadSavestate);
    LibretroNetplayWriteBE32(prefix + 4, (uint32_t)(bodyLen + 8u));
    LibretroNetplayWriteBE32(prefix + 8, _currentFrame);
    LibretroNetplayWriteBE32(prefix + 12, (uint32_t)rawState.length);
    [self queueBytes:prefix length:sizeof(prefix) toPeer:peer];
    [self queueBytes:body length:bodyLen toPeer:peer];
  }
  if (compressed != NULL) free(compressed);
}

- (BOOL)processPeerHandshakeHeader:(NetplayPeerConnection *)peer {
  if (peer->recvBuf.length < 24) return YES;
  LibretroNetplayHandshakeHeader hdr;
  LibretroNetplayDecodeHandshake((const uint8_t *)peer->recvBuf.bytes, &hdr);
  [peer->recvBuf replaceBytesInRange:NSMakeRange(0, 24) withBytes:NULL length:0];

  if (_role == LibretroNetplayRoleHost) {
    if (hdr.magic == LIBRETRO_NETPLAY_POKE_MAGIC) {
      [self sendInfoToPeer:peer];
      [self flushPeer:peer];
      return NO;
    }
    if (hdr.magic != LIBRETRO_NETPLAY_MAGIC) return NO;
    uint32_t negotiated = LibretroNetplaySelectProtocol(hdr.protocolVersion, hdr.saltOrMaxProtocol);
    if (negotiated == 0u) return NO;
    peer->protocol = negotiated;
    peer->compression = (hdr.compressionSupported & LIBRETRO_NETPLAY_COMPRESSION_ZLIB);
    BOOL needPass = (_config.password.length > 0 || _config.spectatePassword.length > 0);
    peer->salt = needPass ? (arc4random() | 1u) : 0u;
    peer->passwordChecked = !needPass;
    peer->canPlay = !needPass;

    LibretroNetplayHandshakeHeader reply;
    reply.magic = LIBRETRO_NETPLAY_MAGIC;
    reply.platformMagic = LibretroNetplayPlatformMagic();
    reply.compressionSupported = LIBRETRO_NETPLAY_COMPRESSION_ZLIB;
    reply.saltOrMaxProtocol = peer->salt;
    reply.protocolVersion = negotiated;
    reply.implMagic = LibretroNetplayImplMagic(kCompatRetroArchVersion.UTF8String, LIBRETRO_NETPLAY_PROTOCOL_HIGH);
    uint8_t wire[24];
    LibretroNetplayEncodeHandshake(wire, &reply);
    [self queueBytes:wire length:sizeof(wire) toPeer:peer];
    peer->phase = PeerPhasePreNick;
    return YES;
  } else {
    // Client side receiving server header.
    if (hdr.magic == LIBRETRO_NETPLAY_FULL_MAGIC) {
      _errorMessage = @"Room is full";
      return NO;
    }
    if (hdr.magic == LIBRETRO_NETPLAY_BANNED_MAGIC) {
      _errorMessage = @"Connection refused by host";
      return NO;
    }
    if (hdr.magic != LIBRETRO_NETPLAY_MAGIC) {
      _errorMessage = @"Remote server is not a RetroArch Netplay host";
      return NO;
    }
    if (hdr.protocolVersion < LIBRETRO_NETPLAY_PROTOCOL_LOW || hdr.protocolVersion > LIBRETRO_NETPLAY_PROTOCOL_HIGH) {
      _errorMessage = @"Incompatible Netplay protocol version";
      return NO;
    }
    peer->protocol = hdr.protocolVersion;
    peer->compression = (hdr.compressionSupported & LIBRETRO_NETPLAY_COMPRESSION_ZLIB);
    peer->salt = hdr.saltOrMaxProtocol;
    if (peer->pingSentUs > 0) {
      peer->pingMs = (NSInteger)MAX(1LL, (MonotonicNowUs() - peer->pingSentUs) / 1000LL);
    }
    if (peer->salt != 0u) {
      NSString *pw = (_role == LibretroNetplayRoleSpectator && _config.spectatePassword.length > 0)
                         ? _config.spectatePassword
                         : (_config.password ?: @"");
      char hex[65];
      LibretroNetplayHashPassword(peer->salt, pw.UTF8String, hex);
      [self queueCommand:LibretroNetplayCmdPassword payload:hex length:LIBRETRO_NETPLAY_PASS_HASH_LEN toPeer:peer];
    }
    [self sendNickToPeer:peer];
    peer->phase = PeerPhasePreNick;
    return YES;
  }
}

- (void)appendChatLockedFrom:(NSString *)nick message:(NSString *)msg {
  LibretroNetplayChatEntry *entry = [LibretroNetplayChatEntry new];
  entry.nickname = nick ?: @"";
  entry.message = msg ?: @"";
  entry.timestamp = NSDate.date.timeIntervalSince1970;
  [_chat addObject:entry];
  while (_chat.count > kMaxChatHistory) [_chat removeObjectAtIndex:0];
  _dirtyStatus = YES;
}

- (void)storeInputWordsLocked:(const uint32_t *)words
                        count:(uint32_t)wordCount
                     forFrame:(uint32_t)frame
                     clientId:(uint32_t)clientId
                   deviceMask:(uint32_t)devices {
  NSUInteger idx = frame % kDeltaRingSize;
  NetplayDeltaSlot *slot = &_ring[idx];
  if (!slot->valid || slot->frame != frame) {
    memset(slot, 0, sizeof(*slot));
    slot->valid = YES;
    slot->frame = frame;
  }
  uint32_t off = 0;
  for (uint32_t port = 0; port < LIBRETRO_MAX_PORTS && off < wordCount; port++) {
    if ((devices & (1u << port)) == 0u) continue;
    uint32_t dwords = LibretroNetplayExpectedInputWords(_configDevices, (1u << port));
    for (uint32_t w = 0; w < dwords && w < 3u && off < wordCount; w++) {
      slot->words[port][w] = words[off++];
    }
    _lastKnownPortInputs.buttons[port] = (uint16_t)(slot->words[port][0] & 0xFFFFu);
    if (dwords >= 3u) {
      LibretroNetplayUnpackAnalog(slot->words[port][1], &_lastKnownPortInputs.analog[port][0][0],
                                  &_lastKnownPortInputs.analog[port][0][1]);
      LibretroNetplayUnpackAnalog(slot->words[port][2], &_lastKnownPortInputs.analog[port][1][0],
                                  &_lastKnownPortInputs.analog[port][1][1]);
    }
  }
  if (clientId < LIBRETRO_NETPLAY_MAX_CLIENTS) {
    slot->receivedMask |= (1u << clientId);
  }
}

- (void)sendInputForFrame:(uint32_t)frame
                 clientId:(uint32_t)clientId
               deviceMask:(uint32_t)devices
                    words:(const uint32_t *)words
                wordCount:(uint32_t)wordCount
                excluding:(nullable NetplayPeerConnection *)excluded {
  (void)devices;
  uint32_t payloadLen = (2u + wordCount) * 4u;
  uint8_t buf[8 + 2 * 4 + LIBRETRO_MAX_PORTS * 3 * 4];
  if (8u + payloadLen > sizeof(buf)) return;
  LibretroNetplayEncodeCommandHeader(buf, LibretroNetplayCmdInput, payloadLen);
  LibretroNetplayWriteBE32(buf + 8, frame);
  LibretroNetplayWriteBE32(buf + 12, clientId);
  for (uint32_t i = 0; i < wordCount; i++) {
    LibretroNetplayWriteBE32(buf + 16 + i * 4u, words[i]);
  }
  for (NetplayPeerConnection *peer in _peers) {
    if (peer == excluded || peer->fd < 0 || peer->phase < PeerPhaseSpectating) continue;
    [self queueBytes:buf length:(size_t)(8u + payloadLen) toPeer:peer];
  }
}

- (BOOL)processPeerCommands:(NetplayPeerConnection *)peer {
  if (peer->phase == PeerPhaseHeader) {
    if (![self processPeerHandshakeHeader:peer]) return NO;
    if (peer->phase == PeerPhaseHeader) return YES;
  }

  while (peer->recvBuf.length >= 8) {
    uint32_t cmd = 0;
    uint32_t payloadLen = 0;
    LibretroNetplayDecodeCommandHeader((const uint8_t *)peer->recvBuf.bytes, &cmd, &payloadLen);
    if (payloadLen > kMaxRollbackStateBytes + 1024u) return NO;
    if (peer->recvBuf.length < 8u + payloadLen) break;

    const uint8_t *payload = (const uint8_t *)peer->recvBuf.bytes + 8;
    BOOL keep = YES;

    switch (cmd) {
      case LibretroNetplayCmdAck:
        break;
      case LibretroNetplayCmdNak:
      case LibretroNetplayCmdDisconnect:
        keep = NO;
        break;

      case LibretroNetplayCmdPassword: {
        if (_role != LibretroNetplayRoleHost || payloadLen != LIBRETRO_NETPLAY_PASS_HASH_LEN) {
          keep = NO;
          break;
        }
        BOOL matchedPlay = NO;
        BOOL matchedSpec = NO;
        if (_config.password.length > 0) {
          char expected[65];
          LibretroNetplayHashPassword(peer->salt, _config.password.UTF8String, expected);
          matchedPlay = LibretroNetplayConstantTimeEqual(payload, expected, LIBRETRO_NETPLAY_PASS_HASH_LEN);
        }
        if (_config.spectatePassword.length > 0) {
          char expected[65];
          LibretroNetplayHashPassword(peer->salt, _config.spectatePassword.UTF8String, expected);
          matchedSpec = LibretroNetplayConstantTimeEqual(payload, expected, LIBRETRO_NETPLAY_PASS_HASH_LEN);
        }
        if (!matchedPlay && !matchedSpec) {
          [self queueCommand:LibretroNetplayCmdNak payload:NULL length:0u toPeer:peer];
          (void)[self flushPeer:peer];
          keep = NO;
          break;
        }
        peer->passwordChecked = YES;
        peer->canPlay = matchedPlay || (_config.password.length == 0);
        break;
      }

      case LibretroNetplayCmdNick: {
        if (payloadLen != LIBRETRO_NETPLAY_NICK_LEN) {
          keep = NO;
          break;
        }
        char nickBuf[LIBRETRO_NETPLAY_NICK_LEN];
        memcpy(nickBuf, payload, LIBRETRO_NETPLAY_NICK_LEN - 1u);
        nickBuf[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
        peer->nickname = [NSString stringWithUTF8String:nickBuf] ?: @"Player";
        if (_role == LibretroNetplayRoleHost) {
          if (!peer->passwordChecked) {
            keep = NO;
            break;
          }
          [self sendNickToPeer:peer];
          [self sendInfoToPeer:peer];
          peer->phase = PeerPhasePreInfo;
        } else {
          peer->phase = PeerPhasePreInfo;
        }
        _dirtyStatus = YES;
        break;
      }

      case LibretroNetplayCmdInfo: {
        LibretroNetplayInfoPayload info;
        if (!LibretroNetplayDecodeInfo(payload, payloadLen, &info)) {
          keep = NO;
          break;
        }
        peer->contentCRC = info.contentCRC;
        peer->coreName = [NSString stringWithUTF8String:info.coreName] ?: @"";
        peer->coreVersion = [NSString stringWithUTF8String:info.coreVersion] ?: @"";
        if (_role == LibretroNetplayRoleHost) {
          // Accept peer into room (spectating initially; client sends CMD_PLAY to take a pad).
          peer->phase = PeerPhaseSpectating;
          peer->readFrame = _currentFrame;
          [self sendSyncToPeer:peer];
          _forceSendSavestate = YES;
          _dirtyStatus = YES;
          [self emitNotice:[NSString stringWithFormat:@"joined:%@", peer->nickname ?: @""]];
        } else {
          [self sendInfoToPeer:peer];
          peer->phase = PeerPhasePreSync;
        }
        break;
      }

      case LibretroNetplayCmdSync: {
        if (_role == LibretroNetplayRoleHost) {
          keep = NO;
          break;
        }
        LibretroNetplaySyncHeader sync;
        if (!LibretroNetplayDecodeSyncHeader(payload, payloadLen, &sync)) {
          keep = NO;
          break;
        }
        _selfClientId = sync.clientNum & 0xFFFFu;
        _currentFrame = sync.frame;
        _serverFrame = sync.frame;
        _syncFrame = sync.frame;
        memcpy(_configDevices, sync.devices, sizeof(_configDevices));
        memcpy(_shareModes, sync.shareModes, sizeof(_shareModes));
        memcpy(_deviceClients, sync.deviceClients, sizeof(_deviceClients));
        _connectedPlayersMask = 0u;
        for (uint32_t p = 0; p < LIBRETRO_NETPLAY_MAX_DEVICES; p++) {
          _connectedPlayersMask |= _deviceClients[p];
        }
        peer->deviceMask = 0u;
        for (uint32_t p = 0; p < LIBRETRO_NETPLAY_MAX_DEVICES; p++) {
          if ((_deviceClients[p] & 1u) != 0u) peer->deviceMask |= (1u << p);
        }
        peer->readFrame = sync.frame;
        peer->phase = PeerPhasePlaying;
        // Apply trailing SRAM if present.
        if (payloadLen > LIBRETRO_NETPLAY_SYNC_HEADER_BYTES) {
          NSData *sram = [NSData dataWithBytes:payload + LIBRETRO_NETPLAY_SYNC_HEADER_BYTES
                                        length:payloadLen - LIBRETRO_NETPLAY_SYNC_HEADER_BYTES];
          [self.coreAdapter netplayWriteSaveRAM:sram];
        }
        _state = LibretroNetplayStateConnected;
        // Request player slot if client did not join explicitly as spectator.
        if (_role == LibretroNetplayRoleClient) {
          uint8_t playPayload[4] = {0, 0, 0, 0};
          [self queueCommand:LibretroNetplayCmdPlay payload:playPayload length:4u toPeer:peer];
        } else {
          _spectating = YES;
        }
        _dirtyStatus = YES;
        [self emitNotice:[NSString stringWithFormat:@"connected:%@", peer->nickname ?: @""]];
        break;
      }

      case LibretroNetplayCmdPlay: {
        if (_role != LibretroNetplayRoleHost || payloadLen != 4u) {
          keep = NO;
          break;
        }
        if (!peer->canPlay) {
          uint8_t reason[4];
          LibretroNetplayWriteBE32(reason, LibretroNetplayModeRefusedUnprivileged);
          [self queueCommand:LibretroNetplayCmdModeRefused payload:reason length:4u toPeer:peer];
          break;
        }
        uint32_t assigned = [self assignFreePlayerPortLockedForClient:peer->clientId];
        if (assigned == 0u) {
          uint8_t reason[4];
          LibretroNetplayWriteBE32(reason, LibretroNetplayModeRefusedNoSlots);
          [self queueCommand:LibretroNetplayCmdModeRefused payload:reason length:4u toPeer:peer];
          break;
        }
        peer->deviceMask = assigned;
        peer->phase = PeerPhasePlaying;
        peer->readFrame = _currentFrame;
        _connectedPlayersMask |= (1u << peer->clientId);
        [self broadcastModeForClient:peer->clientId playing:YES deviceMask:assigned nickname:peer->nickname];
        _forceSendSavestate = YES;
        _dirtyStatus = YES;
        break;
      }

      case LibretroNetplayCmdSpectate: {
        if (_role != LibretroNetplayRoleHost) {
          keep = NO;
          break;
        }
        [self releasePortsLockedForClient:peer->clientId];
        peer->deviceMask = 0u;
        peer->phase = PeerPhaseSpectating;
        [self broadcastModeForClient:peer->clientId playing:NO deviceMask:0u nickname:peer->nickname];
        _dirtyStatus = YES;
        break;
      }

      case LibretroNetplayCmdMode: {
        if (_role == LibretroNetplayRoleHost) {
          keep = NO;
          break;
        }
        LibretroNetplayModePayload mp;
        if (!LibretroNetplayDecodeMode(payload, payloadLen, &mp)) {
          keep = NO;
          break;
        }
        uint32_t cid = mp.mode & 0xFFFFu;
        BOOL isPlaying = (mp.mode & LIBRETRO_NETPLAY_MODE_BIT_PLAYING) != 0u;
        BOOL isYou = (mp.mode & LIBRETRO_NETPLAY_MODE_BIT_YOU) != 0u;
        memcpy(_shareModes, mp.shareModes, sizeof(_shareModes));
        for (uint32_t p = 0; p < LIBRETRO_NETPLAY_MAX_DEVICES; p++) {
          if (isPlaying && ((mp.devices & (1u << p)) != 0u)) {
            _deviceClients[p] |= (1u << cid);
          } else {
            _deviceClients[p] &= ~(1u << cid);
          }
        }
        if (isPlaying) _connectedPlayersMask |= (1u << cid);
        else _connectedPlayersMask &= ~(1u << cid);
        if (isYou) {
          _spectating = !isPlaying;
          _selfDeviceMask = isPlaying ? mp.devices : 0u;
        }
        _dirtyStatus = YES;
        break;
      }

      case LibretroNetplayCmdModeRefused: {
        _spectating = YES;
        _selfDeviceMask = 0u;
        _dirtyStatus = YES;
        [self emitNotice:@"spectator_only"];
        break;
      }

      case LibretroNetplayCmdInput: {
        if (payloadLen < 8u) {
          keep = NO;
          break;
        }
        uint32_t frame = LibretroNetplayReadBE32(payload + 0);
        uint32_t cid = LibretroNetplayReadBE32(payload + 4) & 0xFFFFu;
        if (_role == LibretroNetplayRoleHost) cid = peer->clientId;
        uint32_t dmask = 0u;
        for (uint32_t p = 0; p < LIBRETRO_NETPLAY_MAX_DEVICES; p++) {
          if ((_deviceClients[p] & (1u << cid)) != 0u) dmask |= (1u << p);
        }
        uint32_t expectedWords = LibretroNetplayExpectedInputWords(_configDevices, dmask);
        uint32_t wordCount = (payloadLen - 8u) / 4u;
        if (wordCount == expectedWords && wordCount <= LIBRETRO_MAX_PORTS * 3u) {
          uint32_t words[LIBRETRO_MAX_PORTS * 3u];
          for (uint32_t i = 0; i < wordCount; i++) {
            words[i] = LibretroNetplayReadBE32(payload + 8u + i * 4u);
          }
          [self storeInputWordsLocked:words count:wordCount forFrame:frame clientId:cid deviceMask:dmask];
          if (cid == 0u && _role != LibretroNetplayRoleHost && frame >= _serverFrame) {
            _serverFrame = frame + 1u;
          }
          if (frame >= peer->readFrame) peer->readFrame = frame + 1u;
          // Host forwards remote player inputs to all other connected peers.
          if (_role == LibretroNetplayRoleHost) {
            [self sendInputForFrame:frame clientId:cid deviceMask:dmask words:words wordCount:wordCount excluding:peer];
          }
        }
        break;
      }

      case LibretroNetplayCmdNoInput: {
        if (payloadLen == 4u && _role != LibretroNetplayRoleHost) {
          uint32_t frame = LibretroNetplayReadBE32(payload);
          if (frame >= _serverFrame) _serverFrame = frame + 1u;
        }
        break;
      }

      case LibretroNetplayCmdRequestSavestate: {
        if (_role == LibretroNetplayRoleHost) _forceSendSavestate = YES;
        break;
      }

      case LibretroNetplayCmdLoadSavestate: {
        if (_role == LibretroNetplayRoleHost || payloadLen < 8u) {
          keep = NO;
          break;
        }
        uint32_t stateFrame = LibretroNetplayReadBE32(payload + 0);
        uint32_t rawSize = LibretroNetplayReadBE32(payload + 4);
        const uint8_t *stateBytes = payload + 8;
        size_t stateBytesLen = payloadLen - 8u;
        NSData *stateData = nil;
        if ((peer->compression & LIBRETRO_NETPLAY_COMPRESSION_ZLIB) != 0u && stateBytesLen > 0) {
          uint8_t *rawOut = NULL;
          size_t rawOutLen = 0;
          if (LibretroNetplayZlibDecompress(stateBytes, stateBytesLen, rawSize, &rawOut, &rawOutLen)) {
            stateData = [NSData dataWithBytesNoCopy:rawOut length:rawOutLen freeWhenDone:YES];
          }
        } else if (stateBytesLen > 0) {
          stateData = [NSData dataWithBytes:stateBytes length:stateBytesLen];
        }
        if (stateData != nil) {
          if ([self.coreAdapter netplayUnserializeState:stateData]) {
            _currentFrame = stateFrame;
            _serverFrame = stateFrame;
            _syncFrame = stateFrame;
            _needsInitialState = NO;
            // Store synced state in the ring at stateFrame.
            NSUInteger idx = stateFrame % kDeltaRingSize;
            memset(&_ring[idx], 0, sizeof(_ring[idx]));
            _ring[idx].valid = YES;
            _ring[idx].frame = stateFrame;
            _ringStates[idx] = stateData;
          }
        }
        break;
      }

      case LibretroNetplayCmdReset: {
        [self.coreAdapter netplayResetContent];
        if (_role == LibretroNetplayRoleHost) _forceSendSavestate = YES;
        break;
      }

      case LibretroNetplayCmdPlayerChat: {
        if (_role == LibretroNetplayRoleHost) {
          if (payloadLen > 0 && payloadLen < LIBRETRO_NETPLAY_CHAT_MAX_SIZE) {
            NSString *msg = [[NSString alloc] initWithBytes:payload length:payloadLen encoding:NSUTF8StringEncoding];
            if (msg.length > 0) {
              [self appendChatLockedFrom:peer->nickname message:msg];
              [self broadcastChatLockedFrom:peer->nickname message:msg];
            }
          }
        } else if (payloadLen > LIBRETRO_NETPLAY_NICK_LEN &&
                   payloadLen < LIBRETRO_NETPLAY_NICK_LEN + LIBRETRO_NETPLAY_CHAT_MAX_SIZE) {
          char nickBuf[LIBRETRO_NETPLAY_NICK_LEN];
          memcpy(nickBuf, payload, LIBRETRO_NETPLAY_NICK_LEN - 1u);
          nickBuf[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
          NSString *nick = [NSString stringWithUTF8String:nickBuf] ?: @"";
          NSString *msg = [[NSString alloc] initWithBytes:payload + LIBRETRO_NETPLAY_NICK_LEN
                                                   length:payloadLen - LIBRETRO_NETPLAY_NICK_LEN
                                                 encoding:NSUTF8StringEncoding];
          if (msg.length > 0) {
            [self appendChatLockedFrom:nick message:msg];
            [self emitNotice:[NSString stringWithFormat:@"%@: %@", nick, msg]];
          }
        }
        break;
      }

      case LibretroNetplayCmdPingRequest: {
        [self queueCommand:LibretroNetplayCmdPingResponse payload:NULL length:0u toPeer:peer];
        break;
      }

      case LibretroNetplayCmdPingResponse: {
        if (peer->pingInFlight) {
          peer->pingMs = (NSInteger)MAX(1LL, (MonotonicNowUs() - peer->pingSentUs) / 1000LL);
          peer->pingInFlight = NO;
          _dirtyStatus = YES;
        }
        break;
      }

      default:
        // Ignore informational / future extension commands cleanly.
        break;
    }

    [peer->recvBuf replaceBytesInRange:NSMakeRange(0, 8u + payloadLen) withBytes:NULL length:0];
    if (!keep) return NO;
  }
  return YES;
}

- (void)broadcastChatLockedFrom:(NSString *)nick message:(NSString *)msg {
  NSData *msgBytes = [msg dataUsingEncoding:NSUTF8StringEncoding];
  if (msgBytes.length == 0) return;
  NSUInteger capped = MIN(msgBytes.length, (NSUInteger)(LIBRETRO_NETPLAY_CHAT_MAX_SIZE - 1u));
  NSMutableData *wire = [NSMutableData dataWithLength:LIBRETRO_NETPLAY_NICK_LEN + capped];
  uint8_t *dst = (uint8_t *)wire.mutableBytes;
  strlcpy((char *)dst, (nick ?: @"").UTF8String, LIBRETRO_NETPLAY_NICK_LEN);
  memcpy(dst + LIBRETRO_NETPLAY_NICK_LEN, msgBytes.bytes, capped);
  for (NetplayPeerConnection *peer in _peers) {
    if (peer->fd < 0 || peer->phase < PeerPhaseSpectating) continue;
    [self queueCommand:LibretroNetplayCmdPlayerChat payload:wire.bytes length:(uint32_t)wire.length toPeer:peer];
  }
}

#pragma mark - Host Accept, MITM Control, LAN Responder, Lobby Heartbeat

- (uint32_t)allocateClientIdLocked {
  for (uint32_t cid = 1; cid < kMaxPeerSlots; cid++) {
    BOOL used = NO;
    for (NetplayPeerConnection *p in _peers) {
      if (p->clientId == cid) {
        used = YES;
        break;
      }
    }
    if (!used) return cid;
  }
  return 0u;
}

- (void)acceptDirectConnectionsLocked {
  if (_listenFd < 0) return;
  for (int i = 0; i < 4; i++) {
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    int cfd = accept(_listenFd, (struct sockaddr *)&ss, &slen);
    if (cfd < 0) break;
    SetNonBlockingAndNoDelay(cfd);
    uint32_t cid = [self allocateClientIdLocked];
    if (cid == 0u) {
      uint8_t full[24];
      memset(full, 0, sizeof(full));
      LibretroNetplayWriteBE32(full, LIBRETRO_NETPLAY_FULL_MAGIC);
      (void)send(cfd, full, sizeof(full), 0);
      close(cfd);
      continue;
    }
    NetplayPeerConnection *peer = [[NetplayPeerConnection alloc] initWithFd:cfd clientId:cid];
    [_peers addObject:peer];
    _dirtyStatus = YES;
  }
}

- (void)pollMitmControlLocked {
  if (_mitmControlFd < 0) return;
  uint8_t tmp[256];
  ssize_t n = recv(_mitmControlFd, tmp, sizeof(tmp), 0);
  if (n > 0) {
    [_mitmCtrlBuf appendBytes:tmp length:(NSUInteger)n];
  } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
    close(_mitmControlFd);
    _mitmControlFd = -1;
    _relayActive = NO;
    _dirtyStatus = YES;
    return;
  }

  int64_t nowUs = MonotonicNowUs();
  // Parse control packets from the RetroArch MITM relay server.
  while (_mitmCtrlBuf.length >= 4) {
    uint32_t magic = LibretroNetplayReadBE32((const uint8_t *)_mitmCtrlBuf.bytes);
    if (magic == LIBRETRO_NETPLAY_MITM_PING) {
      uint8_t pong[4];
      LibretroNetplayWriteBE32(pong, LIBRETRO_NETPLAY_MITM_PING);
      (void)send(_mitmControlFd, pong, sizeof(pong), 0);
      [_mitmCtrlBuf replaceBytesInRange:NSMakeRange(0, 4) withBytes:NULL length:0];
      continue;
    }
    if (magic == LIBRETRO_NETPLAY_MITM_LINK) {
      if (_mitmCtrlBuf.length < LIBRETRO_NETPLAY_MITM_ID_BYTES) break;
      LibretroNetplayMitmId linkId;
      LibretroNetplayDecodeMitmId((const uint8_t *)_mitmCtrlBuf.bytes, &linkId);
      [_mitmCtrlBuf replaceBytesInRange:NSMakeRange(0, LIBRETRO_NETPLAY_MITM_ID_BYTES) withBytes:NULL length:0];

      // Queue non-blocking link socket back to cached relay sockaddr and request peer address (RATA).
      for (int i = 0; i < 8; i++) {
        if (_mitmPending[i].fd < 0) {
          int lfd = StartNonBlockingTCPConnect(&_mitmSockAddr, _mitmSockAddrLen);
          if (lfd >= 0) {
            LibretroNetplayMitmId reqAddr = linkId;
            reqAddr.magic = LIBRETRO_NETPLAY_MITM_ADDR;
            uint8_t reqWire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
            LibretroNetplayEncodeMitmId(reqWire, &reqAddr);
            (void)send(_mitmControlFd, reqWire, sizeof(reqWire), 0);
            _mitmPending[i].fd = lfd;
            _mitmPending[i].hasAddr = NO;
            _mitmPending[i].linkId = linkId;
            _mitmPending[i].timeoutUs = nowUs + 15LL * 1000000LL;
          }
          break;
        }
      }
      continue;
    }
    if (magic == LIBRETRO_NETPLAY_MITM_ADDR) {
      size_t totalLen = LIBRETRO_NETPLAY_MITM_ID_BYTES + 16u;
      if (_mitmCtrlBuf.length < totalLen) break;
      LibretroNetplayMitmId addrId;
      LibretroNetplayDecodeMitmId((const uint8_t *)_mitmCtrlBuf.bytes, &addrId);
      [_mitmCtrlBuf replaceBytesInRange:NSMakeRange(0, totalLen) withBytes:NULL length:0];
      for (int i = 0; i < 8; i++) {
        if (_mitmPending[i].fd >= 0 && !_mitmPending[i].hasAddr &&
            memcmp(_mitmPending[i].linkId.unique, addrId.unique, LIBRETRO_NETPLAY_MITM_UNIQUE_LEN) == 0) {
          _mitmPending[i].hasAddr = YES;
          break;
        }
      }
      continue;
    }
    // Unknown control byte: drop control channel cleanly.
    close(_mitmControlFd);
    _mitmControlFd = -1;
    _relayActive = NO;
    break;
  }

  // Complete any pending tunnel link once its non-blocking connect is writable and RATA arrived.
  for (int i = 0; i < 8; i++) {
    if (_mitmPending[i].fd < 0) continue;
    if (nowUs >= _mitmPending[i].timeoutUs) {
      close(_mitmPending[i].fd);
      _mitmPending[i].fd = -1;
      continue;
    }
    if (!_mitmPending[i].hasAddr) continue;
    struct pollfd pfd = {.fd = _mitmPending[i].fd, .events = POLLOUT, .revents = 0};
    if (poll(&pfd, 1, 0) <= 0) continue;
    int soErr = 0;
    socklen_t soLen = sizeof(soErr);
    if (getsockopt(_mitmPending[i].fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
      close(_mitmPending[i].fd);
      _mitmPending[i].fd = -1;
      continue;
    }
    uint8_t linkWire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
    LibretroNetplayEncodeMitmId(linkWire, &_mitmPending[i].linkId);
    ssize_t wn = send(_mitmPending[i].fd, linkWire, sizeof(linkWire), 0);
    if (wn == (ssize_t)sizeof(linkWire)) {
      uint32_t cid = [self allocateClientIdLocked];
      if (cid > 0u) {
        NetplayPeerConnection *peer = [[NetplayPeerConnection alloc] initWithFd:_mitmPending[i].fd clientId:cid];
        [_peers addObject:peer];
        _dirtyStatus = YES;
      } else {
        close(_mitmPending[i].fd);
      }
      _mitmPending[i].fd = -1;
    } else if (wn < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
      close(_mitmPending[i].fd);
      _mitmPending[i].fd = -1;
    }
  }
}

- (void)pollLanResponderLocked {
  if (_lanAdFd < 0) return;
  uint8_t q[4];
  struct sockaddr_storage from;
  socklen_t fromLen = sizeof(from);
  ssize_t n = recvfrom(_lanAdFd, q, sizeof(q), 0, (struct sockaddr *)&from, &fromLen);
  if (n != 4 || LibretroNetplayReadBE32(q) != LIBRETRO_NETPLAY_DISCOVERY_QUERY) return;

  LibretroNetplayAdPacket ad;
  memset(&ad, 0, sizeof(ad));
  ad.header = LIBRETRO_NETPLAY_DISCOVERY_RESPONSE;
  ad.contentCRC = (int32_t)_resolvedCRC;
  ad.port = (int32_t)_config.port;
  ad.hasPassword = (_config.password.length > 0 ? 1u : 0u) | (_config.spectatePassword.length > 0 ? 2u : 0u);
  strlcpy(ad.nick, (_config.nickname ?: @"RewindBox").UTF8String, sizeof(ad.nick));
  strlcpy(ad.frontend, kFrontendIdent.UTF8String, sizeof(ad.frontend));
  strlcpy(ad.core, (_resolvedCoreName ?: @"").UTF8String, sizeof(ad.core));
  strlcpy(ad.coreVersion, (_resolvedCoreVersion ?: @"").UTF8String, sizeof(ad.coreVersion));
  strlcpy(ad.retroarchVersion, kCompatRetroArchVersion.UTF8String, sizeof(ad.retroarchVersion));
  strlcpy(ad.content, (_resolvedGameName ?: @"").UTF8String, sizeof(ad.content));
  strlcpy(ad.subsystemName, "N/A", sizeof(ad.subsystemName));

  uint8_t wire[LIBRETRO_NETPLAY_AD_PACKET_BYTES];
  LibretroNetplayEncodeAdPacket(wire, &ad);
  (void)sendto(_lanAdFd, wire, sizeof(wire), 0, (struct sockaddr *)&from, fromLen);
}

- (void)maybeAnnounceLobbyLocked:(int64_t)nowUs {
  if (_role != LibretroNetplayRoleHost || !_config.publicRoom || _announceInFlight) return;
  if (_nextAnnounceUs < 0 || nowUs < _nextAnnounceUs) return;

  _announceInFlight = YES;
  _nextAnnounceUs = nowUs + kAnnounceIntervalUs;
  uint32_t gen = _generation;

  int players = _spectating ? 0 : 1;
  int spectators = _spectating ? 1 : 0;
  for (NetplayPeerConnection *p in _peers) {
    if (p->fd < 0) continue;
    if (p->phase == PeerPhasePlaying) players++;
    else if (p->phase == PeerPhaseSpectating) spectators++;
  }

  NSString *base = _config.lobbyBaseURL.length > 0 ? _config.lobbyBaseURL : kDefaultLobbyBaseURL;
  if (![base hasSuffix:@"/"]) base = [base stringByAppendingString:@"/"];
  NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"add"]];
  if (url == nil) {
    _announceInFlight = NO;
    return;
  }

  NSString *mitmHandle = _relayActive ? (_config.relayServer ?: @"madrid") : @"";
  NSString *customAddr = (_relayActive && [_config.relayServer isEqualToString:@"custom"]) ? _mitmAddress : @"";
  int customPort = (customAddr.length > 0) ? (int)_mitmPort : 0;
  NSString *form = [NSString
      stringWithFormat:@"username=%@&core_name=%@&core_version=%@&game_name=%@&game_crc=%08X&port=%u&"
                       @"mitm_server=%@&has_password=%d&has_spectate_password=%d&force_mitm=%d&"
                       @"retroarch_version=%@&frontend=%@&subsystem_name=N%%2FA&mitm_session=%@&"
                       @"mitm_custom_addr=%@&mitm_custom_port=%d&player_count=%d&spectator_count=%d",
                       URLEncodeComponent(_config.nickname ?: @"RewindBox"),
                       URLEncodeComponent(_resolvedCoreName ?: @""),
                       URLEncodeComponent(_resolvedCoreVersion ?: @""),
                       URLEncodeComponent(_resolvedGameName ?: @"N/A"),
                       (unsigned)_resolvedCRC,
                       (unsigned)_config.port,
                       URLEncodeComponent(mitmHandle),
                       _config.password.length > 0 ? 1 : 0,
                       _config.spectatePassword.length > 0 ? 1 : 0,
                       _relayActive ? 1 : 0,
                       URLEncodeComponent(kCompatRetroArchVersion),
                       URLEncodeComponent(kFrontendIdent),
                       URLEncodeComponent(_relayActive ? (_mitmSession ?: @"") : @""),
                       URLEncodeComponent(customAddr),
                       customPort,
                       players,
                       spectators];

  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:8.0];
  req.HTTPMethod = @"POST";
  [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
  [req setValue:@"RetroArch" forHTTPHeaderField:@"User-Agent"];
  req.HTTPBody = [form dataUsingEncoding:NSUTF8StringEncoding];

  __weak LibretroNetplayEngine *weakSelf = self;
  NSURLSessionDataTask *task =
      [NSURLSession.sharedSession dataTaskWithRequest:req
                                    completionHandler:^(__unused NSData *data, NSURLResponse *resp, NSError *err) {
                                      LibretroNetplayEngine *engine = weakSelf;
                                      if (engine == nil) return;
                                      NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
                                      BOOL ok = (err == nil && http.statusCode >= 200 && http.statusCode < 300);
                                      [engine->_lock lock];
                                      if (engine->_generation == gen) {
                                        engine->_announceInFlight = NO;
                                        if (ok && !engine->_publicAnnounced) {
                                          engine->_publicAnnounced = YES;
                                          engine->_dirtyStatus = YES;
                                        }
                                      }
                                      [engine->_lock unlock];
                                      if (ok) [engine notifyStatusChanged];
                                    }];
  [task resume];
}

- (void)pollNetworkLocked {
  int64_t nowUs = MonotonicNowUs();
  if (_role == LibretroNetplayRoleHost) {
    [self acceptDirectConnectionsLocked];
    [self pollMitmControlLocked];
    [self pollLanResponderLocked];
    [self maybeAnnounceLobbyLocked:nowUs];
  }

  BOOL shouldPing = (nowUs >= _nextPingUs);
  if (shouldPing) _nextPingUs = nowUs + kPingIntervalUs;

  NSMutableArray<NetplayPeerConnection *> *dead = nil;
  for (NetplayPeerConnection *peer in [_peers copy]) {
    if (shouldPing && peer->phase >= PeerPhaseSpectating && !peer->pingInFlight) {
      peer->pingSentUs = nowUs;
      peer->pingInFlight = YES;
      [self queueCommand:LibretroNetplayCmdPingRequest payload:NULL length:0u toPeer:peer];
    }
    BOOL alive = [self readPeer:peer] && [self processPeerCommands:peer] && [self flushPeer:peer];
    if (!alive) {
      if (dead == nil) dead = [NSMutableArray array];
      [dead addObject:peer];
    }
  }

  for (NetplayPeerConnection *peer in dead) {
    NSString *nick = peer->nickname;
    uint32_t cid = peer->clientId;
    [peer closeSocket];
    [_peers removeObject:peer];
    if (_role == LibretroNetplayRoleHost) {
      [self releasePortsLockedForClient:cid];
      [self broadcastModeForClient:cid playing:NO deviceMask:0u nickname:nick];
      if (nick.length > 0) [self emitNotice:[NSString stringWithFormat:@"left:%@", nick]];
    } else {
      // Lost connection to host.
      _state = LibretroNetplayStateError;
      if (_errorMessage.length == 0) _errorMessage = @"Disconnected from host";
      [self emitNotice:@"disconnected"];
    }
    _dirtyStatus = YES;
  }
}

#pragma mark - Emulation Frame Synchronization (Pre / Fill / Post)

- (void)encodeLocalInput:(const LibretroInputSnapshot *)local
              intoWords:(uint32_t *)words
              wordCount:(uint32_t *)outCount
             deviceMask:(uint32_t)mask {
  uint32_t off = 0;
  for (uint32_t port = 0; port < LIBRETRO_MAX_PORTS; port++) {
    if ((mask & (1u << port)) == 0u) continue;
    uint32_t dwords = LibretroNetplayExpectedInputWords(_configDevices, (1u << port));
    // Local physical/touch controls arrive on port 0 of `local`.
    if (dwords >= 1u) words[off++] = (uint32_t)local->buttons[0];
    if (dwords >= 3u) {
      words[off++] = LibretroNetplayPackAnalog(local->analog[0][0][0], local->analog[0][0][1]);
      words[off++] = LibretroNetplayPackAnalog(local->analog[0][1][0], local->analog[0][1][1]);
    }
  }
  if (outCount != NULL) *outCount = off;
}

- (void)buildActiveInputSnapshotLockedForSlot:(const NetplayDeltaSlot *)slot
                                   localInput:(const LibretroInputSnapshot *)local {
  LibretroInputSnapshot snap;
  memset(&snap, 0, sizeof(snap));
  for (uint32_t port = 0; port < LIBRETRO_MAX_PORTS; port++) {
    uint32_t ownerMask = _deviceClients[port];
    if (ownerMask == 0u) continue;
    // Combine all clients driving this port (supports shared controller ports).
    BOOL haveReal = ((slot->receivedMask & ownerMask) != 0u);
    const uint32_t *w = haveReal ? slot->words[port] : slot->predictedWords[port];
    snap.buttons[port] = (uint16_t)(w[0] & 0xFFFFu);
    uint32_t dwords = LibretroNetplayExpectedInputWords(_configDevices, (1u << port));
    if (dwords >= 3u) {
      LibretroNetplayUnpackAnalog(w[1], &snap.analog[port][0][0], &snap.analog[port][0][1]);
      LibretroNetplayUnpackAnalog(w[2], &snap.analog[port][1][0], &snap.analog[port][1][1]);
    }
  }
  if (!_spectating && local != NULL) {
    snap.pointerX = local->pointerX;
    snap.pointerY = local->pointerY;
    snap.pointerPressed = local->pointerPressed;
  }
  _activeInput = snap;
}

- (BOOL)preFrameWithLocalInput:(const LibretroInputSnapshot *)localInput {
  BOOL notify = NO;
  [_lock lock];
  if (_state == LibretroNetplayStateDisconnected || _state == LibretroNetplayStateError) {
    [_lock unlock];
    return YES;
  }

  if (_needsRollbackProbe) {
    _needsRollbackProbe = NO;
    NSData *probe = [self.coreAdapter netplaySerializeState];
    _rollbackActive = (probe != nil && probe.length > 0 && probe.length <= kMaxRollbackStateBytes);
    _dirtyStatus = YES;
  }

  [self pollNetworkLocked];

  // If client is still handshaking or waiting for initial savestate, stall cleanly.
  if (_role != LibretroNetplayRoleHost &&
      (_state != LibretroNetplayStateConnected || (_needsInitialState && _rollbackActive))) {
    notify = _dirtyStatus;
    _dirtyStatus = NO;
    [_lock unlock];
    if (notify) [self notifyStatusChanged];
    return NO;
  }

  // Stall protection: don't run more than kMaxStallFrames ahead of connected players.
  if (_role != LibretroNetplayRoleHost && _currentFrame > _serverFrame + kMaxStallFrames) {
    _stallCount++;
    [_lock unlock];
    return NO;
  }
  if (_role == LibretroNetplayRoleHost) {
    for (NetplayPeerConnection *p in _peers) {
      if (p->fd >= 0 && p->phase == PeerPhasePlaying && _currentFrame > p->readFrame + kMaxStallFrames) {
        _stallCount++;
        [_lock unlock];
        return NO;
      }
    }
  }

  // Capture rollback savestate before executing current frame when peers are present.
  NSData *frameState = nil;
  BOOL hasPeers = (_peers.count > 0);
  if (hasPeers && (_rollbackActive || _forceSendSavestate)) {
    frameState = [self.coreAdapter netplaySerializeState];
    if (_forceSendSavestate && _role == LibretroNetplayRoleHost && frameState != nil) {
      [self sendSavestateToPeersLocked:frameState];
      _forceSendSavestate = NO;
    }
  }

  uint32_t frame = _currentFrame;
  NSUInteger idx = frame % kDeltaRingSize;
  NetplayDeltaSlot *slot = &_ring[idx];
  if (!slot->valid || slot->frame != frame) {
    memset(slot, 0, sizeof(*slot));
    slot->valid = YES;
    slot->frame = frame;
  }
  if (frameState != nil) _ringStates[idx] = frameState;

  // Seed predicted inputs from last known remote inputs so rollback can detect mispredictions.
  for (uint32_t port = 0; port < LIBRETRO_MAX_PORTS; port++) {
    slot->predictedWords[port][0] = (uint32_t)_lastKnownPortInputs.buttons[port];
    slot->predictedWords[port][1] =
        LibretroNetplayPackAnalog(_lastKnownPortInputs.analog[port][0][0], _lastKnownPortInputs.analog[port][0][1]);
    slot->predictedWords[port][2] =
        LibretroNetplayPackAnalog(_lastKnownPortInputs.analog[port][1][0], _lastKnownPortInputs.analog[port][1][1]);
  }

  // Record & transmit local player input (with configured input latency offset).
  if (!_spectating && _selfDeviceMask != 0u && localInput != NULL) {
    uint32_t inputFrame = frame + (uint32_t)_config.inputLatencyFrames;
    uint32_t localWords[LIBRETRO_MAX_PORTS * 3u];
    uint32_t wordCount = 0;
    [self encodeLocalInput:localInput intoWords:localWords wordCount:&wordCount deviceMask:_selfDeviceMask];
    [self storeInputWordsLocked:localWords count:wordCount forFrame:inputFrame clientId:_selfClientId deviceMask:_selfDeviceMask];
    if (hasPeers) {
      [self sendInputForFrame:inputFrame clientId:_selfClientId deviceMask:_selfDeviceMask words:localWords wordCount:wordCount excluding:nil];
    }
  } else if (_role == LibretroNetplayRoleHost && hasPeers) {
    // Spectating host still clocks connected clients with CMD_NOINPUT.
    uint8_t frameBuf[4];
    LibretroNetplayWriteBE32(frameBuf, frame);
    for (NetplayPeerConnection *p in _peers) {
      if (p->fd >= 0 && p->phase >= PeerPhaseSpectating) {
        [self queueCommand:LibretroNetplayCmdNoInput payload:frameBuf length:4u toPeer:p];
      }
    }
  }

  for (NetplayPeerConnection *p in _peers) (void)[self flushPeer:p];
  [self buildActiveInputSnapshotLockedForSlot:slot localInput:localInput];

  notify = _dirtyStatus;
  _dirtyStatus = NO;
  [_lock unlock];
  if (notify) [self notifyStatusChanged];
  return YES;
}

- (void)fillInputSnapshot:(LibretroInputSnapshot *)snapshot {
  if (snapshot == NULL) return;
  [_lock lock];
  *snapshot = _activeInput;
  [_lock unlock];
}

- (void)postFrame {
  [_lock lock];
  if (_state != LibretroNetplayStateHosting && _state != LibretroNetplayStateConnected) {
    [_lock unlock];
    return;
  }
  _currentFrame++;

  // Poll once more to catch any late input packet immediately.
  [self pollNetworkLocked];

  // Rollback check: find earliest unconfirmed past frame with newly arrived mismatched remote input.
  if (_rollbackActive && _peers.count > 0 && _currentFrame > _syncFrame) {
    uint32_t earliestMismatch = UINT32_MAX;
    uint32_t start = (_currentFrame > kDeltaRingSize - 2u) ? (_currentFrame - (uint32_t)(kDeltaRingSize - 2u)) : _syncFrame;
    if (start < _syncFrame) start = _syncFrame;
    for (uint32_t f = start; f < _currentFrame; f++) {
      NSUInteger idx = f % kDeltaRingSize;
      NetplayDeltaSlot *slot = &_ring[idx];
      if (!slot->valid || slot->frame != f) continue;
      uint32_t remoteMask = _connectedPlayersMask & ~(1u << _selfClientId);
      if ((slot->receivedMask & remoteMask) != remoteMask) break;
      BOOL mismatch = NO;
      for (uint32_t port = 0; port < LIBRETRO_MAX_PORTS; port++) {
        if ((_deviceClients[port] & remoteMask) == 0u) continue;
        if (memcmp(slot->words[port], slot->predictedWords[port], sizeof(slot->words[port])) != 0) {
          mismatch = YES;
          break;
        }
      }
      if (mismatch) {
        earliestMismatch = f;
        break;
      }
      _syncFrame = f + 1u;
    }

    if (earliestMismatch != UINT32_MAX) {
      NSUInteger rbIdx = earliestMismatch % kDeltaRingSize;
      id stateObj = _ringStates[rbIdx];
      if ([stateObj isKindOfClass:[NSData class]]) {
        id<LibretroNetplayCoreAdapter> adapter = self.coreAdapter;
        if (adapter != nil && [adapter netplayUnserializeState:(NSData *)stateObj]) {
          _replaying = YES;
          _rollbackCount++;
          for (uint32_t f = earliestMismatch; f < _currentFrame; f++) {
            NSUInteger idx = f % kDeltaRingSize;
            NetplayDeltaSlot *slot = &_ring[idx];
            if (slot->valid && slot->frame == f) {
              memcpy(slot->predictedWords, slot->words, sizeof(slot->predictedWords));
              [self buildActiveInputSnapshotLockedForSlot:slot localInput:NULL];
            }
            [_lock unlock];
            [adapter netplayRunReplayFrame];
            [_lock lock];
            NSData *rebuilt = [adapter netplaySerializeState];
            if (rebuilt != nil) _ringStates[(f + 1u) % kDeltaRingSize] = rebuilt;
          }
          _replaying = NO;
          _syncFrame = earliestMismatch + 1u;
        }
      }
    }
  }

  BOOL notify = _dirtyStatus;
  _dirtyStatus = NO;
  [_lock unlock];
  if (notify) [self notifyStatusChanged];
}

- (void)pollWhilePaused {
  [_lock lock];
  if (_state == LibretroNetplayStateHosting || _state == LibretroNetplayStateConnected ||
      _state == LibretroNetplayStateConnecting) {
    [self pollNetworkLocked];
  }
  BOOL notify = _dirtyStatus;
  _dirtyStatus = NO;
  [_lock unlock];
  if (notify) [self notifyStatusChanged];
}

#pragma mark - Room Actions

- (void)sendChatMessage:(NSString *)message {
  NSString *trimmed = [message stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (trimmed.length == 0) return;
  [_lock lock];
  if (_role == LibretroNetplayRoleHost) {
    NSString *nick = _config.nickname ?: @"RewindBox";
    [self appendChatLockedFrom:nick message:trimmed];
    [self broadcastChatLockedFrom:nick message:trimmed];
    for (NetplayPeerConnection *p in _peers) (void)[self flushPeer:p];
  } else if (_peers.count > 0) {
    NetplayPeerConnection *host = _peers.firstObject;
    NSData *utf8 = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger len = MIN(utf8.length, (NSUInteger)(LIBRETRO_NETPLAY_CHAT_MAX_SIZE - 1u));
    [self queueCommand:LibretroNetplayCmdPlayerChat payload:utf8.bytes length:(uint32_t)len toPeer:host];
    (void)[self flushPeer:host];
  }
  [_lock unlock];
  [self notifyStatusChanged];
}

- (void)requestSpectate:(BOOL)spectate {
  [_lock lock];
  if (_role == LibretroNetplayRoleHost) {
    _spectating = spectate;
    if (spectate) {
      [self releasePortsLockedForClient:0u];
      _selfDeviceMask = 0u;
    } else if (_selfDeviceMask == 0u) {
      _selfDeviceMask = [self assignFreePlayerPortLockedForClient:0u];
      if (_selfDeviceMask != 0u) _connectedPlayersMask |= 1u;
    }
    [self broadcastModeForClient:0u playing:!_spectating deviceMask:_selfDeviceMask nickname:_config.nickname];
    for (NetplayPeerConnection *p in _peers) (void)[self flushPeer:p];
    _dirtyStatus = YES;
  } else if (_peers.count > 0) {
    NetplayPeerConnection *host = _peers.firstObject;
    if (spectate) {
      [self queueCommand:LibretroNetplayCmdSpectate payload:NULL length:0u toPeer:host];
    } else {
      uint8_t zero[4] = {0, 0, 0, 0};
      [self queueCommand:LibretroNetplayCmdPlay payload:zero length:4u toPeer:host];
    }
    (void)[self flushPeer:host];
  }
  [_lock unlock];
  [self notifyStatusChanged];
}

- (void)kickClient:(uint32_t)clientId {
  [_lock lock];
  if (_role == LibretroNetplayRoleHost && clientId > 0u) {
    NetplayPeerConnection *found = nil;
    for (NetplayPeerConnection *p in _peers) {
      if (p->clientId == clientId) {
        found = p;
        break;
      }
    }
    if (found != nil) {
      [self queueCommand:LibretroNetplayCmdDisconnect payload:NULL length:0u toPeer:found];
      (void)[self flushPeer:found];
      NSString *nick = found->nickname;
      [found closeSocket];
      [_peers removeObject:found];
      [self releasePortsLockedForClient:clientId];
      [self broadcastModeForClient:clientId playing:NO deviceMask:0u nickname:nick];
    }
  }
  [_lock unlock];
  [self notifyStatusChanged];
}

- (void)notifyContentReset {
  [_lock lock];
  if (_state == LibretroNetplayStateHosting || _state == LibretroNetplayStateConnected) {
    for (NetplayPeerConnection *p in _peers) {
      if (p->fd >= 0 && p->phase >= PeerPhaseSpectating) {
        [self queueCommand:LibretroNetplayCmdReset payload:NULL length:0u toPeer:p];
        (void)[self flushPeer:p];
      }
    }
    if (_role == LibretroNetplayRoleHost) _forceSendSavestate = YES;
  }
  [_lock unlock];
}

#pragma mark - Invite Codes (RBN1)

+ (NSString *)encodeInviteCodeWithHost:(NSString *)host
                                  port:(uint16_t)port
                           mitmSession:(nullable NSString *)mitmSession
                                coreId:(nullable NSString *)coreId
                              coreName:(nullable NSString *)coreName
                              gameName:(nullable NSString *)gameName
                            contentCRC:(uint32_t)contentCRC
                           hasPassword:(BOOL)hasPassword {
  NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionary];
  payload[@"h"] = host ?: @"";
  payload[@"p"] = @(port ?: LIBRETRO_NETPLAY_DEFAULT_PORT);
  if (mitmSession.length > 0) payload[@"m"] = mitmSession;
  if (coreId.length > 0) payload[@"c"] = coreId;
  if (coreName.length > 0) payload[@"cn"] = coreName;
  if (gameName.length > 0) payload[@"g"] = gameName;
  if (contentCRC != 0u) payload[@"crc"] = [NSString stringWithFormat:@"%08X", contentCRC];
  if (hasPassword) payload[@"pw"] = @YES;
  NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
  if (json == nil) return @"";
  NSString *b64 = [json base64EncodedStringWithOptions:0];
  b64 = [[b64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"]
      stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
  b64 = [b64 stringByReplacingOccurrencesOfString:@"=" withString:@""];
  return [@"RBN1:" stringByAppendingString:b64];
}

+ (nullable NSDictionary<NSString *, id> *)decodeInviteCode:(NSString *)code {
  NSString *trimmed = [code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (![trimmed hasPrefix:@"RBN1:"]) return nil;
  NSString *body = [trimmed substringFromIndex:5];
  body = [[body stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
      stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
  while ((body.length % 4) != 0) body = [body stringByAppendingString:@"="];
  NSData *raw = [[NSData alloc] initWithBase64EncodedString:body options:0];
  if (raw == nil) return nil;
  id parsed = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
  return [parsed isKindOfClass:[NSDictionary class]] ? (NSDictionary<NSString *, id> *)parsed : nil;
}

#pragma mark - Lobby & LAN Discovery

+ (void)fetchPublicRoomsFromBaseURL:(nullable NSString *)baseURL
                         completion:(void (^)(NSArray<LibretroNetplayRoom *> *rooms, NSError *_Nullable error))completion {
  NSString *base = baseURL.length > 0 ? baseURL : kDefaultLobbyBaseURL;
  if (![base hasSuffix:@"/"]) base = [base stringByAppendingString:@"/"];
  NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"list/"]];
  if (url == nil) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(@[], nil);
    });
    return;
  }
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:10.0];
  [req setValue:@"RetroArch" forHTTPHeaderField:@"User-Agent"];
  NSURLSessionDataTask *task = [NSURLSession.sharedSession
      dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
          if (err != nil || data == nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
              completion(@[], err);
            });
            return;
          }
          NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
          if (http != nil && http.statusCode != 200) {
            NSError *httpErr = [NSError errorWithDomain:@"LibretroNetplay"
                                                   code:http.statusCode
                                               userInfo:@{
                                                 NSLocalizedDescriptionKey:
                                                     [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]
                                               }];
            dispatch_async(dispatch_get_main_queue(), ^{
              completion(@[], httpErr);
            });
            return;
          }
          id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
          NSMutableArray<LibretroNetplayRoom *> *rooms = [NSMutableArray array];
          if ([obj isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)obj) {
              LibretroNetplayRoom *room = [LibretroNetplayRoom roomFromLobbyDictionary:item];
              if (room != nil) [rooms addObject:room];
            }
          }
          dispatch_async(dispatch_get_main_queue(), ^{
            completion([rooms copy], nil);
          });
        }];
  [task resume];
}

+ (void)discoverLanRoomsWithTimeout:(NSTimeInterval)timeoutSeconds
                         completion:(void (^)(NSArray<LibretroNetplayRoom *> *rooms))completion {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSMutableArray<LibretroNetplayRoom *> *found = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd >= 0) {
      int one = 1;
      (void)setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, (socklen_t)sizeof(one));
      SetNonBlockingAndNoDelay(fd);

      struct sockaddr_in bcast;
      memset(&bcast, 0, sizeof(bcast));
      bcast.sin_family = AF_INET;
      bcast.sin_addr.s_addr = htonl(INADDR_BROADCAST);
      bcast.sin_port = htons(LIBRETRO_NETPLAY_DEFAULT_PORT);

      uint8_t query[4];
      LibretroNetplayWriteBE32(query, LIBRETRO_NETPLAY_DISCOVERY_QUERY);
      (void)sendto(fd, query, sizeof(query), 0, (struct sockaddr *)&bcast, (socklen_t)sizeof(bcast));

      // Also probe loopback (useful for local host tests and multi-process testing).
      struct sockaddr_in lo = bcast;
      lo.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      (void)sendto(fd, query, sizeof(query), 0, (struct sockaddr *)&lo, (socklen_t)sizeof(lo));

      int64_t deadline = MonotonicNowUs() + (int64_t)(MAX(0.15, MIN(5.0, timeoutSeconds)) * 1000000.0);
      while (MonotonicNowUs() < deadline) {
        int64_t remMs = (deadline - MonotonicNowUs()) / 1000LL;
        if (remMs <= 0) break;
        struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
        int pr = poll(&pfd, 1, (int)MIN(remMs, 100LL));
        if (pr <= 0) continue;
        uint8_t buf[LIBRETRO_NETPLAY_AD_PACKET_BYTES];
        struct sockaddr_in from;
        socklen_t fromLen = sizeof(from);
        ssize_t rn = recvfrom(fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &fromLen);
        if (rn != (ssize_t)sizeof(buf)) continue;
        LibretroNetplayAdPacket ad;
        if (!LibretroNetplayDecodeAdPacket(buf, (size_t)rn, &ad)) continue;
        if (ad.header != LIBRETRO_NETPLAY_DISCOVERY_RESPONSE) continue;
        char ipStr[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &from.sin_addr, ipStr, sizeof(ipStr)) == NULL) continue;
        NSString *addr = [NSString stringWithUTF8String:ipStr] ?: @"";
        NSString *dedup = [NSString stringWithFormat:@"%@:%d", addr, ad.port];
        if ([seen containsObject:dedup]) continue;
        [seen addObject:dedup];
        [found addObject:[LibretroNetplayRoom roomFromLanAdPacket:&ad address:addr]];
      }
      close(fd);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      completion([found copy]);
    });
  });
}

@end
