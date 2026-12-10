// Behavioural & loopback integration test of LibretroNetplayProtocol and
// LibretroNetplayEngine (portable macOS + iOS, zero UIKit dependency).
#import <Foundation/Foundation.h>

#import "LibretroNetplayEngine.h"
#import "LibretroNetplayProtocol.h"
#import "libretro.h"

#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int failures = 0;

static void Report(BOOL passed, NSString *message, int line) {
  if (passed) {
    printf("PASS %s\n", message.UTF8String);
  } else {
    printf("FAIL %s (%s:%d)\n", message.UTF8String, __FILE__, line);
    failures++;
  }
}

#define CHECK(condition, ...) Report((condition) ? YES : NO, [NSString stringWithFormat:__VA_ARGS__], __LINE__)

@interface MockNetplayCoreAdapter : NSObject <LibretroNetplayCoreAdapter>
@property(nonatomic, assign) uint32_t simCounter;
@property(nonatomic, strong) NSMutableData *sram;
@property(nonatomic, assign) NSInteger replayFrames;
@property(nonatomic, assign) NSInteger resets;
@property(nonatomic, copy) NSString *coreName;
@property(nonatomic, copy) NSString *coreVersion;
@end

@implementation MockNetplayCoreAdapter
- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _sram = [NSMutableData dataWithLength:32];
    _coreName = @"Snes9x";
    _coreVersion = @"1.62.3";
  }
  return self;
}

- (nullable NSData *)netplaySerializeState {
  uint8_t buf[64];
  memset(buf, 0x5A, sizeof(buf));
  LibretroNetplayWriteBE32(buf, _simCounter);
  return [NSData dataWithBytes:buf length:sizeof(buf)];
}

- (BOOL)netplayUnserializeState:(NSData *)state {
  if (state.length < 4) return NO;
  _simCounter = LibretroNetplayReadBE32((const uint8_t *)state.bytes);
  return YES;
}

- (nullable NSData *)netplayReadSaveRAM {
  return [_sram copy];
}

- (void)netplayWriteSaveRAM:(NSData *)sram {
  if (sram.length > 0) _sram = [sram mutableCopy];
}

- (void)netplayRunReplayFrame {
  _simCounter++;
  _replayFrames++;
}

- (void)netplayResetContent {
  _simCounter = 0;
  _resets++;
}

- (NSString *)netplayCoreName {
  return _coreName;
}

- (NSString *)netplayCoreVersion {
  return _coreVersion;
}
@end

static void TestWireCodecs(void) {
  // 1. Handshake header & protocol negotiation (v5-v6 raw savestate compat).
  LibretroNetplayHandshakeHeader hdr = {
      .magic = LIBRETRO_NETPLAY_MAGIC,
      .platformMagic = LibretroNetplayPlatformMagic(),
      .compressionSupported = LIBRETRO_NETPLAY_COMPRESSION_ZLIB,
      .saltOrMaxProtocol = 8u,
      .protocolVersion = 5u,
      .implMagic = LibretroNetplayImplMagic("1.22.2", LIBRETRO_NETPLAY_PROTOCOL_HIGH),
  };
  uint8_t wire24[24];
  LibretroNetplayEncodeHandshake(wire24, &hdr);
  CHECK(memcmp(wire24, "RANP", 4) == 0, @"handshake begins with RANP magic");
  LibretroNetplayHandshakeHeader decoded;
  LibretroNetplayDecodeHandshake(wire24, &decoded);
  CHECK(decoded.magic == hdr.magic && decoded.platformMagic == hdr.platformMagic &&
            decoded.compressionSupported == hdr.compressionSupported &&
            decoded.saltOrMaxProtocol == hdr.saltOrMaxProtocol &&
            decoded.protocolVersion == hdr.protocolVersion && decoded.implMagic == hdr.implMagic,
        @"handshake 24-byte encode/decode round-trip");
  CHECK(LibretroNetplaySelectProtocol(5u, 8u) == 6u, @"negotiates v6 with v5-v8 peer");
  CHECK(LibretroNetplaySelectProtocol(5u, 5u) == 5u, @"negotiates v5 with v5-only peer");
  CHECK(LibretroNetplaySelectProtocol(4u, 4u) == 0u, @"rejects unsupported v4 peer");

  // 2. Salted SHA-256 password hash + constant-time comparison.
  char hashA[65], hashB[65], hashC[65];
  LibretroNetplayHashPassword(0x0123ABCDu, "rewindbox", hashA);
  LibretroNetplayHashPassword(0x0123ABCDu, "rewindbox", hashB);
  LibretroNetplayHashPassword(0x0123ABCDu, "wrongpass", hashC);
  CHECK(strlen(hashA) == 64, @"salted SHA-256 hex is 64 characters");
  CHECK(LibretroNetplayConstantTimeEqual(hashA, hashB, 64), @"constant-time equal matches identical hash");
  CHECK(!LibretroNetplayConstantTimeEqual(hashA, hashC, 64), @"constant-time equal rejects different password");

  // 3. CMD_INFO, CMD_SYNC, CMD_MODE, analog packing & expected word counts.
  LibretroNetplayInfoPayload info = {.contentCRC = 0xDEADBEEFu};
  strlcpy(info.coreName, "FinalBurn Neo", sizeof(info.coreName));
  strlcpy(info.coreVersion, "v1.0.0.03", sizeof(info.coreVersion));
  uint8_t infoWire[LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES];
  LibretroNetplayEncodeInfo(infoWire, &info);
  LibretroNetplayInfoPayload infoDec;
  CHECK(LibretroNetplayDecodeInfo(infoWire, sizeof(infoWire), &infoDec) && infoDec.contentCRC == 0xDEADBEEFu &&
            strcmp(infoDec.coreName, "FinalBurn Neo") == 0 && strcmp(infoDec.coreVersion, "v1.0.0.03") == 0,
        @"CMD_INFO 68-byte encode/decode round-trip");

  LibretroNetplaySyncHeader sync;
  memset(&sync, 0, sizeof(sync));
  sync.frame = 42u;
  sync.clientNum = 2u;
  sync.devices[0] = RETRO_DEVICE_ANALOG;
  sync.devices[1] = RETRO_DEVICE_JOYPAD;
  sync.deviceClients[0] = 1u;
  strlcpy(sync.nick, "PlayerOne", sizeof(sync.nick));
  uint8_t syncWire[LIBRETRO_NETPLAY_SYNC_HEADER_BYTES];
  LibretroNetplayEncodeSyncHeader(syncWire, &sync);
  LibretroNetplaySyncHeader syncDec;
  CHECK(LibretroNetplayDecodeSyncHeader(syncWire, sizeof(syncWire), &syncDec) && syncDec.frame == 42u &&
            syncDec.clientNum == 2u && syncDec.devices[0] == RETRO_DEVICE_ANALOG &&
            syncDec.devices[1] == RETRO_DEVICE_JOYPAD && strcmp(syncDec.nick, "PlayerOne") == 0,
        @"CMD_SYNC 184-byte encode/decode round-trip");
  CHECK(LibretroNetplayExpectedInputWords(syncDec.devices, (1u << 0)) == 3u, @"ANALOG port expects 3 words");
  CHECK(LibretroNetplayExpectedInputWords(syncDec.devices, (1u << 1)) == 1u, @"JOYPAD port expects 1 word");
  CHECK(LibretroNetplayExpectedInputWords(syncDec.devices, (1u << 0) | (1u << 1)) == 4u,
        @"combined ANALOG+JOYPAD expects 4 words");

  int16_t ax = 0, ay = 0;
  uint32_t packed = LibretroNetplayPackAnalog(-32768, 32767);
  LibretroNetplayUnpackAnalog(packed, &ax, &ay);
  CHECK(ax == -32768 && ay == 32767, @"analog int16 pack/unpack preserves signed extremes");

  // 4. Zlib savestate compression round-trip.
  uint8_t rawState[2048];
  for (size_t i = 0; i < sizeof(rawState); i++) rawState[i] = (uint8_t)((i * 13u) ^ 0xA5u);
  uint8_t *comp = NULL;
  size_t compLen = 0;
  CHECK(LibretroNetplayZlibCompress(rawState, sizeof(rawState), &comp, &compLen) && comp != NULL && compLen > 0,
        @"zlib compresses savestate");
  uint8_t *decomp = NULL;
  size_t decompLen = 0;
  CHECK(LibretroNetplayZlibDecompress(comp, compLen, sizeof(rawState), &decomp, &decompLen) &&
            decompLen == sizeof(rawState) && memcmp(rawState, decomp, sizeof(rawState)) == 0,
        @"zlib decompresses savestate losslessly");
  free(comp);
  free(decomp);

  // 5. MITM 16-byte ID & 12-byte <-> 16-char Base64 session token.
  LibretroNetplayMitmId mitm;
  mitm.magic = LIBRETRO_NETPLAY_MITM_SESSION;
  for (size_t i = 0; i < LIBRETRO_NETPLAY_MITM_UNIQUE_LEN; i++) mitm.unique[i] = (uint8_t)(0x10u + i * 7u);
  uint8_t mitmWire[LIBRETRO_NETPLAY_MITM_ID_BYTES];
  LibretroNetplayEncodeMitmId(mitmWire, &mitm);
  CHECK(memcmp(mitmWire, "RATS", 4) == 0, @"MITM session ID starts with RATS");
  char b64[17];
  CHECK(LibretroNetplayBase64Encode12(mitm.unique, b64) == 16u, @"MITM base64 token is 16 chars");
  uint8_t b64Back[12];
  CHECK(LibretroNetplayBase64Decode12(b64, b64Back) && memcmp(b64Back, mitm.unique, 12) == 0,
        @"MITM base64 decode restores 12 unique bytes");

  // 6. LAN UDP 688-byte ad_packet codec.
  LibretroNetplayAdPacket ad;
  memset(&ad, 0, sizeof(ad));
  ad.header = LIBRETRO_NETPLAY_DISCOVERY_RESPONSE;
  ad.contentCRC = (int32_t)0x12345678u;
  ad.port = 55435;
  ad.hasPassword = 1u;
  strlcpy(ad.nick, "Alice", sizeof(ad.nick));
  strlcpy(ad.core, "Snes9x", sizeof(ad.core));
  strlcpy(ad.content, "Super Mario Kart", sizeof(ad.content));
  uint8_t adWire[LIBRETRO_NETPLAY_AD_PACKET_BYTES];
  LibretroNetplayEncodeAdPacket(adWire, &ad);
  LibretroNetplayAdPacket adDec;
  CHECK(LibretroNetplayDecodeAdPacket(adWire, sizeof(adWire), &adDec) &&
            adDec.header == LIBRETRO_NETPLAY_DISCOVERY_RESPONSE && adDec.port == 55435 &&
            strcmp(adDec.nick, "Alice") == 0 && strcmp(adDec.content, "Super Mario Kart") == 0,
        @"LAN UDP ad_packet 688-byte encode/decode round-trip");

  // 7. RBN1 invite code encode/decode.
  NSString *invite = [LibretroNetplayEngine encodeInviteCodeWithHost:@"europe-west1.relay.retroarch.com"
                                                                port:55435
                                                         mitmSession:@"ABCDEFGHIJKLMNOP"
                                                              coreId:@"snes9x"
                                                            coreName:@"Snes9x"
                                                            gameName:@"Super Mario Kart"
                                                          contentCRC:0xAABBCCDDu
                                                         hasPassword:YES];
  CHECK([invite hasPrefix:@"RBN1:"], @"invite code uses RBN1 prefix");
  NSDictionary *parsed = [LibretroNetplayEngine decodeInviteCode:invite];
  CHECK([parsed[@"h"] isEqualToString:@"europe-west1.relay.retroarch.com"] && [parsed[@"p"] integerValue] == 55435 &&
            [parsed[@"m"] isEqualToString:@"ABCDEFGHIJKLMNOP"] && [parsed[@"c"] isEqualToString:@"snes9x"] &&
            [parsed[@"pw"] boolValue],
        @"RBN1 invite code round-trips all fields");
}

static void TestLoopbackHostAndClient(void) {
  MockNetplayCoreAdapter *hostAdapter = [MockNetplayCoreAdapter new];
  hostAdapter.simCounter = 77u;
  uint8_t hostSramBytes[8] = {0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4};
  hostAdapter.sram = [NSMutableData dataWithBytes:hostSramBytes length:sizeof(hostSramBytes)];

  MockNetplayCoreAdapter *clientAdapter = [MockNetplayCoreAdapter new];
  clientAdapter.simCounter = 0u;

  LibretroNetplayEngine *host = [LibretroNetplayEngine new];
  host.coreAdapter = hostAdapter;

  LibretroNetplayConfig *hostCfg = [LibretroNetplayConfig new];
  hostCfg.role = LibretroNetplayRoleHost;
  hostCfg.nickname = @"HostPlayer";
  hostCfg.port = 0;  // OS-assigned ephemeral loopback port
  hostCfg.useRelay = NO;
  hostCfg.publicRoom = NO;
  hostCfg.password = @"secret42";
  hostCfg.maxPlayers = 2;
  hostCfg.inputLatencyFrames = 0;
  hostCfg.coreId = @"snes9x";
  hostCfg.coreName = @"Snes9x";
  hostCfg.coreVersion = @"1.62.3";
  hostCfg.gameName = @"Super Mario Kart";
  hostCfg.contentCRC = 0x11223344u;
  [host startWithConfig:hostCfg];

  // Wait for host listener socket to bind.
  LibretroNetplayStatus *hs = nil;
  for (int i = 0; i < 100; i++) {
    hs = [host statusSnapshot];
    if (hs.state == LibretroNetplayStateHosting && hs.port > 0) break;
    usleep(10000);
  }
  CHECK(hs != nil && hs.state == LibretroNetplayStateHosting && hs.port > 0,
        @"loopback host bound ephemeral TCP port %u", (unsigned)hs.port);
  if (hs == nil || hs.port == 0) {
    [host stop];
    return;
  }

  // First test wrong password rejection.
  MockNetplayCoreAdapter *badAdapter = [MockNetplayCoreAdapter new];
  LibretroNetplayEngine *badClient = [LibretroNetplayEngine new];
  badClient.coreAdapter = badAdapter;
  LibretroNetplayConfig *badCfg = [LibretroNetplayConfig new];
  badCfg.role = LibretroNetplayRoleClient;
  badCfg.nickname = @"Intruder";
  badCfg.hostAddress = @"127.0.0.1";
  badCfg.port = hs.port;
  badCfg.useRelay = NO;
  badCfg.password = @"wrong";
  [badClient startWithConfig:badCfg];

  LibretroInputSnapshot zeroSnap;
  memset(&zeroSnap, 0, sizeof(zeroSnap));
  BOOL rejected = NO;
  for (int i = 0; i < 80; i++) {
    [host preFrameWithLocalInput:&zeroSnap];
    [host postFrame];
    [badClient preFrameWithLocalInput:&zeroSnap];
    [badClient postFrame];
    if ([badClient statusSnapshot].state == LibretroNetplayStateError) {
      rejected = YES;
      break;
    }
    usleep(5000);
  }
  CHECK(rejected, @"host rejects client with invalid salted password");
  [badClient stop];

  // Now connect a valid client and verify handshake, SRAM, savestate, multi-port input & chat.
  LibretroNetplayEngine *client = [LibretroNetplayEngine new];
  client.coreAdapter = clientAdapter;
  LibretroNetplayConfig *clientCfg = [LibretroNetplayConfig new];
  clientCfg.role = LibretroNetplayRoleClient;
  clientCfg.nickname = @"GuestP2";
  clientCfg.hostAddress = @"127.0.0.1";
  clientCfg.port = hs.port;
  clientCfg.useRelay = NO;
  clientCfg.password = @"secret42";
  clientCfg.inputLatencyFrames = 0;
  clientCfg.coreId = @"snes9x";
  clientCfg.coreName = @"Snes9x";
  clientCfg.coreVersion = @"1.62.3";
  clientCfg.gameName = @"Super Mario Kart";
  clientCfg.contentCRC = 0x11223344u;
  [client startWithConfig:clientCfg];

  LibretroInputSnapshot hostLocal, clientLocal;
  memset(&hostLocal, 0, sizeof(hostLocal));
  memset(&clientLocal, 0, sizeof(clientLocal));
  hostLocal.buttons[0] = 0x0101u;    // P1 presses B + A
  clientLocal.buttons[0] = 0x0202u;  // P2 presses Y + X

  BOOL hostSawP2 = NO;
  BOOL clientSawP1 = NO;
  BOOL chatSent = NO;

  for (int step = 0; step < 150; step++) {
    if ([host preFrameWithLocalInput:&hostLocal]) {
      LibretroInputSnapshot applied;
      [host fillInputSnapshot:&applied];
      if (applied.buttons[0] == 0x0101u && applied.buttons[1] == 0x0202u) hostSawP2 = YES;
      hostAdapter.simCounter++;
      [host postFrame];
    }
    if ([client preFrameWithLocalInput:&clientLocal]) {
      LibretroInputSnapshot applied;
      [client fillInputSnapshot:&applied];
      if (applied.buttons[0] == 0x0101u && applied.buttons[1] == 0x0202u) clientSawP1 = YES;
      clientAdapter.simCounter++;
      [client postFrame];
    }
    if (!chatSent && [client statusSnapshot].state == LibretroNetplayStateConnected) {
      [client sendChatMessage:@"Ready P2!"];
      chatSent = YES;
    }
    if (hostSawP2 && clientSawP1 && [host statusSnapshot].chat.count > 0 && [client statusSnapshot].chat.count > 0) {
      break;
    }
    usleep(5000);
  }

  LibretroNetplayStatus *hostFinal = [host statusSnapshot];
  LibretroNetplayStatus *clientFinal = [client statusSnapshot];
  CHECK(clientFinal.state == LibretroNetplayStateConnected, @"client completed RANP handshake and connected");
  CHECK(clientAdapter.sram.length == sizeof(hostSramBytes) &&
            memcmp(clientAdapter.sram.bytes, hostSramBytes, sizeof(hostSramBytes)) == 0,
        @"client received host SaveRAM in CMD_SYNC");
  CHECK(clientAdapter.simCounter >= 77u, @"client synced initial compressed savestate from host");
  CHECK(hostSawP2, @"host received P2 inputs on port 1 alongside P1 on port 0");
  CHECK(clientSawP1, @"client received P1 inputs on port 0 alongside P2 on port 1");
  CHECK(hostFinal.peers.count == 2 && hostFinal.chat.count == 1 && clientFinal.chat.count == 1 &&
            [clientFinal.chat.firstObject.message isEqualToString:@"Ready P2!"],
        @"host and client exchanged room chat and tracked 2 peers");

  [client stop];
  [host stop];
}

int main(int argc, const char *argv[]) {
  (void)argc;
  (void)argv;
  @autoreleasepool {
    TestWireCodecs();
    TestLoopbackHostAndClient();
  }
  printf("%s: %d failure(s)\n", failures == 0 ? "netplay_protocol_test passed" : "netplay_protocol_test FAILED",
         failures);
  return failures == 0 ? 0 : 1;
}
