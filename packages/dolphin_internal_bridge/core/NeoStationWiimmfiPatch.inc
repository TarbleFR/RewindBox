// SPDX-License-Identifier: GPL-2.0-or-later
// RewindBox's built-in Wiimmfi patcher for Mario Kart Wii (PAL, USA, Japan and
// Korea). At an online launch of an image registered for it, the Core reads
// main.dol and rel/StaticR.rel, patches copies in memory and boots a virtual
// disc built by Dolphin's DirectoryBlob, as a Riivolution boot does. The
// player's image is never written; an offline launch runs the original game.
//
// The patch is the one of `wstrt patch --wiimmfi` (Wiimms SZS Tools 2.42a,
// project/src/lib-staticr.c, Wiimm/wiimms-szs-tools
// 246fdb38d7c2fb3054b8f8528e11dc8f17691750, copyright Dirk Clemens (Wiimm),
// GPL-2.0-or-later), the source of every table below: the server URLs at
// their file offsets, the call to the second NAS host removed, the 42-byte
// patcher field and Wiimm's per-region Wiimmfi update code (one store and two
// inserted code blocks, which fetch the update the server sends at login).
// wstrt installs those blocks through its own loader; here they are a DOL text
// section at 0x80001000 reached by branches, the effect of the same Gecko
// insertions. Nothing is patched unless the DOL header and the SHA-1 of every
// section are the original ones listed by wstrt and every URL is the original
// string. The update the server sends is never stored or redistributed.
#include "Common/Crypto/SHA1.h"
#include "DiscIO/DirectoryBlob.h"
#include "DiscIO/DiscExtractor.h"
#include "DiscIO/DiscUtils.h"
#include "DiscIO/Filesystem.h"
#include "DiscIO/VolumeDisc.h"
#include <array>
#include <variant>

// WIIMMFI_PATCH_ENGINE_BEGIN
constexpr int32_t kWiimmfiPatchFailed = -3;      // the virtual disc could not be built
constexpr int32_t kWiimmfiPatchModified = -2;    // Mario Kart Wii, not the original files
constexpr int32_t kWiimmfiPatchUnreadable = -1;
constexpr int32_t kWiimmfiPatchUnsupported = 0;  // not Mario Kart Wii
constexpr int32_t kWiimmfiPatchOriginal = 1;     // original files: RewindBox can patch them
constexpr int32_t kWiimmfiPatchAlreadyWiimmfi = 2;
constexpr int32_t kWiimmfiPatchApplied = 3;

// Flags of wstrt's str_flags_t: 1 main.dol (else StaticR.rel), 2 WC24 URL
// (patched too, as wstrt does without --wc24), 4 Wiimmfi login, 8 "https://"
// kept. Scheme: 0 none, 1 http, 2 https.
struct WiimmfiPatchSite
{
  uint32_t offset;   // file offset of the string
  uint8_t length;    // length of the original string, terminating NUL excluded
  uint8_t flags;
  uint8_t scheme;
  uint8_t server;    // index into kWiimmfiPatchServers
  const char* param; // path and query after the domain
};

constexpr std::string_view kWiimmfiPatchServers[] = {
    "", "naswii.nintendowifi.net", "naswii.dev.nintendowifi.net",
    "naswii.test.nintendowifi.net", "mariokartwii.race.gs.nintendowifi.net",
    "mariokartwii.sake.gs.nintendowifi.net", "%s.sake.gs.nintendowifi.net",
    "gs.nintendowifi.net"};

struct WiimmfiPatchRegion
{
  char letter;                // fourth character of the game ID
  uint32_t sections[18][3];   // T0-T6 and D0-D10: file offset, address, size
  uint8_t sha1[18][20];       // of each original section
  uint32_t bss[2];            // address, size
  uint32_t entry;
  uint32_t id_address;        // 42-byte patcher field
  uint32_t second_host;       // call to the second NAS host, replaced by nop
  uint32_t second_host_original;
  uint32_t store_address;     // li r30,0 of the update code
  uint32_t hooks[2];          // instructions replaced by a branch to each block
  uint32_t code[64];          // 20 + 44 instructions; 19 and 63 branch back
  const WiimmfiPatchSite* sites;
  size_t site_count;
};

// 0x80001000-0x800012ff: exception vectors no Wii software installs.
constexpr uint32_t kWiimmfiCodeAddress = 0x80001000;
constexpr size_t kWiimmfiIdSize = 42;
constexpr std::string_view kWiimmfiPatcherName = "RewindBox Wiimmfi patch r1";

constexpr WiimmfiPatchSite kWiimmfiSitesPal[] = {
  {0x38aa32,   5, 0, 2, 0, ""},
  {0x38ab4c,   5, 0, 2, 0, ""},
  {0x38a38c,  75, 2, 2, 4, "/raceservice/maindl_%s_%s.ashx"},
  {0x38a458,  78, 2, 2, 4, "/raceservice/messagedl_%s_%s.ashx"},
  {0x38a8f0,  84, 0, 2, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x38a945,  83, 0, 1, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x38a3d8, 100, 0, 2, 5, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0"},
  {0x38a9bc, 117, 0, 0, 7, "/SakeFileServer/ghostupload.aspx?gameid=%d&regionid=%d&courseid=%d&score=%d&pid=%d&playerinfo=%s%s"},
  {0x38aaef,  92, 0, 0, 7, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0&p0=%d&c0=%d&t0=%d"},
  {0x38ac9c,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38ae05,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38af33,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b014,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b109,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b21e,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b330,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x2797f8,   8, 9, 2, 0, ""},
  {0x279808,   8, 9, 2, 0, ""},
  {0x279a78,   8, 9, 2, 0, ""},
  {0x29d568,   8, 9, 2, 0, ""},
  {0x29e388,   8, 9, 2, 0, ""},
  {0x276528,  34, 5, 2, 1, "/ac"},
  {0x2765a8,  34, 1, 2, 1, "/pr"},
  {0x27654c,  38, 5, 2, 2, "/ac"},
  {0x2765cc,  38, 1, 2, 2, "/pr"},
  {0x276500,  39, 5, 2, 3, "/ac"},
  {0x276580,  39, 1, 2, 3, "/pr"},
  {0x275e58,  72, 1, 2, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x275ea4,  62, 1, 2, 6, "/SakeFileServer/upload.aspx"},
  {0x275ee4,  64, 1, 2, 6, "/SakeFileServer/download.aspx"},
  {0x27a1a0,  71, 1, 1, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x2718be,  19, 1, 0, 7, ""},
  {0x272635,  19, 1, 0, 7, ""},
  {0x272651,  19, 1, 0, 7, ""},
  {0x272672,  19, 1, 0, 7, ""},
  {0x272693,  19, 1, 0, 7, ""},
  {0x2726b5,  19, 1, 0, 7, ""},
  {0x2726d7,  19, 1, 0, 7, ""},
  {0x2726f7,  19, 1, 0, 7, ""},
  {0x272717,  19, 1, 0, 7, ""},
  {0x272736,  19, 1, 0, 7, ""},
  {0x272759,  19, 1, 0, 7, ""},
  {0x27277e,  19, 1, 0, 7, ""},
  {0x27279c,  19, 1, 0, 7, ""},
  {0x276e65,  19, 1, 0, 7, ""},
  {0x2775d5,  19, 1, 0, 7, ""},
  {0x277fed,  19, 1, 0, 7, ""},
  {0x27918e,  19, 1, 0, 7, ""},
  {0x279b82,  19, 1, 0, 7, ""},
  {0x279da8,  19, 1, 0, 7, ""},
  {0x279dc4,  19, 1, 0, 7, ""},
  {0x279de0,  19, 1, 0, 7, ""},
  {0x279f30,  19, 1, 0, 7, ""},
  {0x279fb4,  19, 1, 0, 7, ""},
};
constexpr WiimmfiPatchSite kWiimmfiSitesUsa[] = {
  {0x38a3ba,   5, 0, 2, 0, ""},
  {0x38a4d4,   5, 0, 2, 0, ""},
  {0x389d14,  75, 2, 2, 4, "/raceservice/maindl_%s_%s.ashx"},
  {0x389de0,  78, 2, 2, 4, "/raceservice/messagedl_%s_%s.ashx"},
  {0x38a278,  84, 0, 2, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x38a2cd,  83, 0, 1, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x389d60, 100, 0, 2, 5, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0"},
  {0x38a344, 117, 0, 0, 7, "/SakeFileServer/ghostupload.aspx?gameid=%d&regionid=%d&courseid=%d&score=%d&pid=%d&playerinfo=%s%s"},
  {0x38a477,  92, 0, 0, 7, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0&p0=%d&c0=%d&t0=%d"},
  {0x38a604,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a76d,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a89b,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a97c,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38aa71,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38ab86,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38ac98,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x275498,   8, 9, 2, 0, ""},
  {0x2754a8,   8, 9, 2, 0, ""},
  {0x275718,   8, 9, 2, 0, ""},
  {0x299208,   8, 9, 2, 0, ""},
  {0x29a028,   8, 9, 2, 0, ""},
  {0x2721c8,  34, 5, 2, 1, "/ac"},
  {0x272248,  34, 1, 2, 1, "/pr"},
  {0x2721ec,  38, 5, 2, 2, "/ac"},
  {0x27226c,  38, 1, 2, 2, "/pr"},
  {0x2721a0,  39, 5, 2, 3, "/ac"},
  {0x272220,  39, 1, 2, 3, "/pr"},
  {0x271af8,  72, 1, 2, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x271b44,  62, 1, 2, 6, "/SakeFileServer/upload.aspx"},
  {0x271b84,  64, 1, 2, 6, "/SakeFileServer/download.aspx"},
  {0x275e40,  71, 1, 1, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x26d55e,  19, 1, 0, 7, ""},
  {0x26e2d5,  19, 1, 0, 7, ""},
  {0x26e2f1,  19, 1, 0, 7, ""},
  {0x26e312,  19, 1, 0, 7, ""},
  {0x26e333,  19, 1, 0, 7, ""},
  {0x26e355,  19, 1, 0, 7, ""},
  {0x26e377,  19, 1, 0, 7, ""},
  {0x26e397,  19, 1, 0, 7, ""},
  {0x26e3b7,  19, 1, 0, 7, ""},
  {0x26e3d6,  19, 1, 0, 7, ""},
  {0x26e3f9,  19, 1, 0, 7, ""},
  {0x26e41e,  19, 1, 0, 7, ""},
  {0x26e43c,  19, 1, 0, 7, ""},
  {0x272b05,  19, 1, 0, 7, ""},
  {0x273275,  19, 1, 0, 7, ""},
  {0x273c8d,  19, 1, 0, 7, ""},
  {0x274e2e,  19, 1, 0, 7, ""},
  {0x275822,  19, 1, 0, 7, ""},
  {0x275a48,  19, 1, 0, 7, ""},
  {0x275a64,  19, 1, 0, 7, ""},
  {0x275a80,  19, 1, 0, 7, ""},
  {0x275bd0,  19, 1, 0, 7, ""},
  {0x275c54,  19, 1, 0, 7, ""},
};
constexpr WiimmfiPatchSite kWiimmfiSitesJap[] = {
  {0x38a212,   5, 0, 2, 0, ""},
  {0x38a32c,   5, 0, 2, 0, ""},
  {0x389b6c,  75, 2, 2, 4, "/raceservice/maindl_%s_%s.ashx"},
  {0x389c38,  78, 2, 2, 4, "/raceservice/messagedl_%s_%s.ashx"},
  {0x38a0d0,  84, 0, 2, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x38a125,  83, 0, 1, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x389bb8, 100, 0, 2, 5, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0"},
  {0x38a19c, 117, 0, 0, 7, "/SakeFileServer/ghostupload.aspx?gameid=%d&regionid=%d&courseid=%d&score=%d&pid=%d&playerinfo=%s%s"},
  {0x38a2cf,  92, 0, 0, 7, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0&p0=%d&c0=%d&t0=%d"},
  {0x38a47c,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a5e5,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a713,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a7f4,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a8e9,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38a9fe,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38ab10,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x279178,   8, 9, 2, 0, ""},
  {0x279188,   8, 9, 2, 0, ""},
  {0x2793f8,   8, 9, 2, 0, ""},
  {0x29cee8,   8, 9, 2, 0, ""},
  {0x29dd08,   8, 9, 2, 0, ""},
  {0x275ea8,  34, 5, 2, 1, "/ac"},
  {0x275f28,  34, 1, 2, 1, "/pr"},
  {0x275ecc,  38, 5, 2, 2, "/ac"},
  {0x275f4c,  38, 1, 2, 2, "/pr"},
  {0x275e80,  39, 5, 2, 3, "/ac"},
  {0x275f00,  39, 1, 2, 3, "/pr"},
  {0x2757d8,  72, 1, 2, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x275824,  62, 1, 2, 6, "/SakeFileServer/upload.aspx"},
  {0x275864,  64, 1, 2, 6, "/SakeFileServer/download.aspx"},
  {0x279b20,  71, 1, 1, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x27123e,  19, 1, 0, 7, ""},
  {0x271fb5,  19, 1, 0, 7, ""},
  {0x271fd1,  19, 1, 0, 7, ""},
  {0x271ff2,  19, 1, 0, 7, ""},
  {0x272013,  19, 1, 0, 7, ""},
  {0x272035,  19, 1, 0, 7, ""},
  {0x272057,  19, 1, 0, 7, ""},
  {0x272077,  19, 1, 0, 7, ""},
  {0x272097,  19, 1, 0, 7, ""},
  {0x2720b6,  19, 1, 0, 7, ""},
  {0x2720d9,  19, 1, 0, 7, ""},
  {0x2720fe,  19, 1, 0, 7, ""},
  {0x27211c,  19, 1, 0, 7, ""},
  {0x2767e5,  19, 1, 0, 7, ""},
  {0x276f55,  19, 1, 0, 7, ""},
  {0x27796d,  19, 1, 0, 7, ""},
  {0x278b0e,  19, 1, 0, 7, ""},
  {0x279502,  19, 1, 0, 7, ""},
  {0x279728,  19, 1, 0, 7, ""},
  {0x279744,  19, 1, 0, 7, ""},
  {0x279760,  19, 1, 0, 7, ""},
  {0x2798b0,  19, 1, 0, 7, ""},
  {0x279934,  19, 1, 0, 7, ""},
};
constexpr WiimmfiPatchSite kWiimmfiSitesKor[] = {
  {0x38a7a4,  75, 2, 2, 4, "/raceservice/maindl_%s_%s.ashx"},
  {0x38a858,  78, 2, 2, 4, "/raceservice/messagedl_%s_%s.ashx"},
  {0x38ad10,  84, 0, 2, 4, "/RaceService/NintendoRacingService.asmx"},
  {0x38ad65,  89, 0, 2, 4, "/RaceServiceStage/NintendoRacingService.asmx"},
  {0x38a7f0, 100, 0, 2, 5, "/SakeFileServer/ghostdownload.aspx?gameid=1687&region=0"},
  {0x38adcb, 131, 0, 2, 5, "/%s/ghostupload.aspx?gameid=%d&regionid=%d&courseid=%d&score=%d&pid=%d&playerinfo=%s%s"},
  {0x38af0b, 106, 0, 2, 5, "/%s/ghostdownload.aspx?gameid=1687&region=0&p0=%d&c0=%d&t0=%d"},
  {0x38b0dc,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b245,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b373,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b454,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b549,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b65e,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x38b770,  58, 0, 0, 7, "/RaceService/NintendoRacingService.asmx"},
  {0x2676a8,   8, 9, 2, 0, ""},
  {0x2676b8,   8, 9, 2, 0, ""},
  {0x267928,   8, 9, 2, 0, ""},
  {0x28b570,   8, 9, 2, 0, ""},
  {0x28c390,   8, 9, 2, 0, ""},
  {0x2643d8,  34, 5, 2, 1, "/ac"},
  {0x264458,  34, 1, 2, 1, "/pr"},
  {0x2643fc,  38, 5, 2, 2, "/ac"},
  {0x26447c,  38, 1, 2, 2, "/pr"},
  {0x2643b0,  39, 5, 2, 3, "/ac"},
  {0x264430,  39, 1, 2, 3, "/pr"},
  {0x263c38,  72, 1, 2, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x263c84,  62, 1, 2, 6, "/SakeFileServer/upload.aspx"},
  {0x263cc4,  64, 1, 2, 6, "/SakeFileServer/download.aspx"},
  {0x263d08,  75, 1, 2, 6, "/SakeStorageServerDev/StorageServer.asmx"},
  {0x263d54,  65, 1, 2, 6, "/SakeFileServerDev/upload.aspx"},
  {0x263d98,  67, 1, 2, 6, "/SakeFileServerDev/download.aspx"},
  {0x268050,  71, 1, 1, 6, "/SakeStorageServer/StorageServer.asmx"},
  {0x25f69e,  19, 1, 0, 7, ""},
  {0x260415,  19, 1, 0, 7, ""},
  {0x260431,  19, 1, 0, 7, ""},
  {0x260452,  19, 1, 0, 7, ""},
  {0x260473,  19, 1, 0, 7, ""},
  {0x260495,  19, 1, 0, 7, ""},
  {0x2604b7,  19, 1, 0, 7, ""},
  {0x2604d7,  19, 1, 0, 7, ""},
  {0x2604f7,  19, 1, 0, 7, ""},
  {0x260516,  19, 1, 0, 7, ""},
  {0x260539,  19, 1, 0, 7, ""},
  {0x26055e,  19, 1, 0, 7, ""},
  {0x26057c,  19, 1, 0, 7, ""},
  {0x264d15,  19, 1, 0, 7, ""},
  {0x265485,  19, 1, 0, 7, ""},
  {0x265e9d,  19, 1, 0, 7, ""},
  {0x26703e,  19, 1, 0, 7, ""},
  {0x267a32,  19, 1, 0, 7, ""},
  {0x267c58,  19, 1, 0, 7, ""},
  {0x267c74,  19, 1, 0, 7, ""},
  {0x267c90,  19, 1, 0, 7, ""},
  {0x267de0,  19, 1, 0, 7, ""},
  {0x267e64,  19, 1, 0, 7, ""},
};
constexpr WiimmfiPatchRegion kWiimmfiRegionPal = {
  'P',
  {{0x100, 0x80004000, 0x2460}, {0x2560, 0x800072c0, 0x23db20}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x240080, 0x80006460, 0x5c0}, {0x240640, 0x80006a20, 0x8a0}, {0x240ee0, 0x80244de0, 0xc0}, {0x240fa0, 0x80244ea0, 0x20}, {0x240fc0, 0x80244ec0, 0x136c0}, {0x254680, 0x80258580, 0x4bac0}, {0x2a0140, 0x80384c00, 0x13c0}, {0x2a1500, 0x80386fa0, 0x21a0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}},
  {{0x67,0xa0,0xfd,0x48,0x8f,0x9b,0xe2,0xb8,0xa1,0x35,0xed,0x61,0x48,0xe7,0x41,0x0b,0xb6,0x5b,0xdf,0x2f},
   {0x1c,0xbe,0x24,0xaf,0x98,0x6a,0x6e,0x3e,0xbe,0xa1,0x5c,0xc9,0x66,0x49,0xce,0xc7,0x7d,0x73,0x75,0x7b},
   {},
   {},
   {},
   {},
   {},
   {0xc8,0xbf,0xf1,0x5d,0x1d,0x5a,0x05,0x77,0xbc,0xec,0x42,0x05,0xe7,0x11,0x76,0x64,0xa1,0x87,0xfd,0x3d},
   {0x6c,0xe1,0x67,0x91,0x92,0x92,0x44,0x05,0x12,0x12,0x64,0xff,0x57,0x7f,0xae,0x81,0xe5,0xa8,0xf8,0x7a},
   {0xf6,0x7f,0x2b,0x81,0x56,0x65,0x9d,0xac,0xd2,0x56,0xb0,0xcd,0x6c,0xca,0xfd,0x72,0x39,0xe5,0x3d,0x2e},
   {0xeb,0x28,0xbc,0x20,0x23,0x0a,0xce,0xa4,0xc9,0xe0,0x6d,0x67,0xee,0x25,0x20,0x1c,0xa1,0x55,0x39,0x7d},
   {0x4f,0xd6,0xcf,0x0f,0x65,0x76,0xc1,0x23,0x96,0x86,0xc8,0x37,0x1b,0x95,0x93,0x9f,0xba,0x72,0xf6,0xc5},
   {0x4a,0x9a,0x76,0x06,0x69,0x35,0x0b,0xd2,0x54,0xd2,0xbf,0x22,0xac,0xd9,0xf9,0xc8,0x13,0xcf,0x95,0xd8},
   {0xaa,0x9a,0x25,0x46,0xb8,0xd9,0x57,0x5e,0x22,0x6d,0x72,0x2f,0x71,0xff,0x86,0x49,0xc6,0x12,0x2d,0xcf},
   {0x43,0x0d,0x6f,0xd3,0xe0,0x12,0x72,0x2f,0x44,0x5b,0x9e,0xdc,0x92,0x1b,0xe0,0x62,0x8e,0x72,0xe8,0x07},
   {},
   {},
   {}},
  {0x802a4080, 0xe50fc}, 0x800060a4,
  0x80276054, 0x800ed868, 0x480eb86d, 0x800ecaac, {0x800ee3a0, 0x801d4efc},
  {
    0x2c030000, 0x40810040, 0x8061000c, 0x800d9738, 0x2c000002, 0x41820014,
    0x906da14c, 0x38000002, 0x900d9738, 0x48000020, 0x38830003, 0x5484003a,
    0x88a40000, 0x7ca42a14, 0x7c0028ac, 0x7ca803a6, 0x4e800021, 0x3860ffff,
    0x2c030000, 0x00000000, 0x808da14c, 0x28040001, 0x408100a0, 0x9421ff80,
    0x38610020, 0x3c00801d, 0x600024f4, 0x7c0803a6, 0x4e800021, 0x38610020,
    0x808da14c, 0x38a00554, 0x90bc00c4, 0x3c00801d, 0x60002544, 0x7c0803a6,
    0x4e800021, 0x38610020, 0x38810010, 0x3c00801d, 0x600025f8, 0x7c0803a6,
    0x4e800021, 0x48000018, 0x0fff1f07, 0x00e638c9, 0x49fbeffa, 0x79022d3a,
    0x84ab134f, 0x7c6802a6, 0x3881000c, 0x38a00005, 0x7ca903a6, 0x84a30004,
    0x84c40004, 0x7c062800, 0x40820008, 0x4200fff0, 0x7c062800, 0x38210080,
    0x808da14c, 0x41820008, 0x38800000, 0x00000000},
  kWiimmfiSitesPal, std::size(kWiimmfiSitesPal),
};
constexpr WiimmfiPatchRegion kWiimmfiRegionUsa = {
  'E',
  {{0x100, 0x80004000, 0x2460}, {0x2560, 0x800072c0, 0x23da80}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x23ffe0, 0x80006460, 0x5c0}, {0x2405a0, 0x80006a20, 0x8a0}, {0x240e40, 0x80244d40, 0xc0}, {0x240f00, 0x80244e00, 0x20}, {0x240f20, 0x80244e40, 0x13420}, {0x254340, 0x80258260, 0x47aa0}, {0x29bde0, 0x80380880, 0x13c0}, {0x29d1a0, 0x80382c20, 0x21a0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}},
  {{0x5e,0x16,0x94,0x9f,0x50,0x5f,0xc6,0xc3,0x6e,0xca,0x76,0x5b,0x8a,0x07,0x6e,0x23,0x68,0x77,0x84,0x67},
   {0x3a,0x6d,0x28,0xc3,0xdd,0xc8,0x10,0xcc,0xf0,0xb2,0x7f,0xe7,0xd8,0x7d,0x12,0x8f,0x62,0x72,0xd0,0xed},
   {},
   {},
   {},
   {},
   {},
   {0x47,0x6d,0x32,0x6c,0x21,0xaa,0x65,0xf2,0x9e,0x69,0xf9,0xde,0xd2,0xaa,0xb6,0xc2,0x76,0x94,0x19,0x09},
   {0x73,0x5b,0x90,0x85,0x58,0x13,0x3f,0x1e,0x56,0x67,0xeb,0x61,0x3a,0xa9,0xe9,0x13,0xc4,0xd3,0xd5,0x6f},
   {0x4a,0x87,0x49,0xbd,0xa1,0x78,0x9f,0x8c,0x9c,0x9e,0x25,0x6a,0x6b,0xda,0x19,0x7f,0x7f,0xc7,0xf5,0x7f},
   {0xe1,0x05,0x64,0x2d,0x86,0x59,0xc9,0xac,0x76,0xde,0x8c,0x84,0xd0,0x67,0xc6,0x9a,0x37,0x2f,0xd5,0xab},
   {0xbd,0x62,0x9a,0x5e,0x1b,0xda,0xf5,0x46,0xe8,0x04,0xcb,0xa1,0xfa,0xca,0xac,0x38,0xac,0x7a,0xe6,0xaf},
   {0x9b,0x08,0x11,0xf2,0xb5,0xed,0x17,0x69,0x7e,0x4b,0xb3,0xef,0xb4,0x65,0x23,0x78,0x21,0x24,0x27,0xc1},
   {0x98,0x55,0xd3,0xa2,0x15,0x10,0xe6,0xd4,0x78,0xa8,0x40,0x51,0xe5,0x51,0x77,0x04,0x10,0x18,0x29,0x63},
   {0x9b,0x2c,0x27,0x2b,0x6b,0x43,0xff,0xce,0x11,0x05,0x92,0x29,0x42,0x26,0x6f,0x9c,0x59,0xd6,0x55,0xe8},
   {},
   {},
   {}},
  {0x8029fd00, 0xe50fc}, 0x800060a4,
  0x80271d14, 0x800ed7c8, 0x480eb86d, 0x800eca0c, {0x800ee300, 0x801d4e5c},
  {
    0x2c030000, 0x40810040, 0x8061000c, 0x800d9738, 0x2c000002, 0x41820014,
    0x906da14c, 0x38000002, 0x900d9738, 0x48000020, 0x38830003, 0x5484003a,
    0x88a40000, 0x7ca42a14, 0x7c0028ac, 0x7ca803a6, 0x4e800021, 0x3860ffff,
    0x2c030000, 0x00000000, 0x808da14c, 0x28040001, 0x408100a0, 0x9421ff80,
    0x38610020, 0x3c00801d, 0x60002454, 0x7c0803a6, 0x4e800021, 0x38610020,
    0x808da14c, 0x38a00554, 0x90bc00c4, 0x3c00801d, 0x600024a4, 0x7c0803a6,
    0x4e800021, 0x38610020, 0x38810010, 0x3c00801d, 0x60002558, 0x7c0803a6,
    0x4e800021, 0x48000018, 0x0fff1f07, 0x00e638c9, 0x49fbeffa, 0x79022d3a,
    0x84ab134f, 0x7c6802a6, 0x3881000c, 0x38a00005, 0x7ca903a6, 0x84a30004,
    0x84c40004, 0x7c062800, 0x40820008, 0x4200fff0, 0x7c062800, 0x38210080,
    0x808da14c, 0x41820008, 0x38800000, 0x00000000},
  kWiimmfiSitesUsa, std::size(kWiimmfiSitesUsa),
};
constexpr WiimmfiPatchRegion kWiimmfiRegionJap = {
  'J',
  {{0x100, 0x80004000, 0x2460}, {0x2560, 0x800072c0, 0x23da40}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x23ffa0, 0x80006460, 0x5c0}, {0x240560, 0x80006a20, 0x8a0}, {0x240e00, 0x80244d00, 0xc0}, {0x240ec0, 0x80244dc0, 0x20}, {0x240ee0, 0x80244e00, 0x13120}, {0x254000, 0x80257f20, 0x4bac0}, {0x29fac0, 0x80384580, 0x13c0}, {0x2a0e80, 0x80386920, 0x21a0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}},
  {{0xa6,0x86,0x2e,0xbc,0x13,0xdd,0x9e,0x7e,0xfa,0xa9,0x0d,0x49,0x19,0x5f,0x9b,0xe6,0x30,0x19,0x01,0x4e},
   {0x93,0xb4,0x6b,0xbe,0xab,0xf5,0x7d,0x98,0x93,0xf2,0x16,0x07,0x4f,0xc0,0x44,0x82,0x01,0xd1,0x42,0x40},
   {},
   {},
   {},
   {},
   {},
   {0x7f,0xcd,0xe8,0xc8,0x06,0xfb,0x10,0xbc,0x81,0x9c,0xb8,0xbb,0xa0,0x72,0x6a,0xd8,0x75,0xb2,0xb7,0x6a},
   {0x5a,0x2c,0x70,0x39,0x11,0x58,0xa0,0x71,0xc0,0xb9,0x09,0xac,0x3e,0xde,0x55,0x64,0xb0,0x70,0xb7,0x52},
   {0xb4,0x63,0xae,0x32,0x03,0x5d,0xcc,0xa7,0xb0,0x64,0xee,0x4a,0x1c,0x24,0xd3,0x10,0x84,0xd9,0xf7,0xe1},
   {0x40,0x65,0xb7,0x71,0x65,0x6e,0xbc,0x7f,0x04,0x1c,0xe3,0x44,0xb5,0x32,0x42,0x0d,0x43,0x05,0x76,0xa8},
   {0xba,0x43,0xcc,0x17,0x8b,0x01,0x44,0xc0,0x5b,0x38,0x59,0x9d,0xfc,0x2c,0x14,0xcd,0xa6,0x9b,0xc1,0x8a},
   {0x16,0x24,0x5d,0xad,0xb9,0x7f,0xe9,0x5f,0x00,0x7f,0xef,0x6f,0xec,0xf6,0x24,0xe5,0x35,0xc1,0x7c,0x38},
   {0xb7,0x6b,0x13,0x92,0x1c,0xad,0x77,0x78,0x92,0xe8,0xff,0xe4,0x5d,0x45,0xe6,0x1c,0x06,0xb8,0x4d,0xdb},
   {0x4d,0xc4,0xf5,0x81,0x3b,0x8b,0x9e,0x5d,0xc3,0x36,0xfb,0x91,0xa9,0xc0,0x5b,0xd7,0x59,0x11,0xee,0x25},
   {},
   {},
   {}},
  {0x802a3a00, 0xe50fc}, 0x800060a4,
  0x802759f4, 0x800ed788, 0x480eb86d, 0x800ec9cc, {0x800ee2c0, 0x801d4e1c},
  {
    0x2c030000, 0x40810040, 0x8061000c, 0x800d9738, 0x2c000002, 0x41820014,
    0x906da14c, 0x38000002, 0x900d9738, 0x48000020, 0x38830003, 0x5484003a,
    0x88a40000, 0x7ca42a14, 0x7c0028ac, 0x7ca803a6, 0x4e800021, 0x3860ffff,
    0x2c030000, 0x00000000, 0x808da14c, 0x28040001, 0x408100a0, 0x9421ff80,
    0x38610020, 0x3c00801d, 0x60002414, 0x7c0803a6, 0x4e800021, 0x38610020,
    0x808da14c, 0x38a00554, 0x90bc00c4, 0x3c00801d, 0x60002464, 0x7c0803a6,
    0x4e800021, 0x38610020, 0x38810010, 0x3c00801d, 0x60002518, 0x7c0803a6,
    0x4e800021, 0x48000018, 0x0fff1f07, 0x00e638c9, 0x49fbeffa, 0x79022d3a,
    0x84ab134f, 0x7c6802a6, 0x3881000c, 0x38a00005, 0x7ca903a6, 0x84a30004,
    0x84c40004, 0x7c062800, 0x40820008, 0x4200fff0, 0x7c062800, 0x38210080,
    0x808da14c, 0x41820008, 0x38800000, 0x00000000},
  kWiimmfiSitesJap, std::size(kWiimmfiSitesJap),
};
constexpr WiimmfiPatchRegion kWiimmfiRegionKor = {
  'K',
  {{0x100, 0x80004000, 0x2460}, {0x2560, 0x800072c0, 0x23dea0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x240400, 0x80006460, 0x5c0}, {0x2409c0, 0x80006a20, 0x8a0}, {0x241260, 0x80245160, 0xc0}, {0x241320, 0x80245220, 0x20}, {0x241340, 0x80245240, 0x13100}, {0x254440, 0x80258340, 0x39d00}, {0x28e140, 0x80372c00, 0x13e0}, {0x28f520, 0x80374fc0, 0x21a0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}, {0x0, 0x0, 0x0}},
  {{0x8e,0x71,0x21,0xdf,0x02,0x9f,0xff,0x15,0x45,0x5b,0xc9,0x30,0xdd,0xda,0x1a,0x84,0x35,0x41,0xe8,0xc3},
   {0xfc,0xf6,0x28,0x91,0x85,0x47,0x11,0xc3,0x4e,0xac,0x2e,0x61,0x47,0x53,0x5e,0xe1,0x7c,0x3c,0xb8,0xe6},
   {},
   {},
   {},
   {},
   {},
   {0x2d,0x62,0xc1,0xdb,0x2a,0x82,0x64,0x0a,0xa7,0x61,0xdd,0x6d,0xfc,0x4a,0x4d,0x59,0xb4,0x51,0x6c,0x27},
   {0x8b,0x99,0x7f,0x81,0xdf,0x8b,0x0e,0x1d,0x96,0x3e,0xbf,0xe7,0xa3,0xb2,0x0e,0x92,0x7d,0xcc,0x5f,0x5b},
   {0x7f,0xcd,0xfb,0xdd,0x3e,0x2b,0xf4,0xf2,0x35,0xd0,0x4a,0x57,0xcb,0x9a,0xb0,0xa2,0x2a,0x86,0xf0,0xa5},
   {0xcd,0x27,0xcf,0xe9,0xce,0x3f,0x28,0xbc,0x64,0xb3,0xb2,0x05,0x70,0x10,0xaf,0x9a,0x5c,0xe6,0x04,0xf7},
   {0x23,0x8c,0xc9,0x84,0xd1,0x07,0x8a,0x1b,0xc4,0x56,0x1b,0x56,0x30,0xe0,0x1a,0x4d,0xbc,0xa1,0x48,0x0c},
   {0x4a,0x10,0xfb,0x98,0x57,0xb0,0xa5,0x96,0xb7,0xf6,0x92,0x06,0xed,0xf2,0xdf,0x04,0x5e,0x6d,0x63,0x55},
   {0xad,0x8f,0x5f,0x3d,0xf0,0x9d,0xa5,0x26,0x9f,0x71,0xfb,0xeb,0x7b,0x68,0x99,0x72,0x71,0xdc,0x65,0xcc},
   {0xc3,0x04,0xfc,0x7f,0xf8,0x6f,0xf0,0x39,0xa9,0xe7,0xda,0x78,0xf3,0x1b,0xfa,0x41,0x91,0x7d,0xf1,0x3c},
   {},
   {},
   {}},
  {0x80292080, 0xe511c}, 0x800060a4,
  0x80263e34, 0x800ed8e0, 0x480ebb51, 0x800ecb24, {0x800ee418, 0x801d5258},
  {
    0x2c030000, 0x40810040, 0x8061000c, 0x800d9758, 0x2c000002, 0x41820014,
    0x906da16c, 0x38000002, 0x900d9758, 0x48000020, 0x38830003, 0x5484003a,
    0x88a40000, 0x7ca42a14, 0x7c0028ac, 0x7ca803a6, 0x4e800021, 0x3860ffff,
    0x2c030000, 0x00000000, 0x808da16c, 0x28040001, 0x408100a0, 0x9421ff80,
    0x38610020, 0x3c00801d, 0x60002850, 0x7c0803a6, 0x4e800021, 0x38610020,
    0x808da16c, 0x38a00554, 0x90bc00c4, 0x3c00801d, 0x600028a0, 0x7c0803a6,
    0x4e800021, 0x38610020, 0x38810010, 0x3c00801d, 0x60002954, 0x7c0803a6,
    0x4e800021, 0x48000018, 0x0fff1f07, 0x00e638c9, 0x49fbeffa, 0x79022d3a,
    0x84ab134f, 0x7c6802a6, 0x3881000c, 0x38a00005, 0x7ca903a6, 0x84a30004,
    0x84c40004, 0x7c062800, 0x40820008, 0x4200fff0, 0x7c062800, 0x38210080,
    0x808da16c, 0x41820008, 0x38800000, 0x00000000},
  kWiimmfiSitesKor, std::size(kWiimmfiSitesKor),
};

constexpr const WiimmfiPatchRegion* kWiimmfiPatchRegions[] = {
    &kWiimmfiRegionPal, &kWiimmfiRegionUsa, &kWiimmfiRegionJap, &kWiimmfiRegionKor};

inline const WiimmfiPatchRegion* WiimmfiPatchRegionFor(std::string_view game_id)
{
  if (game_id.size() != 6 || game_id.substr(0, 3) != "RMC") return nullptr;
  for (const WiimmfiPatchRegion* region : kWiimmfiPatchRegions)
    if (region->letter == game_id[3]) return region;
  return nullptr;
}

inline uint32_t WiimmfiRead32(const std::vector<uint8_t>& data, size_t offset)
{
  return uint32_t(data[offset]) << 24 | uint32_t(data[offset + 1]) << 16 |
         uint32_t(data[offset + 2]) << 8 | data[offset + 3];
}

inline void WiimmfiWrite32(std::vector<uint8_t>& data, size_t offset, uint32_t value)
{
  for (int i = 0; i < 4; ++i) data[offset + i] = static_cast<uint8_t>(value >> (24 - 8 * i));
}

inline uint32_t WiimmfiBranch(uint32_t from, uint32_t to)
{
  return 0x48000000u | ((to - from) & 0x03fffffcu);
}

inline std::string WiimmfiSiteOriginal(const WiimmfiPatchSite& site)
{
  if (site.server == 0) return site.length == 8 ? "https://" : "https";
  std::string url = site.scheme == 2 ? "https://" : site.scheme == 1 ? "http://" : "";
  url += kWiimmfiPatchServers[site.server];
  return url + site.param;
}

// wstrt --https=domain --domain=wiimmfi.de (PatchHTTPS_HTTP in lib-staticr.c).
inline std::string WiimmfiSiteReplacement(const WiimmfiPatchSite& site, char letter)
{
  if (site.flags & 8) return "https://";
  if (site.flags & 4)
  {
    if (site.server == 1) return "http://naswii.wiimmfi.de/ac";
    if (site.server == 2)
      return std::string("https://main.nas.wiimmfi.de/p") +
             static_cast<char>(std::tolower(static_cast<unsigned char>(letter)));
    if (site.server == 3) return "http://ca.nas.wiimmfi.de/ca";
    return {};
  }
  if (site.server == 0) return site.length == 8 ? "http://" : "http";
  if (site.scheme == 0) return std::string("gs.wiimmfi.de") + site.param;
  const std::string_view domain = kWiimmfiPatchServers[site.server];
  return "http://" + std::string(domain.substr(0, domain.size() - 16)) + "wiimmfi.de" + site.param;
}

// 1: the original string, 2: the Wiimmfi one, 0: anything else. Both are
// padded with NUL up to the original terminator.
inline int WiimmfiSiteState(const std::vector<uint8_t>& data, const WiimmfiPatchSite& site,
                            char letter)
{
  if (site.offset > data.size() || data.size() - site.offset <= site.length) return 0;
  const auto holds = [&](const std::string& text) {
    if (text.size() > site.length) return false;
    for (size_t i = 0; i <= site.length; ++i)
      if (data[site.offset + i] != (i < text.size() ? static_cast<uint8_t>(text[i]) : 0))
        return false;
    return true;
  };
  const std::string replacement = WiimmfiSiteReplacement(site, letter);
  if (replacement.empty() || replacement.size() > site.length) return 0;
  const std::string original = WiimmfiSiteOriginal(site);
  if (original.size() == site.length && holds(original)) return 1;
  return holds(replacement) ? 2 : 0;
}

inline void WiimmfiWriteSite(std::vector<uint8_t>& data, const WiimmfiPatchSite& site, char letter)
{
  const std::string text = WiimmfiSiteReplacement(site, letter);
  for (size_t i = 0; i <= site.length; ++i)
    data[site.offset + i] = i < text.size() ? static_cast<uint8_t>(text[i]) : 0;
}

// Every URL of this file already points to Wiimmfi (an image prepared with the
// official patcher). A kept "https://" reads as original, and wstrt --wc24
// leaves the WC24 URLs; main.dol must also carry the Wiimmfi login.
inline bool WiimmfiPatchAlready(const std::vector<uint8_t>& data, const WiimmfiPatchRegion& region,
                                bool dol)
{
  bool login = false;
  size_t count = 0;
  for (size_t i = 0; i < region.site_count; ++i)
  {
    const WiimmfiPatchSite& site = region.sites[i];
    if (((site.flags & 1) != 0) != dol) continue;
    ++count;
    const int state = WiimmfiSiteState(data, site, region.letter);
    if (state == 2)
      login |= (site.flags & 4) != 0;
    else if (state != 1 || !(site.flags & 10))
      return false;
  }
  return count && (!dol || login);
}

inline bool WiimmfiDolOffset(const WiimmfiPatchRegion& region, uint32_t address, uint32_t size,
                             size_t* offset)
{
  for (const auto& section : region.sections)
  {
    if (section[2] && address >= section[1] && size <= section[2] &&
        address - section[1] <= section[2] - size)
    {
      *offset = section[0] + (address - section[1]);
      return true;
    }
  }
  return false;
}

using WiimmfiSha1 = std::array<uint8_t, 20> (*)(const uint8_t* data, size_t size);

// The header and every section are the original ones of this region.
inline bool WiimmfiDolOriginal(const std::vector<uint8_t>& dol, const WiimmfiPatchRegion& region,
                               WiimmfiSha1 sha1)
{
  if (dol.size() < 0x100) return false;
  size_t end = 0x100;
  for (size_t i = 0; i < 18; ++i)
  {
    const auto& section = region.sections[i];
    if (WiimmfiRead32(dol, i * 4) != section[0] || WiimmfiRead32(dol, 0x48 + i * 4) != section[1] ||
        WiimmfiRead32(dol, 0x90 + i * 4) != section[2])
      return false;
    if (section[2]) end = std::max<size_t>(end, size_t(section[0]) + section[2]);
  }
  if (WiimmfiRead32(dol, 0xd8) != region.bss[0] || WiimmfiRead32(dol, 0xdc) != region.bss[1] ||
      WiimmfiRead32(dol, 0xe0) != region.entry || dol.size() != end)
    return false;
  for (size_t i = 0; i < 18; ++i)
  {
    const auto& section = region.sections[i];
    if (!section[2]) continue;
    const std::array<uint8_t, 20> digest = sha1(dol.data() + section[0], section[2]);
    if (!std::equal(digest.begin(), digest.end(), region.sha1[i])) return false;
  }
  return true;
}

// Patches `dol` and returns kWiimmfiPatchApplied, or leaves it unchanged.
inline int32_t WiimmfiPatchDol(std::vector<uint8_t>& dol, const WiimmfiPatchRegion& region,
                               WiimmfiSha1 sha1)
{
  if (!WiimmfiDolOriginal(dol, region, sha1))
    return WiimmfiPatchAlready(dol, region, true) ? kWiimmfiPatchAlreadyWiimmfi : kWiimmfiPatchModified;
  std::vector<uint8_t> out = dol;
  for (size_t i = 0; i < region.site_count; ++i)
  {
    const WiimmfiPatchSite& site = region.sites[i];
    if (!(site.flags & 1)) continue;
    if (WiimmfiSiteState(out, site, region.letter) != 1) return kWiimmfiPatchModified;
    WiimmfiWriteSite(out, site, region.letter);
  }
  size_t offset = 0;
  if (!WiimmfiDolOffset(region, region.second_host, 4, &offset) ||
      WiimmfiRead32(out, offset) != region.second_host_original)
    return kWiimmfiPatchModified;
  WiimmfiWrite32(out, offset, 0x60000000);
  if (!WiimmfiDolOffset(region, region.id_address, kWiimmfiIdSize, &offset))
    return kWiimmfiPatchModified;
  for (size_t i = 0; i < kWiimmfiIdSize; ++i)
    out[offset + i] = i < kWiimmfiPatcherName.size() ? static_cast<uint8_t>(kWiimmfiPatcherName[i]) : ' ';
  if (!WiimmfiDolOffset(region, region.store_address, 4, &offset)) return kWiimmfiPatchModified;
  WiimmfiWrite32(out, offset, 0x3bc00000);
  // The code goes in text slot T2, free in every original, after the file.
  if (region.code[19] || region.code[63]) return kWiimmfiPatchModified;
  const size_t section = (out.size() + 31) & ~size_t{31};
  constexpr uint32_t code_size = sizeof(WiimmfiPatchRegion::code);
  out.resize(section + code_size, 0);
  for (size_t i = 0; i < 64; ++i) WiimmfiWrite32(out, section + i * 4, region.code[i]);
  constexpr uint32_t starts[2] = {0, 20};
  constexpr uint32_t returns[2] = {19, 63};
  for (int i = 0; i < 2; ++i)
  {
    if (!WiimmfiDolOffset(region, region.hooks[i], 4, &offset)) return kWiimmfiPatchModified;
    WiimmfiWrite32(out, offset, WiimmfiBranch(region.hooks[i], kWiimmfiCodeAddress + starts[i] * 4));
    WiimmfiWrite32(out, section + returns[i] * 4,
                   WiimmfiBranch(kWiimmfiCodeAddress + returns[i] * 4, region.hooks[i] + 4));
  }
  WiimmfiWrite32(out, 2 * 4, static_cast<uint32_t>(section));
  WiimmfiWrite32(out, 0x48 + 2 * 4, kWiimmfiCodeAddress);
  WiimmfiWrite32(out, 0x90 + 2 * 4, code_size);
  dol.swap(out);
  return kWiimmfiPatchApplied;
}

// Patches `rel` (StaticR.rel) and returns kWiimmfiPatchApplied, or leaves it unchanged.
inline int32_t WiimmfiPatchRel(std::vector<uint8_t>& rel, const WiimmfiPatchRegion& region)
{
  std::vector<uint8_t> out = rel;
  size_t count = 0;
  for (size_t i = 0; i < region.site_count; ++i)
  {
    const WiimmfiPatchSite& site = region.sites[i];
    if (site.flags & 1) continue;
    ++count;
    if (WiimmfiSiteState(out, site, region.letter) != 1)
      return WiimmfiPatchAlready(rel, region, false) ? kWiimmfiPatchAlreadyWiimmfi : kWiimmfiPatchModified;
    WiimmfiWriteSite(out, site, region.letter);
  }
  if (!count) return kWiimmfiPatchModified;
  rel.swap(out);
  return kWiimmfiPatchApplied;
}

// Both files patched: the image was original. Both already Wiimmfi: prepared
// with the official patcher. Anything else is a modified game.
inline int32_t WiimmfiPatchClassify(int32_t dol, int32_t rel)
{
  if (dol == kWiimmfiPatchApplied && rel == kWiimmfiPatchApplied) return kWiimmfiPatchOriginal;
  if (dol == kWiimmfiPatchAlreadyWiimmfi && rel == kWiimmfiPatchAlreadyWiimmfi)
    return kWiimmfiPatchAlreadyWiimmfi;
  return kWiimmfiPatchModified;
}
// WIIMMFI_PATCH_ENGINE_END

// g_wiimmfi_patch_requested and g_wiimmfi_patch_state live with the session
// flags of the bridge. Diagnostic field 13: 0 not requested,
// kWiimmfiPatchApplied, or why the patch was refused.

static std::array<uint8_t, 20> DOLWiimmfiSha1(const uint8_t* data, size_t size)
{
  return Common::SHA1::CalculateDigest(data, size);
}

static bool DOLWiimmfiNameIs(const std::string& name, std::string_view expected)
{
  return name.size() == expected.size() &&
         std::equal(name.begin(), name.end(), expected.begin(), [](char a, char b) {
           return std::tolower(static_cast<unsigned char>(a)) == std::tolower(static_cast<unsigned char>(b));
         });
}

// Reads main.dol and rel/StaticR.rel of the game partition and patches the copies.
static int32_t DOLWiimmfiPatchFiles(const DiscIO::VolumeDisc& volume, std::vector<u8>* dol,
                                    std::vector<u8>* rel)
{
  if (volume.GetVolumeType() != DiscIO::Platform::WiiDisc) return kWiimmfiPatchUnsupported;
  const WiimmfiPatchRegion* region = WiimmfiPatchRegionFor(volume.GetGameID());
  if (!region) return kWiimmfiPatchUnsupported;
  const DiscIO::Partition partition = volume.GetGamePartition();
  const std::optional<u64> dol_offset = DiscIO::GetBootDOLOffset(volume, partition);
  const std::optional<u32> dol_size =
      dol_offset ? DiscIO::GetBootDOLSize(volume, partition, *dol_offset) : std::nullopt;
  const DiscIO::FileSystem* file_system = volume.GetFileSystem(partition);
  std::unique_ptr<DiscIO::FileInfo> rel_info;
  if (file_system && file_system->IsValid()) rel_info = file_system->FindFileInfo("rel/StaticR.rel");
  // The originals are a few MiB each.
  if (!dol_size || *dol_size > 0x1000000 || !rel_info || rel_info->IsDirectory() ||
      rel_info->GetSize() > 0x1000000)
    return kWiimmfiPatchUnreadable;
  dol->resize(*dol_size);
  rel->resize(rel_info->GetSize());
  if (!volume.Read(*dol_offset, dol->size(), dol->data(), partition) ||
      DiscIO::ReadFile(volume, partition, rel_info.get(), rel->data(), rel->size()) != rel->size())
    return kWiimmfiPatchUnreadable;
  return WiimmfiPatchClassify(WiimmfiPatchDol(*dol, *region, DOLWiimmfiSha1),
                              WiimmfiPatchRel(*rel, *region));
}

// ABI 8: whether RewindBox can patch this image (kWiimmfiPatchOriginal), it is
// already patched for Wiimmfi, or why not. Reads the image, writes nothing.
extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_patch_probe(const char* game_path)
{
  if (!game_path) return kWiimmfiPatchUnreadable;
  try
  {
    const std::unique_ptr<DiscIO::VolumeDisc> volume = DiscIO::CreateDisc(std::string(game_path));
    if (!volume) return File::Exists(game_path) ? kWiimmfiPatchUnsupported : kWiimmfiPatchUnreadable;
    std::vector<u8> dol, rel;
    return DOLWiimmfiPatchFiles(*volume, &dol, &rel);
  }
  catch (...) { return kWiimmfiPatchUnreadable; }
}

// ABI 8: after neostation_dolphin_wiimmfi_configure(1), the next launch boots
// the patched virtual disc. Each configuration clears the request.
extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_request_patch(int32_t enabled)
{
  if (g_running || g_cleanup_started) return 0;
  if (enabled && !g_wiimmfi_session) return 0;
  g_wiimmfi_patch_requested = enabled != 0;
  return 1;
}

// The online launch of an image registered for this patch boots the patched
// virtual disc or nothing: never the unpatched game online.
static bool DOLWiimmfiPrepareBoot(BootParameters& boot)
{
  g_wiimmfi_patch_state = 0;
  if (!g_wiimmfi_session || !g_wiimmfi_patch_requested.load()) return true;
  int32_t state = kWiimmfiPatchUnreadable;
  try
  {
    auto* disc = std::get_if<BootParameters::Disc>(&boot.parameters);
    std::vector<u8> dol, rel;
    if (disc && disc->volume) state = DOLWiimmfiPatchFiles(*disc->volume, &dol, &rel);
    if (state == kWiimmfiPatchOriginal)
    {
      auto dol_data = std::make_shared<std::vector<u8>>(std::move(dol));
      auto rel_data = std::make_shared<std::vector<u8>>(std::move(rel));
      bool replaced = false;
      auto blob = DiscIO::DirectoryBlobReader::Create(
          std::move(disc->volume), nullptr,
          [&](std::vector<DiscIO::FSTBuilderNode>* fst, DiscIO::FSTBuilderNode* dol_node) {
            dol_node->m_size = dol_data->size();
            dol_node->m_content = std::vector<DiscIO::BuilderContentSource>{
                {0, dol_data->size(), DiscIO::ContentMemory(dol_data)}};
            for (DiscIO::FSTBuilderNode& folder : *fst)
            {
              if (!folder.IsFolder() || !DOLWiimmfiNameIs(folder.m_filename, "rel")) continue;
              for (DiscIO::FSTBuilderNode& file : folder.GetFolderContent())
              {
                if (!file.IsFile() || !DOLWiimmfiNameIs(file.m_filename, "StaticR.rel") ||
                    file.m_size != rel_data->size())
                  continue;
                file.GetFileContent() = std::vector<DiscIO::BuilderContentSource>{
                    {0, rel_data->size(), DiscIO::ContentMemory(rel_data)}};
                replaced = true;
              }
            }
          });
      disc->volume = blob && replaced ? DiscIO::CreateDisc(std::move(blob)) : nullptr;
      state = disc->volume ? kWiimmfiPatchApplied : kWiimmfiPatchFailed;
    }
    else if (state > 0)
    {
      // Not Mario Kart Wii, or already patched: the registration no longer
      // matches this image.
      state = kWiimmfiPatchModified;
    }
  }
  catch (...) { state = kWiimmfiPatchFailed; }
  g_wiimmfi_patch_state = state;
  if (state != kWiimmfiPatchApplied)
  {
    Log("wiimmfi.patch_refused", "RewindBox's Wiimmfi patch could not be applied (state " +
        std::to_string(state) + "); the online launch is cancelled.");
    return false;
  }
  Log("wiimmfi.patch_applied", "main.dol and StaticR.rel patched for Wiimmfi in the virtual disc; the image is unchanged.");
  return true;
}
