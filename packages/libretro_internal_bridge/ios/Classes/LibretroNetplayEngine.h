// Portable RetroArch-compatible Netplay engine for RewindBox's embedded
// libretro host (all libretro cores). Compiles on both macOS host tests and
// iOS arm64 without UIKit.
#import <Foundation/Foundation.h>

#import "LibretroCoreHost.h"
#import "LibretroNetplayProtocol.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LibretroNetplayRole) {
  LibretroNetplayRoleInactive = 0,
  LibretroNetplayRoleHost = 1,
  LibretroNetplayRoleClient = 2,
  LibretroNetplayRoleSpectator = 3,
};

typedef NS_ENUM(NSInteger, LibretroNetplayState) {
  LibretroNetplayStateDisconnected = 0,
  LibretroNetplayStateConnecting = 1,
  LibretroNetplayStateHosting = 2,
  LibretroNetplayStateConnected = 3,
  LibretroNetplayStateError = 4,
};

/// Room metadata parsed from RetroArch's public lobby or LAN UDP discovery.
@interface LibretroNetplayRoom : NSObject
@property(nonatomic, assign) NSInteger roomId;
@property(nonatomic, copy) NSString *username;
@property(nonatomic, copy) NSString *country;
@property(nonatomic, copy) NSString *gameName;
@property(nonatomic, copy) NSString *gameCRC;
@property(nonatomic, copy) NSString *coreName;
@property(nonatomic, copy) NSString *coreVersion;
@property(nonatomic, copy) NSString *subsystemName;
@property(nonatomic, copy) NSString *retroarchVersion;
@property(nonatomic, copy) NSString *frontend;
@property(nonatomic, copy) NSString *ip;
@property(nonatomic, assign) NSInteger port;
@property(nonatomic, copy) NSString *mitmIP;
@property(nonatomic, assign) NSInteger mitmPort;
@property(nonatomic, copy) NSString *mitmSession;
@property(nonatomic, assign) NSInteger hostMethod;  // 0=manual, 1=upnp, 3=mitm
@property(nonatomic, assign) BOOL hasPassword;
@property(nonatomic, assign) BOOL hasSpectatePassword;
@property(nonatomic, assign) BOOL connectable;
@property(nonatomic, assign) BOOL isLan;
@property(nonatomic, assign) NSInteger playerCount;
@property(nonatomic, assign) NSInteger spectatorCount;
- (NSDictionary<NSString *, id> *)toDictionary;
+ (nullable instancetype)roomFromLobbyDictionary:(NSDictionary *)dict;
+ (instancetype)roomFromLanAdPacket:(const LibretroNetplayAdPacket *)packet address:(NSString *)address;
@end

/// Peer visible in an active Netplay room.
@interface LibretroNetplayPeerInfo : NSObject
@property(nonatomic, assign) uint32_t clientId;
@property(nonatomic, copy) NSString *nickname;
@property(nonatomic, assign) BOOL playing;
@property(nonatomic, assign) uint32_t deviceMask;
@property(nonatomic, assign) NSInteger pingMs;
@property(nonatomic, assign) BOOL isSelf;
@end

/// Single chat message in an active Netplay room.
@interface LibretroNetplayChatEntry : NSObject
@property(nonatomic, copy) NSString *nickname;
@property(nonatomic, copy) NSString *message;
@property(nonatomic, assign) NSTimeInterval timestamp;
@end

/// Configuration used to start hosting or joining a RetroArch Netplay session.
@interface LibretroNetplayConfig : NSObject
@property(nonatomic, assign) LibretroNetplayRole role;
@property(nonatomic, copy) NSString *nickname;
@property(nonatomic, copy) NSString *hostAddress;
@property(nonatomic, assign) uint16_t port;
@property(nonatomic, assign) BOOL useRelay;
/// Relay region handle ("madrid", "nyc", "saopaulo", "singapore", "custom").
@property(nonatomic, copy) NSString *relayServer;
/// Custom relay "host[:port]" when relayServer == "custom".
@property(nonatomic, copy) NSString *customRelayAddress;
/// Base64 16-char MITM session token (set by client when joining a relay room).
@property(nonatomic, copy) NSString *mitmSession;
@property(nonatomic, copy) NSString *password;
@property(nonatomic, copy) NSString *spectatePassword;
@property(nonatomic, assign) BOOL publicRoom;
@property(nonatomic, assign) BOOL allowSpectators;
@property(nonatomic, assign) BOOL allowPausing;
@property(nonatomic, assign) NSInteger maxPlayers;
@property(nonatomic, assign) NSInteger inputLatencyFrames;
/// Optional core / content identity for room announcements and invite codes.
@property(nonatomic, copy) NSString *coreId;
@property(nonatomic, copy) NSString *coreName;
@property(nonatomic, copy) NSString *coreVersion;
@property(nonatomic, copy) NSString *gameName;
@property(nonatomic, assign) uint32_t contentCRC;
/// Optional override for lobby base URL (tests); defaults to "http://lobby.libretro.com/".
@property(nonatomic, copy) NSString *lobbyBaseURL;
+ (instancetype)configFromDictionary:(NSDictionary *)dict;
@end

/// Immutable status snapshot safe to read from the UI / main thread.
@interface LibretroNetplayStatus : NSObject
@property(nonatomic, assign) LibretroNetplayRole role;
@property(nonatomic, assign) LibretroNetplayState state;
@property(nonatomic, assign) BOOL rollbackActive;
@property(nonatomic, assign) BOOL relayActive;
@property(nonatomic, assign) BOOL publicAnnounced;
@property(nonatomic, assign) BOOL spectating;
@property(nonatomic, assign) uint32_t currentFrame;
@property(nonatomic, assign) NSInteger pingMs;
@property(nonatomic, assign) NSInteger rollbackCount;
@property(nonatomic, assign) NSInteger stallCount;
@property(nonatomic, copy) NSString *nickname;
@property(nonatomic, copy) NSString *hostAddress;
@property(nonatomic, assign) uint16_t port;
@property(nonatomic, copy) NSString *mitmAddress;
@property(nonatomic, assign) uint16_t mitmPort;
@property(nonatomic, copy) NSString *mitmSession;
@property(nonatomic, copy) NSString *inviteCode;
@property(nonatomic, copy) NSString *coreName;
@property(nonatomic, copy) NSString *coreVersion;
@property(nonatomic, copy) NSString *gameName;
@property(nonatomic, assign) uint32_t contentCRC;
@property(nonatomic, copy, nullable) NSString *errorMessage;
@property(nonatomic, copy) NSArray<LibretroNetplayPeerInfo *> *peers;
@property(nonatomic, copy) NSArray<LibretroNetplayChatEntry *> *chat;
@end

/// Core hooks consumed by the Netplay engine on the emulation thread.
/// Decoupled from LibretroCoreHost so portable host tests can drive a mock core.
@protocol LibretroNetplayCoreAdapter <NSObject>
- (NSString *)netplayCoreName;
- (NSString *)netplayCoreVersion;
- (nullable NSData *)netplaySerializeState;
- (BOOL)netplayUnserializeState:(NSData *)state;
- (nullable NSData *)netplayReadSaveRAM;
- (void)netplayWriteSaveRAM:(NSData *)sram;
- (void)netplayRunReplayFrame;
- (void)netplayResetContent;
@end

/// RewindBox RetroArch Netplay engine (host + client + MITM relay + lobby + LAN).
@interface LibretroNetplayEngine : NSObject

@property(nonatomic, weak, nullable) id<LibretroNetplayCoreAdapter> coreAdapter;
/// Called on the main queue whenever state, peers, or chat change.
@property(nonatomic, copy, nullable) void (^statusChangedHandler)(LibretroNetplayStatus *status);
/// Called on the main queue for brief in-game HUD toast notifications.
@property(nonatomic, copy, nullable) void (^noticeHandler)(NSString *message);

/// YES while replaying frames during rollback (session suppresses audio output).
@property(nonatomic, readonly) BOOL isReplaying;
/// YES while hosting or connected (fast-forward disabled, network active).
@property(nonatomic, readonly) BOOL isActive;

- (LibretroNetplayStatus *)statusSnapshot;

/// Starts hosting or connecting asynchronously. Safe to call from any thread.
- (void)startWithConfig:(LibretroNetplayConfig *)config;
/// Stops hosting or disconnects cleanly, notifying connected peers.
- (void)stop;

/// Called on the emulation thread before `retro_run`. Polls sockets, exchanges
/// inputs, handles handshakes/MITM/LAN/lobby, captures rollback savestates, and
/// returns NO when the emulation thread should stall one frame waiting on peers.
- (BOOL)preFrameWithLocalInput:(const LibretroInputSnapshot *)localInput;

/// Called on the emulation thread inside `coreHost:fillInput:`. Populates all
/// ports in `snapshot` with the active frame's synchronized inputs (local + remote).
- (void)fillInputSnapshot:(LibretroInputSnapshot *)snapshot;

/// Called on the emulation thread after `retro_run`. Replays mispredicted past
/// frames if delayed remote inputs arrived.
- (void)postFrame;

/// Pumps non-frame network duties (handshakes, pings, MITM keepalives, lobby
/// announce, LAN ads) while the game is paused in the in-game menu.
- (void)pollWhilePaused;

/// Actions callable from the UI thread while active.
- (void)sendChatMessage:(NSString *)message;
- (void)requestSpectate:(BOOL)spectate;
- (void)kickClient:(uint32_t)clientId;
- (void)notifyContentReset;

/// Encodes / decodes shareable RewindBox invite codes ("RBN1:<base64url>").
+ (NSString *)encodeInviteCodeWithHost:(NSString *)host
                                  port:(uint16_t)port
                           mitmSession:(nullable NSString *)mitmSession
                                coreId:(nullable NSString *)coreId
                              coreName:(nullable NSString *)coreName
                              gameName:(nullable NSString *)gameName
                            contentCRC:(uint32_t)contentCRC
                           hasPassword:(BOOL)hasPassword;
+ (nullable NSDictionary<NSString *, id> *)decodeInviteCode:(NSString *)code;

/// Fetches active rooms from RetroArch's public lobby (`http://lobby.libretro.com/list/`).
+ (void)fetchPublicRoomsFromBaseURL:(nullable NSString *)baseURL
                         completion:(void (^)(NSArray<LibretroNetplayRoom *> *rooms, NSError *_Nullable error))completion;

/// Scans the local Wi-Fi/LAN via UDP port 55435 (`RANQ` -> `RANS`).
+ (void)discoverLanRoomsWithTimeout:(NSTimeInterval)timeoutSeconds
                         completion:(void (^)(NSArray<LibretroNetplayRoom *> *rooms))completion;

@end

NS_ASSUME_NONNULL_END
