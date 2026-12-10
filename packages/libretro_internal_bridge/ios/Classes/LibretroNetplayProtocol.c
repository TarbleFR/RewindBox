#include "LibretroNetplayProtocol.h"

#include <CommonCrypto/CommonDigest.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#include "libretro.h"

static const size_t kMaxSavestateBytes = 64u * 1024u * 1024u;  // 64 MiB hard cap

uint32_t LibretroNetplayReadBE32(const uint8_t *src) {
  return ((uint32_t)src[0] << 24) | ((uint32_t)src[1] << 16) |
         ((uint32_t)src[2] << 8) | (uint32_t)src[3];
}

void LibretroNetplayWriteBE32(uint8_t *dst, uint32_t value) {
  dst[0] = (uint8_t)((value >> 24) & 0xFFu);
  dst[1] = (uint8_t)((value >> 16) & 0xFFu);
  dst[2] = (uint8_t)((value >> 8) & 0xFFu);
  dst[3] = (uint8_t)(value & 0xFFu);
}

static void CopyFixedString(char *dst, size_t dstSize, const char *src) {
  memset(dst, 0, dstSize);
  if (src == NULL || dstSize == 0) return;
  size_t len = strlen(src);
  if (len >= dstSize) len = dstSize - 1u;
  memcpy(dst, src, len);
  dst[len] = '\0';
}

uint32_t LibretroNetplayPlatformMagic(void) {
  uint32_t bigEndian = 0u;
#if defined(__BYTE_ORDER__) && defined(__ORDER_BIG_ENDIAN__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
  bigEndian = 1u;
#endif
  return (bigEndian << 30) | ((uint32_t)sizeof(size_t) << 15) | (uint32_t)sizeof(long);
}

uint32_t LibretroNetplayImplMagic(const char *retroarchVersion, uint32_t protocolVersion) {
  uint32_t res = 0u;
  const char *ver = (retroarchVersion != NULL) ? retroarchVersion : "1.22.2";
  size_t i = 0;
  for (; ver[i] != '\0'; i++) {
    res ^= ((uint32_t)(uint8_t)ver[i]) << (i & 0xFu);
  }
  res ^= protocolVersion << (i & 0xFu);
  return res;
}

uint32_t LibretroNetplaySelectProtocol(uint32_t peerProtocol, uint32_t peerMaxProtocol) {
  uint32_t best = peerProtocol;
  if (peerMaxProtocol > best) best = peerMaxProtocol;
  if (best > LIBRETRO_NETPLAY_PROTOCOL_HIGH) best = LIBRETRO_NETPLAY_PROTOCOL_HIGH;
  if (best < LIBRETRO_NETPLAY_PROTOCOL_LOW) return 0u;
  return best;
}

void LibretroNetplayEncodeHandshake(uint8_t out24[24], const LibretroNetplayHandshakeHeader *header) {
  LibretroNetplayWriteBE32(out24 + 0, header->magic);
  LibretroNetplayWriteBE32(out24 + 4, header->platformMagic);
  LibretroNetplayWriteBE32(out24 + 8, header->compressionSupported);
  LibretroNetplayWriteBE32(out24 + 12, header->saltOrMaxProtocol);
  LibretroNetplayWriteBE32(out24 + 16, header->protocolVersion);
  LibretroNetplayWriteBE32(out24 + 20, header->implMagic);
}

void LibretroNetplayDecodeHandshake(const uint8_t in24[24], LibretroNetplayHandshakeHeader *header) {
  header->magic = LibretroNetplayReadBE32(in24 + 0);
  header->platformMagic = LibretroNetplayReadBE32(in24 + 4);
  header->compressionSupported = LibretroNetplayReadBE32(in24 + 8);
  header->saltOrMaxProtocol = LibretroNetplayReadBE32(in24 + 12);
  header->protocolVersion = LibretroNetplayReadBE32(in24 + 16);
  header->implMagic = LibretroNetplayReadBE32(in24 + 20);
}

void LibretroNetplayHashPassword(uint32_t salt, const char *password, char outHex65[65]) {
  static const char kHex[] = "0123456789abcdef";
  char combined[8u + LIBRETRO_NETPLAY_PASS_LEN + 1u];
  memset(combined, 0, sizeof(combined));
  int prefixLen = snprintf(combined, sizeof(combined), "%08lX", (unsigned long)salt);
  size_t totalLen = (prefixLen > 0) ? (size_t)prefixLen : 0u;
  if (password != NULL && password[0] != '\0' && totalLen < sizeof(combined) - 1u) {
    size_t avail = sizeof(combined) - 1u - totalLen;
    size_t passLen = strlen(password);
    if (passLen > avail) passLen = avail;
    memcpy(combined + totalLen, password, passLen);
    totalLen += passLen;
  }
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(combined, (CC_LONG)totalLen, digest);
  for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
    outHex65[i * 2u] = kHex[(digest[i] >> 4) & 0xFu];
    outHex65[i * 2u + 1u] = kHex[digest[i] & 0xFu];
  }
  outHex65[64] = '\0';
}

bool LibretroNetplayConstantTimeEqual(const void *a, const void *b, size_t len) {
  const uint8_t *pa = (const uint8_t *)a;
  const uint8_t *pb = (const uint8_t *)b;
  uint8_t diff = 0u;
  for (size_t i = 0; i < len; i++) {
    diff |= (uint8_t)(pa[i] ^ pb[i]);
  }
  return diff == 0u;
}

void LibretroNetplayEncodeCommandHeader(uint8_t out8[8], uint32_t command, uint32_t payloadSize) {
  LibretroNetplayWriteBE32(out8 + 0, command);
  LibretroNetplayWriteBE32(out8 + 4, payloadSize);
}

void LibretroNetplayDecodeCommandHeader(const uint8_t in8[8], uint32_t *command, uint32_t *payloadSize) {
  if (command != NULL) *command = LibretroNetplayReadBE32(in8 + 0);
  if (payloadSize != NULL) *payloadSize = LibretroNetplayReadBE32(in8 + 4);
}

void LibretroNetplayEncodeInfo(uint8_t out68[LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES],
                               const LibretroNetplayInfoPayload *info) {
  memset(out68, 0, LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES);
  LibretroNetplayWriteBE32(out68, info->contentCRC);
  CopyFixedString((char *)(out68 + 4), LIBRETRO_NETPLAY_NICK_LEN, info->coreName);
  CopyFixedString((char *)(out68 + 4 + LIBRETRO_NETPLAY_NICK_LEN), LIBRETRO_NETPLAY_NICK_LEN, info->coreVersion);
}

bool LibretroNetplayDecodeInfo(const uint8_t *buf, size_t len, LibretroNetplayInfoPayload *info) {
  if (buf == NULL || info == NULL || len != LIBRETRO_NETPLAY_INFO_PAYLOAD_BYTES) return false;
  memset(info, 0, sizeof(*info));
  info->contentCRC = LibretroNetplayReadBE32(buf);
  memcpy(info->coreName, buf + 4, LIBRETRO_NETPLAY_NICK_LEN - 1u);
  info->coreName[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
  memcpy(info->coreVersion, buf + 4 + LIBRETRO_NETPLAY_NICK_LEN, LIBRETRO_NETPLAY_NICK_LEN - 1u);
  info->coreVersion[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
  return true;
}

void LibretroNetplayEncodeSyncHeader(uint8_t out[LIBRETRO_NETPLAY_SYNC_HEADER_BYTES],
                                     const LibretroNetplaySyncHeader *sync) {
  size_t off = 0;
  memset(out, 0, LIBRETRO_NETPLAY_SYNC_HEADER_BYTES);
  LibretroNetplayWriteBE32(out + off, sync->frame);
  off += 4u;
  LibretroNetplayWriteBE32(out + off, sync->clientNum);
  off += 4u;
  for (size_t i = 0; i < LIBRETRO_NETPLAY_MAX_DEVICES; i++) {
    LibretroNetplayWriteBE32(out + off, sync->devices[i]);
    off += 4u;
  }
  memcpy(out + off, sync->shareModes, LIBRETRO_NETPLAY_MAX_DEVICES);
  off += LIBRETRO_NETPLAY_MAX_DEVICES;
  for (size_t i = 0; i < LIBRETRO_NETPLAY_MAX_DEVICES; i++) {
    LibretroNetplayWriteBE32(out + off, sync->deviceClients[i]);
    off += 4u;
  }
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_NICK_LEN, sync->nick);
}

bool LibretroNetplayDecodeSyncHeader(const uint8_t *buf, size_t len, LibretroNetplaySyncHeader *sync) {
  if (buf == NULL || sync == NULL || len < LIBRETRO_NETPLAY_SYNC_HEADER_BYTES) return false;
  memset(sync, 0, sizeof(*sync));
  size_t off = 0;
  sync->frame = LibretroNetplayReadBE32(buf + off);
  off += 4u;
  sync->clientNum = LibretroNetplayReadBE32(buf + off);
  off += 4u;
  for (size_t i = 0; i < LIBRETRO_NETPLAY_MAX_DEVICES; i++) {
    sync->devices[i] = LibretroNetplayReadBE32(buf + off);
    off += 4u;
  }
  memcpy(sync->shareModes, buf + off, LIBRETRO_NETPLAY_MAX_DEVICES);
  off += LIBRETRO_NETPLAY_MAX_DEVICES;
  for (size_t i = 0; i < LIBRETRO_NETPLAY_MAX_DEVICES; i++) {
    sync->deviceClients[i] = LibretroNetplayReadBE32(buf + off);
    off += 4u;
  }
  memcpy(sync->nick, buf + off, LIBRETRO_NETPLAY_NICK_LEN - 1u);
  sync->nick[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
  return true;
}

void LibretroNetplayEncodeMode(uint8_t out60[LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES],
                               const LibretroNetplayModePayload *mode) {
  memset(out60, 0, LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES);
  LibretroNetplayWriteBE32(out60 + 0, mode->frame);
  LibretroNetplayWriteBE32(out60 + 4, mode->mode);
  LibretroNetplayWriteBE32(out60 + 8, mode->devices);
  memcpy(out60 + 12, mode->shareModes, LIBRETRO_NETPLAY_MAX_DEVICES);
  CopyFixedString((char *)(out60 + 12 + LIBRETRO_NETPLAY_MAX_DEVICES), LIBRETRO_NETPLAY_NICK_LEN, mode->nick);
}

bool LibretroNetplayDecodeMode(const uint8_t *buf, size_t len, LibretroNetplayModePayload *mode) {
  if (buf == NULL || mode == NULL || len != LIBRETRO_NETPLAY_MODE_PAYLOAD_BYTES) return false;
  memset(mode, 0, sizeof(*mode));
  mode->frame = LibretroNetplayReadBE32(buf + 0);
  mode->mode = LibretroNetplayReadBE32(buf + 4);
  mode->devices = LibretroNetplayReadBE32(buf + 8);
  memcpy(mode->shareModes, buf + 12, LIBRETRO_NETPLAY_MAX_DEVICES);
  memcpy(mode->nick, buf + 12 + LIBRETRO_NETPLAY_MAX_DEVICES, LIBRETRO_NETPLAY_NICK_LEN - 1u);
  mode->nick[LIBRETRO_NETPLAY_NICK_LEN - 1u] = '\0';
  return true;
}

uint32_t LibretroNetplayExpectedInputWords(const uint32_t configDevices[LIBRETRO_NETPLAY_MAX_DEVICES],
                                           uint32_t deviceMask) {
  uint32_t words = 0u;
  for (uint32_t i = 0; i < LIBRETRO_NETPLAY_MAX_DEVICES; i++) {
    if ((deviceMask & (1u << i)) == 0u) continue;
    switch (configDevices[i] & RETRO_DEVICE_MASK) {
      case RETRO_DEVICE_JOYPAD:
        words += 1u;
        break;
      case RETRO_DEVICE_MOUSE:
      case RETRO_DEVICE_LIGHTGUN:
        words += 2u;
        break;
      case RETRO_DEVICE_ANALOG:
        words += 3u;
        break;
      case RETRO_DEVICE_KEYBOARD:
        words += 5u;
        break;
      default:
        break;
    }
  }
  return words;
}

uint32_t LibretroNetplayPackAnalog(int16_t x, int16_t y) {
  return (uint32_t)(uint16_t)x | ((uint32_t)(uint16_t)y << 16);
}

void LibretroNetplayUnpackAnalog(uint32_t word, int16_t *outX, int16_t *outY) {
  if (outX != NULL) *outX = (int16_t)(uint16_t)(word & 0xFFFFu);
  if (outY != NULL) *outY = (int16_t)(uint16_t)((word >> 16) & 0xFFFFu);
}

void LibretroNetplayEncodeMitmId(uint8_t out16[LIBRETRO_NETPLAY_MITM_ID_BYTES], const LibretroNetplayMitmId *mitm) {
  LibretroNetplayWriteBE32(out16, mitm->magic);
  memcpy(out16 + 4, mitm->unique, LIBRETRO_NETPLAY_MITM_UNIQUE_LEN);
}

void LibretroNetplayDecodeMitmId(const uint8_t in16[LIBRETRO_NETPLAY_MITM_ID_BYTES], LibretroNetplayMitmId *mitm) {
  mitm->magic = LibretroNetplayReadBE32(in16);
  memcpy(mitm->unique, in16 + 4, LIBRETRO_NETPLAY_MITM_UNIQUE_LEN);
}

size_t LibretroNetplayBase64Encode12(const uint8_t in12[12], char out17[17]) {
  static const char kB64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t outIdx = 0;
  for (size_t i = 0; i < 12; i += 3) {
    uint32_t triple = ((uint32_t)in12[i] << 16) | ((uint32_t)in12[i + 1] << 8) | (uint32_t)in12[i + 2];
    out17[outIdx++] = kB64[(triple >> 18) & 0x3Fu];
    out17[outIdx++] = kB64[(triple >> 12) & 0x3Fu];
    out17[outIdx++] = kB64[(triple >> 6) & 0x3Fu];
    out17[outIdx++] = kB64[triple & 0x3Fu];
  }
  out17[outIdx] = '\0';
  return outIdx;
}

static int Base64Value(unsigned char c) {
  if (c >= 'A' && c <= 'Z') return (int)(c - 'A');
  if (c >= 'a' && c <= 'z') return (int)(c - 'a') + 26;
  if (c >= '0' && c <= '9') return (int)(c - '0') + 52;
  if (c == '+' || c == '-') return 62;
  if (c == '/' || c == '_') return 63;
  return -1;
}

bool LibretroNetplayBase64Decode12(const char *b64, uint8_t out12[12]) {
  if (b64 == NULL || strlen(b64) != 16u) return false;
  size_t outIdx = 0;
  for (size_t i = 0; i < 16u; i += 4u) {
    int v0 = Base64Value((unsigned char)b64[i + 0]);
    int v1 = Base64Value((unsigned char)b64[i + 1]);
    int v2 = Base64Value((unsigned char)b64[i + 2]);
    int v3 = Base64Value((unsigned char)b64[i + 3]);
    if (v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0) return false;
    uint32_t triple = ((uint32_t)v0 << 18) | ((uint32_t)v1 << 12) | ((uint32_t)v2 << 6) | (uint32_t)v3;
    out12[outIdx++] = (uint8_t)((triple >> 16) & 0xFFu);
    out12[outIdx++] = (uint8_t)((triple >> 8) & 0xFFu);
    out12[outIdx++] = (uint8_t)(triple & 0xFFu);
  }
  return true;
}

void LibretroNetplayEncodeAdPacket(uint8_t out[LIBRETRO_NETPLAY_AD_PACKET_BYTES],
                                   const LibretroNetplayAdPacket *packet) {
  size_t off = 0;
  memset(out, 0, LIBRETRO_NETPLAY_AD_PACKET_BYTES);
  LibretroNetplayWriteBE32(out + off, packet->header);
  off += 4u;
  LibretroNetplayWriteBE32(out + off, (uint32_t)packet->contentCRC);
  off += 4u;
  LibretroNetplayWriteBE32(out + off, (uint32_t)packet->port);
  off += 4u;
  LibretroNetplayWriteBE32(out + off, packet->hasPassword);
  off += 4u;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_NICK_LEN, packet->nick);
  off += LIBRETRO_NETPLAY_NICK_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_STR_LEN, packet->frontend);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_STR_LEN, packet->core);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_STR_LEN, packet->coreVersion);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_STR_LEN, packet->retroarchVersion);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_LONGSTR_LEN, packet->content);
  off += LIBRETRO_NETPLAY_HOST_LONGSTR_LEN;
  CopyFixedString((char *)(out + off), LIBRETRO_NETPLAY_HOST_LONGSTR_LEN, packet->subsystemName);
}

bool LibretroNetplayDecodeAdPacket(const uint8_t *buf, size_t len, LibretroNetplayAdPacket *packet) {
  if (buf == NULL || packet == NULL || len != LIBRETRO_NETPLAY_AD_PACKET_BYTES) return false;
  memset(packet, 0, sizeof(*packet));
  size_t off = 0;
  packet->header = LibretroNetplayReadBE32(buf + off);
  off += 4u;
  packet->contentCRC = (int32_t)LibretroNetplayReadBE32(buf + off);
  off += 4u;
  packet->port = (int32_t)LibretroNetplayReadBE32(buf + off);
  off += 4u;
  packet->hasPassword = LibretroNetplayReadBE32(buf + off);
  off += 4u;
  memcpy(packet->nick, buf + off, LIBRETRO_NETPLAY_NICK_LEN - 1u);
  off += LIBRETRO_NETPLAY_NICK_LEN;
  memcpy(packet->frontend, buf + off, LIBRETRO_NETPLAY_HOST_STR_LEN - 1u);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  memcpy(packet->core, buf + off, LIBRETRO_NETPLAY_HOST_STR_LEN - 1u);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  memcpy(packet->coreVersion, buf + off, LIBRETRO_NETPLAY_HOST_STR_LEN - 1u);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  memcpy(packet->retroarchVersion, buf + off, LIBRETRO_NETPLAY_HOST_STR_LEN - 1u);
  off += LIBRETRO_NETPLAY_HOST_STR_LEN;
  memcpy(packet->content, buf + off, LIBRETRO_NETPLAY_HOST_LONGSTR_LEN - 1u);
  off += LIBRETRO_NETPLAY_HOST_LONGSTR_LEN;
  memcpy(packet->subsystemName, buf + off, LIBRETRO_NETPLAY_HOST_LONGSTR_LEN - 1u);
  return true;
}

bool LibretroNetplayZlibCompress(const uint8_t *input, size_t inputLen,
                                 uint8_t **outData, size_t *outLen) {
  if (outData == NULL || outLen == NULL) return false;
  *outData = NULL;
  *outLen = 0u;
  if (input == NULL || inputLen == 0u || inputLen > kMaxSavestateBytes) return false;
  uLongf destCap = compressBound((uLong)inputLen);
  uint8_t *dest = (uint8_t *)malloc((size_t)destCap);
  if (dest == NULL) return false;
  int rc = compress2(dest, &destCap, input, (uLong)inputLen, Z_BEST_SPEED);
  if (rc != Z_OK) {
    free(dest);
    return false;
  }
  *outData = dest;
  *outLen = (size_t)destCap;
  return true;
}

bool LibretroNetplayZlibDecompress(const uint8_t *input, size_t inputLen,
                                   size_t expectedSize,
                                   uint8_t **outData, size_t *outLen) {
  if (outData == NULL || outLen == NULL) return false;
  *outData = NULL;
  *outLen = 0u;
  if (input == NULL || inputLen == 0u || expectedSize == 0u || expectedSize > kMaxSavestateBytes) return false;
  uint8_t *dest = (uint8_t *)malloc(expectedSize);
  if (dest == NULL) return false;
  uLongf destLen = (uLongf)expectedSize;
  int rc = uncompress(dest, &destLen, input, (uLong)inputLen);
  if (rc != Z_OK) {
    free(dest);
    return false;
  }
  *outData = dest;
  *outLen = (size_t)destLen;
  return true;
}

uint32_t LibretroNetplayComputeFileCRC32(const char *path, size_t maxBytes) {
  if (path == NULL || path[0] == '\0') return 0u;
  FILE *fp = fopen(path, "rb");
  if (fp == NULL) return 0u;
  if (maxBytes > 0u) {
    if (fseek(fp, 0, SEEK_END) == 0) {
      long sz = ftell(fp);
      if (sz < 0 || (size_t)sz > maxBytes) {
        fclose(fp);
        return 0u;
      }
      rewind(fp);
    }
  }
  uint8_t buf[65536];
  uLong crc = crc32(0L, Z_NULL, 0);
  size_t readBytes = 0;
  while ((readBytes = fread(buf, 1u, sizeof(buf), fp)) > 0u) {
    crc = crc32(crc, buf, (uInt)readBytes);
  }
  bool failed = ferror(fp) != 0;
  fclose(fp);
  return failed ? 0u : (uint32_t)crc;
}
