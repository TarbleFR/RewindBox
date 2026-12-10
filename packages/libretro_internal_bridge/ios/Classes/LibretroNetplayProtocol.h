// RetroArch-compatible Netplay wire protocol (v5-v8), MITM relay framing,
// LAN UDP discovery packets, ROM CRC32 helper and zlib state codec.
// Pure portable C (macOS + iOS arm64, zero UIKit dependency).
#ifndef LIBRETRO_NETPLAY_PROTOCOL_H
#define LIBRETRO_NETPLAY_PROTOCOL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Protocol version bounds (RetroArch network/netplay/netplay_protocol.h).
// Negotiating up to v6 guarantees raw retro_serialize savestate wire
// compatibility with official RetroArch v5-v8 peers (v7+ wraps savestates in
// an RSTA container) while supporting v6 room settings, chat, ping and MITM.
#define LIBRETRO_NETPLAY_PROTOCOL_LOW 5u
#define LIBRETRO_NETPLAY_PROTOCOL_HIGH 6u
#define LIBRETRO_NETPLAY_DEFAULT_PORT 55435u

// Wire magics (network byte order on the wire).
#define LIBRETRO_NETPLAY_MAGIC 0x52414E50u           // "RANP"
#define LIBRETRO_NETPLAY_FULL_MAGIC 0x46554C4Cu      // "FULL"
#define LIBRETRO_NETPLAY_POKE_MAGIC 0x504F4B45u      // "POKE"
#define LIBRETRO_NETPLAY_BANNED_MAGIC 0x44454E59u    // "DENY"

// LAN UDP discovery magics (port 55435).
#define LIBRETRO_NETPLAY_DISCOVERY_QUERY 0x52414E51u     // "RANQ"
#define LIBRETRO_NETPLAY_DISCOVERY_RESPONSE 0x52414E53u  // "RANS"

// MITM relay tunnel magics.
#define LIBRETRO_NETPLAY_MITM_SESSION 0x52415453u  // "RATS"
#define LIBRETRO_NETPLAY_MITM_LINK 0x5241544Cu     // "RATL"
#define LIBRETRO_NETPLAY_MITM_ADDR 0x52415441u     // "RATA"
#define LIBRETRO_NETPLAY_MITM_PING 0x52415450u     // "RATP"

// String and array dimensions matching RetroArch netplay_defines.h.
#define LIBRETRO_NETPLAY_NICK_LEN 32u
#define LIBRETRO_NETPLAY_HOST_STR_LEN 32u
#define LIBRETRO_NETPLAY_HOST_LONGSTR_LEN 256u
#define LIBRETRO_NETPLAY_PASS_LEN 128u
#define LIBRETRO_NETPLAY_PASS_HASH_LEN 64u
#define LIBRETRO_NETPLAY_CHAT_MAX_SIZE 96u
#define LIBRETRO_NETPLAY_MAX_DEVICES 16u
#define LIBRETRO_NETPLAY_MAX_CLIENTS 32u
#define LIBRETRO_NETPLAY_MITM_UNIQUE_LEN 12u
#define LIBRETRO_NETPLAY_MITM_ID_BYTES 16u

// Compression flags.
#define LIBRETRO_NETPLAY_COMPRESSION_NONE 0u
#define LIBRETRO_NETPLAY_COMPRESSION_ZLIB (1u << 0)

// Device flag (protocol 8): joypad port sent as analog (3 words) while the core
// still sees RETRO_DEVICE_JOYPAD.
#define LIBRETRO_NETPLAY_DEVICE_ANALOG_JOYPAD_FLAG (1u << 30)

// RetroArch command identifiers (network/netplay/netplay_private.h).
typedef enum {
  LibretroNetplayCmdAck = 0x0000,
  LibretroNetplayCmdNak = 0x0001,
  LibretroNetplayCmdDisconnect = 0x0002,
  LibretroNetplayCmdInput = 0x0003,
  LibretroNetplayCmdNoInput = 0x0004,
  LibretroNetplayCmdNick = 0x0020,
  LibretroNetplayCmdPassword = 0x0021,
  LibretroNetplayCmdInfo = 0x0022,
  LibretroNetplayCmdSync = 0x0023,
  LibretroNetplayCmdSpectate = 0x0024,
  LibretroNetplayCmdPlay = 0x0025,
  LibretroNetplayCmdMode = 0x0026,
  LibretroNetplayCmdModeRefused = 0x0027,
  LibretroNetplayCmdCrc = 0x0040,
  LibretroNetplayCmdRequestSavestate = 0x0041,
  LibretroNetplayCmdLoadSavestate = 0x0042,
  LibretroNetplayCmdPause = 0x0043,
  LibretroNetplayCmdResume = 0x0044,
  LibretroNetplayCmdStall = 0x0045,
  LibretroNetplayCmdReset = 0x0046,
  LibretroNetplayCmdCheats = 0x0047,
  LibretroNetplayCmdNetpacket = 0x0048,
  LibretroNetplayCmdCfg = 0x0061,
  LibretroNetplayCmdCfgAck = 0x0062,
  LibretroNetplayCmdPlayerChat = 0x1000,
  LibretroNetplayCmdPingRequest = 0x1100,
  LibretroNetplayCmdPingResponse = 0x1101,
  LibretroNetplayCmdSettingAllowPausing = 0x2000,
  LibretroNetplayCmdSettingInputLatencyFrames = 0x2001,
} LibretroNetplayCommand;

// Bit flags used inside CMD_SYNC / CMD_PLAY / CMD_MODE.
#define LIBRETRO_NETPLAY_SYNC_BIT_PAUSED (1u << 31)
#define LIBRETRO_NETPLAY_PLAY_BIT_SLAVE (1u << 31)
#define LIBRETRO_NETPLAY_MODE_BIT_YOU (1u << 31)
#define LIBRETRO_NETPLAY_MODE_BIT_PLAYING (1u << 30)
#define LIBRETRO_NETPLAY_MODE_BIT_SLAVE (1u << 29)

// Refusal reasons for CMD_MODE_REFUSED.
typedef enum {
  LibretroNetplayModeRefusedOther = 0,
  LibretroNetplayModeRefusedUnprivileged = 1,
  LibretroNetplayModeRefusedNoSlots = 2,
  LibretroNetplayModeRefusedTooFast = 3,
  LibretroNetplayModeRefusedNotAvailable = 4,
} LibretroNetplayModeRefusedReason;

// Decoded 24-byte initial handshake header.
typedef struct {
  uint32_t magic;
  uint32_t platformMagic;
  uint32_t compressionSupported;
  uint32_t saltOrMaxProtocol;
  uint32_t protocolVersion;
  uint32_t implMagic;
} LibretroNetplayHandshakeHeader;

// Decoded CMD_INFO payload (68 bytes).
typedef struct {
  uint32_t contentCRC;
  char coreName[LIBRETRO_NETPLAY_NICK_LEN];
  char coreVersion[LIBRETRO_NETPLAY_NICK_LEN];
} LibretroNetplayInfoPayload;

// Decoded CMD_SYNC fixed section (before optional trailing SRAM bytes).
typedef struct {
  uint32_t frame;
  uint32_t clientNum;  // bit 31 = paused, low 16 bits = client number
  uint32_t devices[LIBRETRO_NETPLAY_MAX_DEVICES];
  uint8_t shareModes[LIBRETRO_NETPLAY_MAX_DEVICES];
  uint32_t deviceClients[LIBRETRO_NETPLAY_MAX_DEVICES];
  char nick[LIBRETRO_NETPLAY_NICK_LEN];
} LibretroNetplaySyncHeader;

// Decoded CMD_MODE payload (60 bytes).
typedef struct {
  uint32_t frame;
  uint32_t mode;  // bits 31..29 = YOU/PLAYING/SLAVE, low 16 bits = clientNum
  uint32_t devices;
  uint8_t shareModes[LIBRETRO_NETPLAY_MAX_DEVICES];
  char nick[LIBRETRO_NETPLAY_NICK_LEN];
} LibretroNetplayModePayload;

// 16-byte MITM relay session/link identifier.
typedef struct {
  uint32_t magic;
  uint8_t unique[LIBRETRO_NETPLAY_MITM_UNIQUE_LEN];
} LibretroNetplayMitmId;

// LAN UDP discovery advertisement packet (matches RetroArch struct ad_packet).
typedef struct {
  uint32_t header;
  int32_t contentCRC;
  int32_t port;
  uint32_t hasPassword;
  char nick[LIBRETRO_NETPLAY_NICK_LEN];
  char frontend[LIBRETRO_NETPLAY_HOST_STR_LEN];
  char core[LIBRETRO_NETPLAY_HOST_STR_LEN];
  char coreVersion[LIBRETRO_NETPLAY_HOST_STR_LEN];
  char retroarchVersion[LIBRETRO_NETPLAY_HOST_STR_LEN];
  char content[LIBRETRO_NETPLAY_HOST_LONGSTR_LEN];
  char subsystemName[LIBRETRO_NETPLAY_HOST_LONGSTR_LEN];
} LibretroNetplayAdPacket;

// Big-endian helpers.
uint32_t LibretroNetplayReadBE32(const uint8_t *src);
void LibretroNetplayWriteBE32(uint8_t *dst, uint32_t value);

// Platform and implementation magics (compatible with RetroArch 1.22.x).
uint32_t LibretroNetplayPlatformMagic(void);
uint32_t LibretroNetplayImplMagic(const char *retroarchVersion, uint32_t protocolVersion);
uint32_t LibretroNetplaySelectProtocol(uint32_t peerProtocol, uint32_t peerMaxProtocol);

// 24-byte initial handshake header encode/decode.
void LibretroNetplayEncodeHandshake(uint8_t out24[24], const LibretroNetplayHandshakeHeader *header);
void LibretroNetplayDecodeHandshake(const uint8_t in24[24], LibretroNetplayHandshakeHeader *header);

// Salted SHA-256 password hash matching RetroArch handshake_password().
// outHex65 receives 64 lowercase hex ASCII characters plus NUL terminator.
void LibretroNetplayHashPassword(uint32_t salt, const char *password, char outHex65[65]);
bool LibretroNetplayConstantTimeEqual(const void *a, const void *b, size_t len);

// Command header (8 bytes: big-endian command ID + big-endian payload length).
void LibretroNetplayEncodeCommandHeader(uint8_t out8[8], uint32_t command, uint32_t payloadSize);
void LibretroNetplayDecodeCommandHeader(const uint8_t in8[8], uint32_t *command, uint32_t *payloadSize);

// CMD_INFO (68-byte payload).
#define LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES (4u + LIBRETRO_NETPLAY_NICK_LEN + LIBRETRO_NETPLAY_NICK_LEN)
void LibretroNetplayEncodeInfo(uint8_t out68[LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES],
                               const LibretroNetplayInfoPayload *info);
bool LibretroNetplayDecodeInfo(const uint8_t *buf, size_t len, LibretroNetplayInfoPayload *info);

// CMD_SYNC fixed header (184 bytes before trailing SRAM).
#define LIBRETRO_NETPLAY_SYNC_HEADER_BYTES                                                   \
  (8u + LIBRETRO_NETPLAY_MAX_DEVICES * 4u + LIBRETRO_NETPLAY_MAX_DEVICES +                   \
   LIBRETRO_NETPLAY_MAX_DEVICES * 4u + LIBRETRO_NETPLAY_NICK_LEN)
void LibretroNetplayEncodeSyncHeader(uint8_t out[LIBRETRO_NETPLAY_SYNC_HEADER_BYTES],
                                     const LibretroNetplaySyncHeader *sync);
bool LibretroNetplayDecodeSyncHeader(const uint8_t *buf, size_t len, LibretroNetplaySyncHeader *sync);

// CMD_MODE payload (60 bytes).
#define LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES (12u + LIBRETRO_NETPLAY_MAX_DEVICES + LIBRETRO_NETPLAY_NICK_LEN)
void LibretroNetplayEncodeMode(uint8_t out60[LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES],
                               const LibretroNetplayModePayload *mode);
bool LibretroNetplayDecodeMode(const uint8_t *buf, size_t len, LibretroNetplayModePayload *mode);

// Expected 32-bit input words for a device bitmask given `configDevices[16]`.
uint32_t LibretroNetplayExpectedInputWords(const uint32_t configDevices[LIBRETRO_NETPLAY_MAX_DEVICES],
                                           uint32_t deviceMask);

// Analog stick packing matching RetroArch netplay_frontend.c L9123:
// low 16 bits = X, high 16 bits = Y (both cast via uint16_t).
uint32_t LibretroNetplayPackAnalog(int16_t x, int16_t y);
void LibretroNetplayUnpackAnalog(uint32_t word, int16_t *outX, int16_t *outY);

// MITM 16-byte ID wire codec and Base64 session token helper (12 bytes <-> 16 ASCII chars).
void LibretroNetplayEncodeMitmId(uint8_t out16[LIBRETRO_NETPLAY_MITM_ID_BYTES], const LibretroNetplayMitmId *mitm);
void LibretroNetplayDecodeMitmId(const uint8_t in16[LIBRETRO_NETPLAY_MITM_ID_BYTES], LibretroNetplayMitmId *mitm);
size_t LibretroNetplayBase64Encode12(const uint8_t in12[12], char out17[17]);
bool LibretroNetplayBase64Decode12(const char *b64, uint8_t out12[12]);

// LAN UDP discovery ad_packet wire codec (688 bytes).
#define LIBRETRO_NETPLAY_AD_PACKET_BYTES                                                    \
  (16u + LIBRETRO_NETPLAY_NICK_LEN + 4u * LIBRETRO_NETPLAY_HOST_STR_LEN +                   \
   2u * LIBRETRO_NETPLAY_HOST_LONGSTR_LEN)
void LibretroNetplayEncodeAdPacket(uint8_t out[LIBRETRO_NETPLAY_AD_PACKET_BYTES],
                                   const LibretroNetplayAdPacket *packet);
bool LibretroNetplayDecodeAdPacket(const uint8_t *buf, size_t len, LibretroNetplayAdPacket *packet);

// Zlib savestate compression/decompression (bounded to protect against malformed frames).
// Caller frees `*outData` with free().
bool LibretroNetplayZlibCompress(const uint8_t *input, size_t inputLen,
                                 uint8_t **outData, size_t *outLen);
bool LibretroNetplayZlibDecompress(const uint8_t *input, size_t inputLen,
                                   size_t expectedSize,
                                   uint8_t **outData, size_t *outLen);

// Streaming CRC32 of a local file (returns 0 on error or if file exceeds maxBytes).
uint32_t LibretroNetplayComputeFileCRC32(const char *path, size_t maxBytes);

#ifdef __cplusplus
}
#endif

#endif  // LIBRETRO_NETPLAY_PROTOCOL_H
