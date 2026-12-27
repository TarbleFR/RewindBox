// RetroAchievements game identification for disc images rcheevos cannot read
// by itself (NEOSTATION_RA_DISC_READER_V1).
//
// rcheevos' default CD reader understands .cue/.bin, .gdi and raw .iso only.
// A .chd (MAME compressed disc) or .cso (compressed PSP ISO) was hashed as if
// it were a raw image, so the game was never recognized. This reader decodes
// both with the pinned libchdr (ThirdParty/libchdr) and zlib, and hands every
// other path to rcheevos' own default reader unchanged.
//
// The same callbacks serve the in-game client and the library, so both
// compute exactly the same hash for the same file.

#ifndef RB_DISC_HASH_READER_H
#define RB_DISC_HASH_READER_H

#include <stddef.h>
#include <stdint.h>

#include "rc_hash.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Fills [callbacks->cdreader] with the CHD/CSO/ZSO/PBP/CCD-aware reader and
/// [callbacks->filereader] with a case-insensitive fallback for APFS.
/// Thread-safe: the reader keeps no global state.
void rb_hash_install_disc_reader(rc_hash_callbacks_t *callbacks);

/// Resolves the first disc path referenced by an `.m3u` playlist into [out].
/// Strips a UTF-8 BOM, skips empty lines and `#` comments, drops optional
/// `|label` suffixes, converts Windows backslashes, resolves relative paths
/// against the playlist directory, and performs a case-insensitive filename
/// lookup when the exact path does not exist. Returns non-zero if resolved.
int rb_hash_resolve_playlist(const char *path, char *out, size_t out_size);

/// Computes the RetroAchievements hash of [path] for [console_id] with the
/// same algorithm and reader as the in-game client. A console id of 0 lets
/// rcheevos pick from the file extension. Returns non-zero on success.
int rb_hash_generate_for_file(char hash[33], uint32_t console_id, const char *path);

#ifdef __cplusplus
}
#endif

#endif
