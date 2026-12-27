// NEOSTATION_RA_DISC_READER_V1 — see RBDiscHashReader.h.
//
// Sector addressing follows rcheevos' default reader (cdreader.c): `sector`
// is an absolute disc sector, track 1 index 01 being sector 0;
// first_track_sector() returns the sector of the track's index 01; a read
// returns the user data of consecutive sectors (2048 bytes for data tracks).

#include "RBDiscHashReader.h"

#include <ctype.h>
#include <dirent.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <zlib.h>

#include "libchdr/chd.h"

#define RB_CD_FRAME_BYTES 2448u      /* 2352 bytes of sector + 96 of subcode */
#define RB_CD_SECTOR_BYTES 2352u
#define RB_CD_TRACK_PADDING 4u       /* chdman pads each track to 4 frames */
#define RB_DVD_SECTOR_BYTES 2048u
#define RB_GDROM_HD_AREA 45000u      /* GD-ROM high-density area (track 3) */
#define RB_MAX_TRACKS 99
#define RB_CSO_MAX_BLOCKS (1u << 22) /* 8 GiB of 2 KiB blocks */
#define RB_PBP_BLOCK_SECTORS 16u
#define RB_PBP_BLOCK_BYTES (RB_PBP_BLOCK_SECTORS * RB_CD_SECTOR_BYTES) /* 37632 */
#define RB_PBP_MAX_BLOCKS 22500u     /* 0xAFC80 / 32 */
#define RB_PBP_INDEX_BASE 0x4000u
#define RB_PBP_IMAGE_BASE 0x100000u
#define RB_PBP_ENTRY_BYTES 32u

enum {
  RB_TRACK_DEFAULT = 1,
  RB_TRACK_CHD = 2,
  RB_TRACK_CSO = 3,
  RB_TRACK_PBP = 4,
  RB_TRACK_CCD = 5,
};

typedef struct rb_disc_track {
  int kind;

  /* rcheevos' default reader (.cue/.bin, .gdi, .iso, anything else) */
  void *inner;
  rc_hash_cdreader_t fallback;

  /* CHD */
  chd_file *chd;
  uint8_t *hunk;
  uint32_t hunk_bytes;
  uint32_t total_hunks;
  uint32_t cached_hunk;
  uint32_t unit_bytes;      /* 2448 (CD frame) or 2048 (DVD sector) */
  uint32_t units_per_hunk;
  uint32_t unit_start;      /* first stored unit of the track in the CHD */
  uint32_t units;           /* stored units of the track */
  uint32_t lba_start;       /* absolute sector of the first stored unit */
  uint32_t pregap_stored;   /* stored pregap units before index 01 */
  uint32_t cooked_header;   /* user data offset when a sector has no sync */
  int audio;

  /* CSO / ZSO (CISO v0/v1 zlib, ZISO LZ4) */
  FILE *file;
  uint32_t *index;
  uint32_t block_count;
  uint32_t block_size;
  uint32_t align;
  uint64_t total_bytes;
  int is_lz4;
  uint8_t *block;
  uint8_t *packed;
  uint32_t packed_capacity;
  uint32_t cached_block;
  uint32_t cached_length;

  /* PS1 PBP (PSISOIMG0000 / PSTITLEIMG0000 Disc 1) */
  uint64_t pbp_image_base;
  uint32_t *pbp_offsets;
  uint16_t *pbp_sizes;

  /* CloneCD .ccd + .img */
  int ccd_mode;
} rb_disc_track_t;

static int rb_has_extension(const char *path, const char *extension) {
  size_t length, extension_length;
  const char *suffix;
  if (!path) return 0;
  length = strlen(path);
  extension_length = strlen(extension);
  if (length <= extension_length + 1 || path[length - extension_length - 1] != '.') return 0;
  suffix = path + length - extension_length;
  while (*extension) {
    char a = *suffix++, b = *extension++;
    if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
    if (a != b) return 0;
  }
  return 1;
}

static int rb_is_special_or_first_track(uint32_t track) {
  return track == 1 || track == RC_HASH_CDTRACK_FIRST_DATA || track == RC_HASH_CDTRACK_LAST ||
         track == RC_HASH_CDTRACK_LARGEST;
}

static uint32_t rb_le32(const uint8_t *bytes) {
  return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) | ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static uint16_t rb_le16(const uint8_t *bytes) {
  return (uint16_t)((uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8));
}

/* ------------------------------------------- APFS case-insensitive file I/O */

static int rb_resolve_path_ci(const char *path, char *out, size_t out_size) {
  const char *slash;
  size_t dir_len;
  const char *target_name;
  char dir_buf[PATH_MAX];
  DIR *dir;
  struct dirent *entry;
  FILE *probe;

  if (!path || !*path || !out || out_size == 0) return 0;

  probe = fopen(path, "rb");
  if (probe) {
    fclose(probe);
    if (strlen(path) >= out_size) return 0;
    memcpy(out, path, strlen(path) + 1);
    return 1;
  }

  slash = strrchr(path, '/');
  if (slash) {
    dir_len = (size_t)(slash - path);
    if (dir_len == 0) {
      dir_buf[0] = '/';
      dir_buf[1] = '\0';
      dir_len = 1;
    } else if (dir_len >= sizeof(dir_buf)) {
      return 0;
    } else {
      memcpy(dir_buf, path, dir_len);
      dir_buf[dir_len] = '\0';
    }
    target_name = slash + 1;
  } else {
    dir_buf[0] = '.';
    dir_buf[1] = '\0';
    dir_len = 0;
    target_name = path;
  }

  if (!*target_name) return 0;
  dir = opendir(dir_buf);
  if (!dir) return 0;

  while ((entry = readdir(dir)) != NULL) {
    if (strcasecmp(entry->d_name, target_name) == 0) {
      const size_t name_len = strlen(entry->d_name);
      int ok = 0;
      if (slash) {
        const int need_sep = !(dir_len == 1 && dir_buf[0] == '/');
        const size_t total = dir_len + (size_t)need_sep + name_len;
        if (total + 1 <= out_size) {
          memcpy(out, dir_buf, dir_len);
          if (need_sep) out[dir_len] = '/';
          memcpy(out + dir_len + (size_t)need_sep, entry->d_name, name_len + 1);
          ok = 1;
        }
      } else if (name_len + 1 <= out_size) {
        memcpy(out, entry->d_name, name_len + 1);
        ok = 1;
      }
      closedir(dir);
      return ok;
    }
  }

  closedir(dir);
  return 0;
}

static FILE *rb_fopen_ci(const char *path) {
  FILE *fp;
  char resolved[PATH_MAX];
  if (!path || !*path) return NULL;
  fp = fopen(path, "rb");
  if (fp) return fp;
  if (!rb_resolve_path_ci(path, resolved, sizeof(resolved))) return NULL;
  return fopen(resolved, "rb");
}

static void *rb_filereader_open(const char *path) {
  return rb_fopen_ci(path);
}

static void rb_filereader_seek(void *file_handle, int64_t offset, int origin) {
  if (!file_handle) return;
  fseeko((FILE *)file_handle, (off_t)offset, origin);
}

static int64_t rb_filereader_tell(void *file_handle) {
  if (!file_handle) return 0;
  return (int64_t)ftello((FILE *)file_handle);
}

static size_t rb_filereader_read(void *file_handle, void *buffer, size_t requested_bytes) {
  if (!file_handle || !buffer || requested_bytes == 0) return 0;
  return fread(buffer, 1, requested_bytes, (FILE *)file_handle);
}

static void rb_filereader_close(void *file_handle) {
  if (!file_handle) return;
  fclose((FILE *)file_handle);
}

/* ----------------------------------------------------------- M3U playlists */

static int rb_path_is_abs(const char *path) {
  if (!path || !path[0]) return 0;
  if (path[0] == '/' || path[0] == '\\') return 1;
  if (isalpha((unsigned char)path[0]) && path[1] == ':' && (path[2] == '\\' || path[2] == '/')) return 1;
  return 0;
}

int rb_hash_resolve_playlist(const char *path, char *out, size_t out_size) {
  FILE *fp;
  char buffer[4096];
  size_t num_read, len;
  char *ptr, *line, *next, *pipe;
  char candidate[PATH_MAX];

  if (!path || !out || out_size == 0 || !rb_has_extension(path, "m3u")) return 0;

  fp = rb_fopen_ci(path);
  if (!fp) return 0;

  num_read = fread(buffer, 1, sizeof(buffer) - 1, fp);
  fclose(fp);
  buffer[num_read] = '\0';

  ptr = buffer;
  /* Strip optional UTF-8 BOM. */
  if (num_read >= 3 &&
      (unsigned char)ptr[0] == 0xEF &&
      (unsigned char)ptr[1] == 0xBB &&
      (unsigned char)ptr[2] == 0xBF) {
    ptr += 3;
  }

  for (;;) {
    while (*ptr == '\r' || *ptr == '\n' || *ptr == ' ' || *ptr == '\t') ++ptr;
    if (!*ptr) return 0;
    if (*ptr == '#') {
      while (*ptr && *ptr != '\n') ++ptr;
      continue;
    }

    line = ptr;
    while (*ptr && *ptr != '\n') ++ptr;
    next = ptr;
    *ptr = '\0';

    /* Optional RetroArch / Beetle / Dolphin display label after '|'. */
    pipe = strchr(line, '|');
    if (pipe) *pipe = '\0';

    len = strlen(line);
    while (len > 0 && isspace((unsigned char)line[len - 1])) {
      line[--len] = '\0';
    }
    if (len > 0) break;

    ptr = (next < buffer + num_read) ? (next + 1) : next;
  }

  for (size_t i = 0; i < len; ++i) {
    if (line[i] == '\\') line[i] = '/';
  }

  if (rb_path_is_abs(line)) {
    if (len + 1 > sizeof(candidate)) return 0;
    memcpy(candidate, line, len + 1);
  } else {
    const char *slash = strrchr(path, '/');
    const size_t dir_len = slash ? (size_t)(slash - path + 1) : 0;
    if (dir_len + len + 1 > sizeof(candidate)) return 0;
    if (dir_len > 0) memcpy(candidate, path, dir_len);
    memcpy(candidate + dir_len, line, len + 1);
  }

  if (rb_resolve_path_ci(candidate, out, out_size)) return 1;

  if (strlen(candidate) + 1 <= out_size) {
    memcpy(out, candidate, strlen(candidate) + 1);
    return 1;
  }
  return 0;
}

static void rb_close(rb_disc_track_t *track) {
  if (!track) return;
  if (track->kind == RB_TRACK_DEFAULT && track->inner && track->fallback.close_track)
    track->fallback.close_track(track->inner);
  if (track->chd) chd_close(track->chd);
  if (track->file) fclose(track->file);
  free(track->hunk);
  free(track->index);
  free(track->pbp_offsets);
  free(track->pbp_sizes);
  free(track->block);
  free(track->packed);
  free(track);
}

/* ------------------------------------------------------------------ CHD */

typedef struct rb_chd_track_info {
  int number;
  char type[32];
  uint32_t frames;
  uint32_t pregap;
  uint32_t postgap;
  int pregap_stored;
} rb_chd_track_info_t;

static int rb_chd_metadata(chd_file *chd, uint32_t tag, uint32_t index, char *text, size_t capacity) {
  uint32_t length = 0;
  if (chd_get_metadata(chd, tag, index, text, (uint32_t)(capacity - 1), &length, NULL, NULL) != CHDERR_NONE)
    return 0;
  text[length < capacity - 1 ? length : capacity - 1] = '\0';
  return 1;
}

/* Reads the index-th CD/GD-ROM track description. */
static int rb_chd_track_info(chd_file *chd, uint32_t index, rb_chd_track_info_t *info, int *gdrom) {
  char text[512], subtype[32], pgtype[32] = "", pgsub[32];
  unsigned frames = 0, pregap = 0, postgap = 0, pad = 0;
  memset(info, 0, sizeof(*info));
  if (rb_chd_metadata(chd, CDROM_TRACK_METADATA2_TAG, index, text, sizeof(text))) {
    if (sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%u PREGAP:%u PGTYPE:%31s PGSUB:%31s POSTGAP:%u",
               &info->number, info->type, subtype, &frames, &pregap, pgtype, pgsub, &postgap) != 8)
      return 0;
  } else if (rb_chd_metadata(chd, CDROM_TRACK_METADATA_TAG, index, text, sizeof(text))) {
    if (sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%u",
               &info->number, info->type, subtype, &frames) != 4)
      return 0;
  } else if (rb_chd_metadata(chd, GDROM_TRACK_METADATA_TAG, index, text, sizeof(text))) {
    if (sscanf(text, "TRACK:%d TYPE:%31s SUBTYPE:%31s FRAMES:%u PAD:%u PREGAP:%u PGTYPE:%31s PGSUB:%31s POSTGAP:%u",
               &info->number, info->type, subtype, &frames, &pad, &pregap, pgtype, pgsub, &postgap) != 9)
      return 0;
    *gdrom = 1;
  } else {
    return 0;
  }
  info->frames = frames;
  info->pregap = pregap;
  info->postgap = postgap;
  /* "V..." pregap types mean the pregap sectors are stored in the image. */
  info->pregap_stored = pgtype[0] == 'V' && pregap > 0;
  if (info->pregap_stored && info->pregap > info->frames) info->pregap = info->frames;
  return info->number > 0 && frames > 0;
}

static uint32_t rb_cooked_header(const char *type) {
  /* MODE2 / MODE2_FORM_MIX (2336 bytes): an 8-byte subheader precedes the data. */
  if (strcmp(type, "MODE2") == 0 || strcmp(type, "MODE2/2336") == 0 || strcmp(type, "MODE2_FORM_MIX") == 0)
    return 8;
  return 0;
}

static const uint8_t *rb_chd_unit(rb_disc_track_t *track, uint32_t unit) {
  const uint32_t hunk = unit / track->units_per_hunk;
  if (hunk >= track->total_hunks) return NULL;
  if (hunk != track->cached_hunk) {
    if (chd_read(track->chd, hunk, track->hunk) != CHDERR_NONE) {
      track->cached_hunk = UINT32_MAX;
      return NULL;
    }
    track->cached_hunk = hunk;
  }
  return track->hunk + (size_t)(unit % track->units_per_hunk) * track->unit_bytes;
}

static rb_disc_track_t *rb_chd_open_track(const char *path, uint32_t track_number) {
  rb_chd_track_info_t *tracks = NULL;
  rb_disc_track_t *track = NULL;
  chd_file *chd = NULL;
  const chd_header *header;
  char resolved[PATH_MAX];
  int count = 0, gdrom = 0, selected = -1, i;

  if (!rb_resolve_path_ci(path, resolved, sizeof(resolved))) return NULL;
  if (chd_open(resolved, CHD_OPEN_READ, NULL, &chd) != CHDERR_NONE || !chd) return NULL;
  header = chd_get_header(chd);
  if (!header || header->hunkbytes == 0 || header->totalhunks == 0) goto fail;

  track = (rb_disc_track_t *)calloc(1, sizeof(*track));
  if (!track) goto fail;
  track->kind = RB_TRACK_CHD;
  track->chd = chd;
  track->hunk_bytes = header->hunkbytes;
  track->total_hunks = header->totalhunks;
  track->cached_hunk = UINT32_MAX;
  track->hunk = (uint8_t *)malloc(header->hunkbytes);
  if (!track->hunk) goto fail;

  tracks = (rb_chd_track_info_t *)calloc(RB_MAX_TRACKS, sizeof(*tracks));
  if (!tracks) goto fail;
  while (count < RB_MAX_TRACKS && rb_chd_track_info(chd, (uint32_t)count, &tracks[count], &gdrom)) ++count;

  if (count == 0) {
    /* DVD image (PS2, PSP UMD): a single track of 2048-byte sectors. */
    if (header->hunkbytes % RB_DVD_SECTOR_BYTES != 0 ||
        (header->unitbytes != 0 && header->unitbytes != RB_DVD_SECTOR_BYTES))
      goto fail;
    if (!rb_is_special_or_first_track(track_number)) goto fail;
    track->unit_bytes = RB_DVD_SECTOR_BYTES;
    track->units_per_hunk = header->hunkbytes / RB_DVD_SECTOR_BYTES;
    track->units = (uint32_t)(header->logicalbytes / RB_DVD_SECTOR_BYTES);
    free(tracks);
    return track;
  }

  if (header->hunkbytes % RB_CD_FRAME_BYTES != 0) goto fail;
  track->unit_bytes = RB_CD_FRAME_BYTES;
  track->units_per_hunk = header->hunkbytes / RB_CD_FRAME_BYTES;

  if (track_number == RC_HASH_CDTRACK_FIRST_DATA) {
    for (i = 0; i < count && selected < 0; ++i)
      if (strcmp(tracks[i].type, "AUDIO") != 0) selected = i;
  } else if (track_number == RC_HASH_CDTRACK_LAST) {
    selected = count - 1;
  } else if (track_number == RC_HASH_CDTRACK_LARGEST) {
    selected = 0;
    for (i = 1; i < count; ++i)
      if (tracks[i].frames > tracks[selected].frames) selected = i;
  } else if (track_number == RC_HASH_CDTRACK_FIRST_OF_SECOND_SESSION) {
    selected = -1; /* CHD track metadata carries no session layout */
  } else {
    for (i = 0; i < count && selected < 0; ++i)
      if ((uint32_t)tracks[i].number == track_number) selected = i;
  }
  if (selected < 0) goto fail;

  {
    uint32_t logical = 0, stored = 0;
    for (i = 0; i <= selected; ++i) {
      const rb_chd_track_info_t *info = &tracks[i];
      if (gdrom && info->number == 3 && logical < RB_GDROM_HD_AREA) logical = RB_GDROM_HD_AREA;
      if (!info->pregap_stored && i > 0) logical += info->pregap;
      if (i == selected) {
        track->lba_start = logical;
        track->unit_start = stored;
        track->units = info->frames;
        track->pregap_stored = info->pregap_stored ? info->pregap : 0;
        if (gdrom && info->number == 3 && track->lba_start + track->pregap_stored != RB_GDROM_HD_AREA &&
            track->pregap_stored <= RB_GDROM_HD_AREA)
          track->lba_start = RB_GDROM_HD_AREA - track->pregap_stored;
        track->audio = strcmp(info->type, "AUDIO") == 0;
        track->cooked_header = rb_cooked_header(info->type);
        break;
      }
      logical += info->frames + info->postgap;
      stored += info->frames + (RB_CD_TRACK_PADDING - info->frames % RB_CD_TRACK_PADDING) % RB_CD_TRACK_PADDING;
    }
  }
  free(tracks);
  return track;

fail:
  free(tracks);
  if (track) {
    rb_close(track);
  } else if (chd) {
    chd_close(chd);
  }
  return NULL;
}

static size_t rb_chd_read(rb_disc_track_t *track, uint32_t sector, uint8_t *out, size_t requested) {
  static const uint8_t sync[12] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
  size_t total = 0;
  uint32_t relative;
  if (sector < track->lba_start) return 0;
  relative = sector - track->lba_start;
  while (requested > 0 && relative < track->units) {
    const uint8_t *unit = rb_chd_unit(track, track->unit_start + relative);
    size_t offset = 0, available, chunk, k;
    if (!unit) break;
    if (track->unit_bytes == RB_DVD_SECTOR_BYTES) {
      available = RB_DVD_SECTOR_BYTES;
    } else if (track->audio) {
      available = RB_CD_SECTOR_BYTES;
    } else {
      offset = memcmp(unit, sync, sizeof(sync)) == 0 ? (unit[15] == 2 ? 24 : 16) : track->cooked_header;
      available = 2048;
    }
    chunk = requested < available ? requested : available;
    if (track->audio) {
      for (k = 0; k + 1 < chunk; k += 2) {
        out[k] = unit[offset + k + 1];
        out[k + 1] = unit[offset + k];
      }
      if (k < chunk) out[k] = unit[offset + k + 1];
    } else {
      memcpy(out, unit + offset, chunk);
    }
    out += chunk;
    total += chunk;
    requested -= chunk;
    ++relative;
  }
  return total;
}

/* ----------------------------------------------------- CSO (zlib) / ZSO (LZ4) */

static size_t rb_lz4_decompress_block(const uint8_t *src, size_t src_len,
                                      uint8_t *dst, size_t dst_expected) {
  size_t sp = 0, dp = 0;
  while (sp < src_len && dp < dst_expected) {
    const uint8_t token = src[sp++];
    size_t lit_len = (size_t)(token >> 4);
    if (lit_len == 15) {
      uint8_t extra;
      do {
        if (sp >= src_len) return 0;
        extra = src[sp++];
        if (lit_len > SIZE_MAX - extra) return 0;
        lit_len += extra;
      } while (extra == 255);
    }
    if (lit_len > src_len - sp || lit_len > dst_expected - dp) return 0;
    if (lit_len > 0) {
      memcpy(dst + dp, src + sp, lit_len);
      sp += lit_len;
      dp += lit_len;
    }
    if (dp == dst_expected || sp == src_len) break;

    if (sp + 2 > src_len) return 0;
    const size_t offset = (size_t)src[sp] | ((size_t)src[sp + 1] << 8);
    sp += 2;
    if (offset == 0 || offset > dp) return 0;

    size_t match_len = (size_t)(token & 0x0F);
    if (match_len == 15) {
      uint8_t extra;
      do {
        if (sp >= src_len) return 0;
        extra = src[sp++];
        if (match_len > SIZE_MAX - extra) return 0;
        match_len += extra;
      } while (extra == 255);
    }
    if (match_len > SIZE_MAX - 4) return 0;
    match_len += 4;
    if (match_len > dst_expected - dp) return 0;

    for (size_t i = 0; i < match_len; ++i) {
      dst[dp] = dst[dp - offset];
      ++dp;
    }
  }
  return dp == dst_expected ? dp : 0;
}

static rb_disc_track_t *rb_cso_open_track(const char *path, uint32_t track_number, int require_ziso) {
  uint8_t header[24];
  rb_disc_track_t *track;
  uint64_t total_bytes;
  uint32_t i;
  int is_ciso, is_ziso;
  if (!rb_is_special_or_first_track(track_number)) return NULL;
  track = (rb_disc_track_t *)calloc(1, sizeof(*track));
  if (!track) return NULL;
  track->kind = RB_TRACK_CSO;
  track->cached_block = UINT32_MAX;
  track->file = rb_fopen_ci(path);
  if (!track->file || fread(header, 1, sizeof(header), track->file) != sizeof(header))
    goto fail;
  is_ciso = memcmp(header, "CISO", 4) == 0;
  is_ziso = memcmp(header, "ZISO", 4) == 0;
  if (require_ziso ? !is_ziso : (!is_ciso && !is_ziso)) goto fail;
  /* Keep rejecting CISO version > 1 (zlib-only v0/v1 contract). */
  if (is_ciso && header[20] > 1) goto fail;
  if (is_ziso && header[20] > 1) goto fail;
  track->is_lz4 = is_ziso ? 1 : 0;

  total_bytes = (uint64_t)rb_le32(header + 8) | ((uint64_t)rb_le32(header + 12) << 32);
  track->block_size = rb_le32(header + 16);
  track->align = header[21];
  if (track->align > 31 || total_bytes == 0 || track->block_size < 2048 ||
      track->block_size > 0x100000 || track->block_size % 2048 != 0)
    goto fail;
  if ((total_bytes + track->block_size - 1) / track->block_size > RB_CSO_MAX_BLOCKS) goto fail;
  track->total_bytes = total_bytes;
  track->block_count = (uint32_t)((total_bytes + track->block_size - 1) / track->block_size);
  track->units = (uint32_t)(total_bytes / 2048);
  track->index = (uint32_t *)malloc(((size_t)track->block_count + 1) * sizeof(uint32_t));
  track->block = (uint8_t *)malloc(track->block_size);
  if (!track->index || !track->block) goto fail;
  if (fseek(track->file, 24, SEEK_SET) != 0) goto fail;
  for (i = 0; i <= track->block_count; ++i) {
    uint8_t entry[4];
    if (fread(entry, 1, 4, track->file) != 4) goto fail;
    track->index[i] = rb_le32(entry);
  }
  {
    off_t size;
    if (fseeko(track->file, 0, SEEK_END) != 0 || (size = ftello(track->file)) < 0) goto fail;
    if (((uint64_t)(track->index[track->block_count] & 0x7FFFFFFFu) << track->align) > (uint64_t)size) goto fail;
  }
  return track;

fail:
  rb_close(track);
  return NULL;
}

static int rb_cso_load_block(rb_disc_track_t *track, uint32_t block) {
  const uint32_t entry = track->index[block], next = track->index[block + 1];
  const uint64_t start = (uint64_t)(entry & 0x7FFFFFFFu) << track->align;
  const uint64_t end = (uint64_t)(next & 0x7FFFFFFFu) << track->align;
  uint32_t length;
  if (block == track->cached_block) return 1;
  track->cached_block = UINT32_MAX;
  if (end < start || end - start > (uint64_t)track->block_size * 2 + ((uint64_t)1 << track->align)) return 0;
  length = (uint32_t)(end - start);
  if (fseeko(track->file, (off_t)start, SEEK_SET) != 0) return 0;
  if (entry & 0x80000000u) {
    const size_t wanted = length < track->block_size ? length : track->block_size;
    const size_t got = fread(track->block, 1, track->block_size, track->file);
    if (got < wanted) return 0;
    track->cached_length = (uint32_t)(got < track->block_size ? got : track->block_size);
  } else {
    if (length > track->packed_capacity) {
      uint8_t *packed = (uint8_t *)realloc(track->packed, length);
      if (!packed) return 0;
      track->packed = packed;
      track->packed_capacity = length;
    }
    if (fread(track->packed, 1, length, track->file) != length) return 0;
    if (track->is_lz4) {
      const uint64_t base = (uint64_t)block * track->block_size;
      const uint64_t rem = base < track->total_bytes ? (track->total_bytes - base) : 0;
      const size_t expected = rem < track->block_size ? (size_t)rem : (size_t)track->block_size;
      if (expected == 0) return 0;
      const size_t got = rb_lz4_decompress_block(track->packed, length, track->block, expected);
      if (got == 0) return 0;
      track->cached_length = (uint32_t)got;
    } else {
      z_stream stream;
      int status;
      memset(&stream, 0, sizeof(stream));
      if (inflateInit2(&stream, -15) != Z_OK) return 0;
      stream.next_in = track->packed;
      stream.avail_in = length;
      stream.next_out = track->block;
      stream.avail_out = track->block_size;
      status = inflate(&stream, Z_FINISH);
      track->cached_length = track->block_size - stream.avail_out;
      inflateEnd(&stream);
      if (status != Z_STREAM_END && status != Z_OK && status != Z_BUF_ERROR) return 0;
      if (track->cached_length == 0) return 0;
    }
  }
  track->cached_block = block;
  return 1;
}

static size_t rb_cso_read(rb_disc_track_t *track, uint32_t sector, uint8_t *out, size_t requested) {
  size_t total = 0;
  uint64_t position = (uint64_t)sector * 2048;
  while (requested > 0 && sector < track->units) {
    const uint32_t block = (uint32_t)(position / track->block_size);
    const uint32_t within = (uint32_t)(position % track->block_size);
    size_t chunk = requested < 2048 ? requested : 2048;
    if (block >= track->block_count || !rb_cso_load_block(track, block) || within >= track->cached_length) break;
    if (chunk > track->cached_length - within) chunk = track->cached_length - within;
    memcpy(out, track->block + within, chunk);
    out += chunk;
    total += chunk;
    requested -= chunk;
    position += 2048;
    ++sector;
    if (chunk < 2048 && requested > 0) break;
  }
  return total;
}

/* ------------------------------------------- PS1 PBP (PSISOIMG / PSTITLEIMG) */

static rb_disc_track_t *rb_pbp_open_track(const char *path, uint32_t track_number) {
  uint8_t header[40], sig[12], check[4], entry[RB_PBP_ENTRY_BYTES];
  uint64_t psar_offset, psisoimg_offset, file_size, image_base, avail_image;
  rb_disc_track_t *track = NULL;
  uint32_t count = 0;
  off_t end_pos;

  if (!rb_is_special_or_first_track(track_number)) return NULL;
  track = (rb_disc_track_t *)calloc(1, sizeof(*track));
  if (!track) return NULL;
  track->kind = RB_TRACK_PBP;
  track->cached_block = UINT32_MAX;
  track->file = rb_fopen_ci(path);
  if (!track->file) goto fail;

  if (fseeko(track->file, 0, SEEK_END) != 0 || (end_pos = ftello(track->file)) < 0) goto fail;
  file_size = (uint64_t)end_pos;
  if (file_size < sizeof(header)) goto fail;

  if (fseeko(track->file, 0, SEEK_SET) != 0 || fread(header, 1, sizeof(header), track->file) != sizeof(header))
    goto fail;
  if (memcmp(header, "\0PBP", 4) != 0) goto fail;

  psar_offset = (uint64_t)rb_le32(header + 0x24);
  if (file_size <= psar_offset || file_size - psar_offset < sizeof(sig)) goto fail;
  psisoimg_offset = psar_offset;

  if (fseeko(track->file, (off_t)psar_offset, SEEK_SET) != 0 || fread(sig, 1, sizeof(sig), track->file) != sizeof(sig))
    goto fail;
  if (memcmp(sig, "PSTITLEIMG00", 12) == 0) {
    uint32_t disc0_rel;
    if (file_size - psar_offset < 0x204) goto fail;
    if (fseeko(track->file, (off_t)(psar_offset + 0x200), SEEK_SET) != 0 || fread(check, 1, 4, track->file) != 4)
      goto fail;
    if (memcmp(check, "\0PGD", 4) == 0) goto fail; /* official encrypted multi-disc */
    disc0_rel = rb_le32(check);
    if (disc0_rel == 0 || (uint64_t)disc0_rel > file_size - psar_offset) goto fail;
    psisoimg_offset = psar_offset + (uint64_t)disc0_rel;
    if (file_size - psisoimg_offset < sizeof(sig)) goto fail;
    if (fseeko(track->file, (off_t)psisoimg_offset, SEEK_SET) != 0 ||
        fread(sig, 1, sizeof(sig), track->file) != sizeof(sig))
      goto fail;
  }
  if (memcmp(sig, "PSISOIMG0000", 12) != 0) goto fail;

  if (file_size - psisoimg_offset < (uint64_t)RB_PBP_IMAGE_BASE) goto fail;
  if (fseeko(track->file, (off_t)(psisoimg_offset + 0x400), SEEK_SET) != 0 || fread(check, 1, 4, track->file) != 4)
    goto fail;
  if (memcmp(check, "\0PGD", 4) == 0) goto fail; /* official encrypted image */

  image_base = psisoimg_offset + (uint64_t)RB_PBP_IMAGE_BASE;
  avail_image = file_size - image_base;
  track->pbp_image_base = image_base;
  track->pbp_offsets = (uint32_t *)malloc(RB_PBP_MAX_BLOCKS * sizeof(uint32_t));
  track->pbp_sizes = (uint16_t *)malloc(RB_PBP_MAX_BLOCKS * sizeof(uint16_t));
  track->block = (uint8_t *)malloc(RB_PBP_BLOCK_BYTES);
  if (!track->pbp_offsets || !track->pbp_sizes || !track->block) goto fail;

  if (fseeko(track->file, (off_t)(psisoimg_offset + (uint64_t)RB_PBP_INDEX_BASE), SEEK_SET) != 0) goto fail;
  for (uint32_t i = 0; i < RB_PBP_MAX_BLOCKS; ++i) {
    uint32_t offset;
    uint16_t size;
    if (fread(entry, 1, sizeof(entry), track->file) != sizeof(entry)) break;
    offset = rb_le32(entry);
    size = rb_le16(entry + 4);
    if (size == 0) break;
    if (size > RB_PBP_BLOCK_BYTES || (uint64_t)offset > avail_image || (uint64_t)size > avail_image - offset)
      goto fail;
    track->pbp_offsets[count] = offset;
    track->pbp_sizes[count] = size;
    ++count;
  }
  if (count == 0) goto fail;
  track->block_count = count;
  track->units = count * RB_PBP_BLOCK_SECTORS;
  return track;

fail:
  rb_close(track);
  return NULL;
}

static int rb_pbp_load_block(rb_disc_track_t *track, uint32_t block) {
  uint32_t size;
  uint64_t pos;
  if (block >= track->block_count) return 0;
  if (block == track->cached_block) return 1;
  track->cached_block = UINT32_MAX;
  size = track->pbp_sizes[block];
  pos = track->pbp_image_base + (uint64_t)track->pbp_offsets[block];
  if (fseeko(track->file, (off_t)pos, SEEK_SET) != 0) return 0;
  if (size == RB_PBP_BLOCK_BYTES) {
    if (fread(track->block, 1, RB_PBP_BLOCK_BYTES, track->file) != RB_PBP_BLOCK_BYTES) return 0;
    track->cached_length = RB_PBP_BLOCK_BYTES;
  } else {
    z_stream stream;
    int status;
    if (size > track->packed_capacity) {
      uint8_t *packed = (uint8_t *)realloc(track->packed, size);
      if (!packed) return 0;
      track->packed = packed;
      track->packed_capacity = size;
    }
    if (fread(track->packed, 1, size, track->file) != size) return 0;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, -15) != Z_OK) return 0;
    stream.next_in = track->packed;
    stream.avail_in = size;
    stream.next_out = track->block;
    stream.avail_out = RB_PBP_BLOCK_BYTES;
    status = inflate(&stream, Z_FINISH);
    track->cached_length = RB_PBP_BLOCK_BYTES - stream.avail_out;
    inflateEnd(&stream);
    if (status != Z_STREAM_END || track->cached_length == 0) return 0;
  }
  track->cached_block = block;
  return 1;
}

static size_t rb_pbp_read(rb_disc_track_t *track, uint32_t sector, uint8_t *out, size_t requested) {
  static const uint8_t sync[12] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
  size_t total = 0;
  while (requested > 0 && sector < track->units) {
    const uint32_t block = sector / RB_PBP_BLOCK_SECTORS;
    const uint32_t within = (sector % RB_PBP_BLOCK_SECTORS) * RB_CD_SECTOR_BYTES;
    const uint8_t *raw;
    size_t offset, chunk;
    if (!rb_pbp_load_block(track, block) || within + RB_CD_SECTOR_BYTES > track->cached_length) break;
    raw = track->block + within;
    offset = memcmp(raw, sync, sizeof(sync)) == 0 ? (raw[15] == 2 ? 24 : 16) : 24;
    chunk = requested < 2048 ? requested : 2048;
    memcpy(out, raw + offset, chunk);
    out += chunk;
    total += chunk;
    requested -= chunk;
    ++sector;
  }
  return total;
}

/* ----------------------------------------------------- CloneCD .ccd + .img */

typedef struct rb_ccd_entry {
  int point;
  int has_entry;
  int is_data;
  uint32_t start_lba;
  int mode;
  int has_mode;
} rb_ccd_entry_t;

static int rb_ccd_parse_int(const char *value, int *out) {
  char *end = NULL;
  long parsed;
  if (!value || !*value) return 0;
  while (isspace((unsigned char)*value)) ++value;
  if (value[0] == '0' && (value[1] == 'x' || value[1] == 'X')) {
    parsed = strtol(value + 2, &end, 16);
  } else {
    parsed = strtol(value, &end, 10);
  }
  if (end == value) return 0;
  *out = (int)parsed;
  return 1;
}

static int rb_ccd_cmp_track(const void *a, const void *b) {
  const rb_ccd_entry_t *ta = (const rb_ccd_entry_t *)a;
  const rb_ccd_entry_t *tb = (const rb_ccd_entry_t *)b;
  if (ta->start_lba < tb->start_lba) return -1;
  if (ta->start_lba > tb->start_lba) return 1;
  return ta->point - tb->point;
}

static rb_disc_track_t *rb_ccd_open_track(const char *path, uint32_t track_number) {
  rb_ccd_entry_t entries[100];
  rb_ccd_entry_t tracks[RB_MAX_TRACKS];
  int track_count = 0, selected = -1;
  char line[512], img_path[PATH_MAX];
  int in_entry = 0, in_track = 0, current_track = -1;
  int entry_point = -1, entry_control = 0, entry_plba = 0;
  FILE *ccd = NULL, *img = NULL;
  const char *dot;
  size_t stem_len;
  off_t img_size;
  uint32_t total_sectors;
  rb_disc_track_t *track = NULL;

  memset(entries, 0, sizeof(entries));
  ccd = rb_fopen_ci(path);
  if (!ccd) return NULL;

  while (fgets(line, sizeof(line), ccd)) {
    char *p = line;
    size_t len;
    while (isspace((unsigned char)*p)) ++p;
    len = strlen(p);
    while (len > 0 && isspace((unsigned char)p[len - 1])) p[--len] = '\0';
    if (len == 0) continue;

    if (p[0] == '[' && p[len - 1] == ']') {
      if (in_entry && entry_point >= 1 && entry_point <= 99) {
        entries[entry_point].point = entry_point;
        entries[entry_point].has_entry = 1;
        entries[entry_point].is_data = (entry_control & 0x04) != 0;
        entries[entry_point].start_lba = entry_plba > 0 ? (uint32_t)entry_plba : 0;
      }
      in_entry = 0;
      in_track = 0;
      entry_point = -1;
      entry_control = 0;
      entry_plba = 0;
      current_track = -1;
      p[len - 1] = '\0';
      if (strncasecmp(p + 1, "Entry ", 6) == 0) {
        in_entry = 1;
      } else if (strncasecmp(p + 1, "TRACK ", 6) == 0) {
        int num = 0;
        if (rb_ccd_parse_int(p + 7, &num) && num >= 1 && num <= 99) {
          in_track = 1;
          current_track = num;
        }
      }
      continue;
    }

    char *eq = strchr(p, '=');
    if (!eq) continue;
    *eq = '\0';
    const char *key = p;
    const char *val = eq + 1;
    if (in_entry) {
      int n = 0;
      if (strcasecmp(key, "Point") == 0 && rb_ccd_parse_int(val, &n)) entry_point = n;
      else if (strcasecmp(key, "Control") == 0 && rb_ccd_parse_int(val, &n)) entry_control = n;
      else if (strcasecmp(key, "PLBA") == 0 && rb_ccd_parse_int(val, &n)) entry_plba = n;
    } else if (in_track && current_track >= 1 && current_track <= 99) {
      int n = 0;
      if (strcasecmp(key, "MODE") == 0 && rb_ccd_parse_int(val, &n)) {
        entries[current_track].mode = n;
        entries[current_track].has_mode = 1;
      }
    }
  }
  if (in_entry && entry_point >= 1 && entry_point <= 99) {
    entries[entry_point].point = entry_point;
    entries[entry_point].has_entry = 1;
    entries[entry_point].is_data = (entry_control & 0x04) != 0;
    entries[entry_point].start_lba = entry_plba > 0 ? (uint32_t)entry_plba : 0;
  }
  fclose(ccd);
  ccd = NULL;

  for (int i = 1; i <= 99 && track_count < RB_MAX_TRACKS; ++i) {
    if (!entries[i].has_entry) continue;
    tracks[track_count] = entries[i];
    if (!tracks[track_count].has_mode) tracks[track_count].mode = tracks[track_count].is_data ? 2 : 0;
    if (tracks[track_count].mode == 0) tracks[track_count].is_data = 0;
    ++track_count;
  }
  if (track_count == 0) return NULL;
  qsort(tracks, (size_t)track_count, sizeof(tracks[0]), rb_ccd_cmp_track);

  dot = strrchr(path, '.');
  if (!dot) return NULL;
  stem_len = (size_t)(dot - path);
  if (stem_len + 5 > sizeof(img_path)) return NULL;
  memcpy(img_path, path, stem_len);
  memcpy(img_path + stem_len, ".img", 5);

  img = rb_fopen_ci(img_path);
  if (!img) return NULL;
  if (fseeko(img, 0, SEEK_END) != 0 || (img_size = ftello(img)) < 0) goto fail;
  total_sectors = (uint32_t)((uint64_t)img_size / RB_CD_SECTOR_BYTES);
  if (total_sectors == 0) goto fail;

  if (track_number == RC_HASH_CDTRACK_FIRST_DATA) {
    for (int i = 0; i < track_count && selected < 0; ++i)
      if (tracks[i].is_data) selected = i;
  } else if (track_number == RC_HASH_CDTRACK_LAST) {
    selected = track_count - 1;
  } else if (track_number == RC_HASH_CDTRACK_LARGEST) {
    uint32_t best = 0;
    for (int i = 0; i < track_count; ++i) {
      const uint32_t next_lba = (i + 1 < track_count) ? tracks[i + 1].start_lba : total_sectors;
      const uint32_t count = next_lba > tracks[i].start_lba ? (next_lba - tracks[i].start_lba) : 0;
      if (tracks[i].is_data && (selected < 0 || count > best)) {
        selected = i;
        best = count;
      }
    }
    if (selected < 0) selected = 0;
  } else if (track_number == RC_HASH_CDTRACK_FIRST_OF_SECOND_SESSION) {
    selected = -1;
  } else {
    for (int i = 0; i < track_count && selected < 0; ++i)
      if ((uint32_t)tracks[i].point == track_number) selected = i;
  }
  if (selected < 0 || tracks[selected].start_lba >= total_sectors) goto fail;

  track = (rb_disc_track_t *)calloc(1, sizeof(*track));
  if (!track) goto fail;
  track->kind = RB_TRACK_CCD;
  track->file = img;
  img = NULL;
  track->lba_start = tracks[selected].start_lba;
  track->ccd_mode = tracks[selected].mode;
  track->audio = !tracks[selected].is_data;
  {
    const uint32_t end_lba = (selected + 1 < track_count && tracks[selected + 1].start_lba <= total_sectors)
                                 ? tracks[selected + 1].start_lba
                                 : total_sectors;
    track->units = end_lba > track->lba_start ? (end_lba - track->lba_start) : 0;
  }
  if (track->units == 0) goto fail;
  return track;

fail:
  if (img) fclose(img);
  if (ccd) fclose(ccd);
  rb_close(track);
  return NULL;
}

static size_t rb_ccd_read(rb_disc_track_t *track, uint32_t sector, uint8_t *out, size_t requested) {
  static const uint8_t sync[12] = {0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
  uint8_t raw[RB_CD_SECTOR_BYTES];
  size_t total = 0;
  if (sector < track->lba_start) return 0;
  while (requested > 0 && (sector - track->lba_start) < track->units) {
    const uint64_t pos = (uint64_t)sector * RB_CD_SECTOR_BYTES;
    size_t offset, available, chunk;
    if (fseeko(track->file, (off_t)pos, SEEK_SET) != 0 || fread(raw, 1, sizeof(raw), track->file) != sizeof(raw))
      break;
    if (track->audio) {
      offset = 0;
      available = RB_CD_SECTOR_BYTES;
    } else if (memcmp(raw, sync, sizeof(sync)) == 0) {
      offset = raw[15] == 2 ? 24 : 16;
      available = 2048;
    } else {
      offset = track->ccd_mode == 1 ? 16 : 24;
      available = 2048;
    }
    chunk = requested < available ? requested : available;
    memcpy(out, raw + offset, chunk);
    out += chunk;
    total += chunk;
    requested -= chunk;
    ++sector;
  }
  return total;
}

/* ------------------------------------------------------------ callbacks */

static rb_disc_track_t *rb_wrap_default(void *inner, rc_hash_cdreader_t fallback) {
  rb_disc_track_t *wrapper;
  if (!inner) return NULL;
  wrapper = (rb_disc_track_t *)calloc(1, sizeof(*wrapper));
  if (!wrapper) {
    if (fallback.close_track) fallback.close_track(inner);
    return NULL;
  }
  wrapper->kind = RB_TRACK_DEFAULT;
  wrapper->inner = inner;
  wrapper->fallback = fallback;
  return wrapper;
}

static void *rb_open_track_iterator(const char *path, uint32_t track, const rc_hash_iterator_t *iterator) {
  void *inner;
  rc_hash_cdreader_t fallback;
  /* backwards compatibility in rcheevos: 0 means the largest track */
  if (track == 0) track = RC_HASH_CDTRACK_LARGEST;
  if (rb_has_extension(path, "chd")) return rb_chd_open_track(path, track);
  if (rb_has_extension(path, "cso")) return rb_cso_open_track(path, track, 0);
  if (rb_has_extension(path, "zso")) return rb_cso_open_track(path, track, 1);
  if (rb_has_extension(path, "pbp")) return rb_pbp_open_track(path, track);
  if (rb_has_extension(path, "ccd")) return rb_ccd_open_track(path, track);
  if (!iterator) return NULL;
  rc_hash_get_default_cdreader(&fallback);
  if (!fallback.open_track_iterator) return NULL;
  inner = fallback.open_track_iterator(path, track, iterator);
  if (inner) return rb_wrap_default(inner, fallback);

  /* Renamed .cue fallback: try sibling <stem>.bin, <stem>.img, <stem>.iso. */
  if (rb_has_extension(path, "cue") && rb_is_special_or_first_track(track)) {
    const char *dot = strrchr(path, '.');
    if (dot) {
      static const char *const exts[] = {".bin", ".img", ".iso"};
      const size_t stem_len = (size_t)(dot - path);
      char candidate[PATH_MAX], resolved[PATH_MAX];
      for (size_t i = 0; i < sizeof(exts) / sizeof(exts[0]); ++i) {
        if (stem_len + 5 > sizeof(candidate)) continue;
        memcpy(candidate, path, stem_len);
        memcpy(candidate + stem_len, exts[i], 5);
        if (rb_resolve_path_ci(candidate, resolved, sizeof(resolved))) {
          inner = fallback.open_track_iterator(resolved, track, iterator);
          if (inner) return rb_wrap_default(inner, fallback);
        }
      }
    }
  }
  return NULL;
}

/* Only used by callers without an iterator; rcheevos prefers the iterator form. */
static void *rb_open_track(const char *path, uint32_t track) {
  return rb_open_track_iterator(path, track, NULL);
}

static size_t rb_read_sector(void *handle, uint32_t sector, void *buffer, size_t requested_bytes) {
  rb_disc_track_t *track = (rb_disc_track_t *)handle;
  if (!track || !buffer) return 0;
  switch (track->kind) {
    case RB_TRACK_DEFAULT:
      return track->fallback.read_sector ? track->fallback.read_sector(track->inner, sector, buffer, requested_bytes) : 0;
    case RB_TRACK_CHD:
      return rb_chd_read(track, sector, (uint8_t *)buffer, requested_bytes);
    case RB_TRACK_CSO:
      return rb_cso_read(track, sector, (uint8_t *)buffer, requested_bytes);
    case RB_TRACK_PBP:
      return rb_pbp_read(track, sector, (uint8_t *)buffer, requested_bytes);
    case RB_TRACK_CCD:
      return rb_ccd_read(track, sector, (uint8_t *)buffer, requested_bytes);
    default:
      return 0;
  }
}

static void rb_close_track(void *handle) {
  rb_close((rb_disc_track_t *)handle);
}

static uint32_t rb_first_track_sector(void *handle) {
  rb_disc_track_t *track = (rb_disc_track_t *)handle;
  if (!track) return 0;
  if (track->kind == RB_TRACK_DEFAULT)
    return track->fallback.first_track_sector ? track->fallback.first_track_sector(track->inner) : 0;
  if (track->kind == RB_TRACK_CHD) return track->lba_start + track->pregap_stored;
  if (track->kind == RB_TRACK_CCD) return track->lba_start;
  return 0;
}

void rb_hash_install_disc_reader(rc_hash_callbacks_t *callbacks) {
  if (!callbacks) return;
  /* rc_hash_merge_callbacks replaces all five filereader callbacks when open != NULL. */
  callbacks->filereader.open = rb_filereader_open;
  callbacks->filereader.seek = rb_filereader_seek;
  callbacks->filereader.tell = rb_filereader_tell;
  callbacks->filereader.read = rb_filereader_read;
  callbacks->filereader.close = rb_filereader_close;
  /* open_track must be set too: rcheevos only merges a cdreader that has it. */
  callbacks->cdreader.open_track = rb_open_track;
  callbacks->cdreader.read_sector = rb_read_sector;
  callbacks->cdreader.close_track = rb_close_track;
  callbacks->cdreader.first_track_sector = rb_first_track_sector;
  callbacks->cdreader.open_track_iterator = rb_open_track_iterator;
}

int rb_hash_generate_for_file(char hash[33], uint32_t console_id, const char *path) {
  rc_hash_iterator_t iterator;
  char resolved_playlist[PATH_MAX];
  const char *target = path;
  int result;
  if (!hash) return 0;
  hash[0] = '\0';
  if (!path || !*path) return 0;
  if (rb_hash_resolve_playlist(path, resolved_playlist, sizeof(resolved_playlist))) {
    target = resolved_playlist;
  }
  rc_hash_initialize_iterator(&iterator, target, NULL, 0);
  rb_hash_install_disc_reader(&iterator.callbacks);
  result = console_id ? rc_hash_generate(hash, console_id, &iterator) : rc_hash_iterate(hash, &iterator);
  rc_hash_destroy_iterator(&iterator);
  if (!result) hash[0] = '\0';
  return result;
}
