"""Execute real IOS IP/socket entry points; offline must dispatch no DNS/socket work."""
import argparse
import re
import shutil
import subprocess
import tempfile
from pathlib import Path


def function(source, signature):
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2]



def check_session_network_config(root):
    header = (root / 'Source/Core/Core/IOS/Network/NCD/WiiNetConfig.h').read_text()
    source = (root / 'Source/Core/Core/IOS/Network/NCD/WiiNetConfig.cpp').read_text()
    program = r'''
#include <cassert>
#include <cstring>
#include <array>
#include <string>
#include "Common/CommonTypes.h"
bool online=false;
unsigned profiles=0;
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() { return online; }
extern "C" void neostation_dolphin_wiimmfi_observe(s32 event) {
  assert(event==8 && online); ++profiles;
}
'''
    # Use the real packed config layout. Expose its data only to this fixture.
    program += header.replace('#pragma once', '').replace('private:', 'public:')
    program += r'''
namespace Memory {
class MemoryManager {
public:
  mutable std::string data;
  void CopyToEmu(u32 address,const void* source,size_t length) {
    assert(address==16); data.assign(static_cast<const char*>(source),length);
  }
};
}
namespace IOS::HLE::FS {
enum class Mode { ReadWrite };
struct Modes { Mode a,b,c; };
class FileSystem {
public:
  unsigned deletes=0, writes=0;
  void Delete(int,int,const std::string&) { ++deletes; }
  void CreateFullPath(int,int,const std::string&,int,Modes) {}
  FileSystem* CreateAndOpenFile(int,int,const std::string&,Modes) { return this; }
  template<typename T> bool Write(const T*,int) { ++writes; return true; }
};
}
#define ERROR_LOG_FMT(...) (void)0
namespace IOS::HLE::Net {
constexpr int PID_NCD=0;
static const std::string CONFIG_PATH="fixture";
WiiNetConfig::WiiNetConfig() = default;
'''
    for signature in ('void WiiNetConfig::WriteToMem(', 'void WiiNetConfig::WriteConfig(',
                      'void WiiNetConfig::ResetConfig('):
        program += function(source, signature) + '\n'
    program += '}\n'
    program += r'''
int main() {
  using namespace IOS::HLE::Net;
  WiiNetConfig config;
  auto& original=config.m_data;
  std::memset(&original,0xa5,sizeof original); // Old Wi-Fi / proxy / static IP profile
  original.connType=WiiNetConfig::ConfigData::IF_WIFI;
  const auto backup=original;
  Memory::MemoryManager memory;
  IOS::HLE::FS::FileSystem disk;
  for (unsigned i=0;i<100;++i) {
    online=false; config.WriteToMem(memory,16);
    assert(memory.data.size()==sizeof original &&
           std::memcmp(memory.data.data(),&backup,sizeof backup)==0);
    online=true; config.WriteToMem(memory,16);
    WiiNetConfig::ConfigData expected{};
    expected.version=original.version;
    expected.linkTimeout=original.linkTimeout;
    expected.nwc24Permission=original.nwc24Permission;
    expected.connType=WiiNetConfig::ConfigData::IF_WIRED;
    expected.connection[0].flags=ConnectionSettings::WIRED_IF | ConnectionSettings::DNS_DHCP |
        ConnectionSettings::IP_DHCP | ConnectionSettings::CONNECTION_SELECTED |
        ConnectionSettings::CONNECTION_TEST_OK;
    assert(memory.data.size()==sizeof expected &&
           std::memcmp(memory.data.data(),&expected,sizeof expected)==0);
    assert(std::memcmp(&original,&backup,sizeof backup)==0);
    config.WriteConfig(&disk);
    assert(!disk.writes && !disk.deletes);
    assert(profiles==i+1);
  }
  config.ResetConfig(&disk);
  assert(!disk.writes && !disk.deletes);
  online=false;
  config.ResetConfig(&disk);
  assert(disk.writes==1 && disk.deletes==1);
}
'''
    with tempfile.TemporaryDirectory() as temp:
        cpp=Path(temp)/'network_config.cpp'
        cpp.write_text(program)
        binary=Path(temp)/'network_config'
        compiler=shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler,'-std=c++20','-Wall','-Wextra','-Werror','-DIPHONEOS',
                        '-I',str(root/'Source/Core'),str(cpp),'-o',str(binary)],check=True)
        subprocess.run([str(binary)],check=True)
    print('PASS: real Wii network config, session-only DHCP, 100 offline/online cycles and guest writes/reset stay in memory')

def check_endpoint_roles():
    """Run the shipped endpoint classifier: roles and steps only, no names out."""
    core = (Path(__file__).resolve().parents[1] /
            'packages/dolphin_internal_bridge/core/NeoStationWiimmfi.inc').read_text()
    begin = core.index('// WIIMMFI_ENDPOINT_ROLES_BEGIN')
    block = core[begin:core.index('// WIIMMFI_ENDPOINT_ROLES_END', begin)]
    program = r"""
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <string>
#include <string_view>
bool online=true;
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() { return online; }
std::array<std::atomic<uint32_t>, 9> g_wiimmfi_network_events{};
extern "C" void neostation_dolphin_wiimmfi_observe(int32_t event) {
  if (online) g_wiimmfi_network_events[event].fetch_add(1);
}
""" + block
    for signature in ('void neostation_dolphin_wiimmfi_observe_lookup(',
                      'void neostation_dolphin_wiimmfi_observe_connect(',
                      'void neostation_dolphin_wiimmfi_observe_transfer(',
                      'void neostation_dolphin_wiimmfi_observe_socket_failure('):
        program += function(core, 'extern "C" ' + signature) + '\n'
    program += r"""
int role(const char* host, int expected_provider) {
  int32_t provider=-1;
  const int32_t result=DOLWiimmfiHostRole(host,&provider);
  assert(provider==expected_provider);
  return result;
}
uint32_t count(int32_t r, int32_t metric) {
  return g_wiimmfi_role_events[r*kWiimmfiMetricCount+metric].load();
}
int main() {
  // Public service names only: a trailing dot and case are normalized.
  assert(role("NASWII.wiimmfi.de.",0)==kWiimmfiRoleAuthentication);
  assert(role("main.nas.wiimmfi.de",0)==kWiimmfiRoleAuthentication);
  assert(role("gpcm.gs.wiimmfi.de",0)==kWiimmfiRoleProfile);
  assert(role("gpsp.gs.wiimmfi.de",0)==kWiimmfiRoleSearch);
  assert(role("mariokartwii.available.gs.wiimmfi.de",0)==kWiimmfiRolePresence);
  assert(role("mariokartwii.master.gs.wiimmfi.de",0)==kWiimmfiRolePresence);
  assert(role("mariokartwii.natneg2.gs.wiimmfi.de",0)==kWiimmfiRoleNatNegotiation);
  assert(role("mariokartwii.ms19.gs.wiimmfi.de",0)==kWiimmfiRoleBrowser);
  assert(role("gamestats2.gs.wiimmfi.de",0)==kWiimmfiRoleStatistics);
  assert(role("mariokartwii.sake.gs.wiimmfi.de",0)==kWiimmfiRoleStorage);
  assert(role("wiimmfi.de",0)==kWiimmfiRoleOtherServer);
  assert(role("conntest.nintendowifi.net",1)==kWiimmfiRoleConnectionTest);
  assert(role("naswii.nintendowifi.net",1)==kWiimmfiRoleAuthentication);
  assert(role("gpcm.gs.gamespy.com",1)==kWiimmfiRoleProfile);
  assert(role("notwiimmfi.de",2)==kWiimmfiRoleOtherServer);
  assert(role("msx.example.org",2)==kWiimmfiRoleOtherServer);
  assert(role("",2)==kWiimmfiRoleNone && role(nullptr,2)==kWiimmfiRoleNone);
  const uint32_t nas=0x0100000a, profile=0x0200000a, peer=0x0300000a;
  for (int cycle=0; cycle<100; ++cycle) {
    DOLWiimmfiResetEndpoints();
    for (auto& counter : g_wiimmfi_network_events) counter=0;
    online=false;
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_connect(40,nas,80,true,0);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,64);
    for (int step=0; step<6; ++step) assert(DOLWiimmfiStepState(step)==0);
    assert(!g_wiimmfi_endpoint_cursor && !g_wiimmfi_socket_cursor);
    online=true;
    // A failed Wiimmfi lookup with no success is a DNS failure step.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",nullptr,0);
    assert(DOLWiimmfiStepState(1)==3 && DOLWiimmfiStepState(2)==3);
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_lookup("conntest.nintendowifi.net",&nas,1);
    assert(DOLWiimmfiStepState(1)==2 && g_wiimmfi_lookup_events[2]==0);
    // The newest lookup names an address shared by several HTTP services.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_connect(40,nas,80,true,1);
    assert(DOLWiimmfiStepState(2)==1);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,true,300);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,0);
    assert(DOLWiimmfiStepState(2)==1);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,512);
    assert(DOLWiimmfiStepState(2)==2 && count(kWiimmfiRoleAuthentication,kWiimmfiMetricReceived)==1);
    // Fixed GameSpy ports identify services even by address literal.
    neostation_dolphin_wiimmfi_observe_connect(41,profile,29900,true,2);
    assert(DOLWiimmfiStepState(3)==3);
    neostation_dolphin_wiimmfi_observe_connect(41,profile,29900,true,0);
    neostation_dolphin_wiimmfi_observe_transfer(41,0,0,true,false,96);
    assert(DOLWiimmfiStepState(3)==2);
    neostation_dolphin_wiimmfi_observe_socket_failure(41);
    assert(DOLWiimmfiStepState(3)==2);
    neostation_dolphin_wiimmfi_observe_transfer(42,profile,27901,false,true,20);
    assert(DOLWiimmfiStepState(4)==1);
    neostation_dolphin_wiimmfi_observe_transfer(42,profile,27901,false,false,20);
    assert(DOLWiimmfiStepState(4)==2);
    // Datagrams to an address no lookup produced are another player.
    neostation_dolphin_wiimmfi_observe_transfer(42,peer,51234,false,true,40);
    assert(DOLWiimmfiStepState(5)==1);
    neostation_dolphin_wiimmfi_observe_transfer(42,peer,51234,false,false,40);
    assert(DOLWiimmfiStepState(5)==2);
    neostation_dolphin_wiimmfi_observe_transfer(43,peer,80,true,true,40);
    assert(count(kWiimmfiRoleOtherServer,kWiimmfiMetricSent)==1 && DOLWiimmfiStepState(5)==2);
    // The original Nintendo/GameSpy domains reveal an image not patched for Wiimmfi.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.nintendowifi.net",nullptr,0);
    assert(g_wiimmfi_lookup_events[3]==1);
    assert(g_wiimmfi_network_events[0]==3 && g_wiimmfi_network_events[1]==2);
  }
  // A reused descriptor takes its new role; the bounded table recycles slots.
  DOLWiimmfiResetEndpoints();
  for (int fd=100; fd<140; ++fd) DOLWiimmfiRememberSocket(fd,kWiimmfiRoleStorage);
  assert(DOLWiimmfiSocketRole(139)==kWiimmfiRoleStorage && DOLWiimmfiSocketRole(100)==kWiimmfiRoleNone);
  DOLWiimmfiRememberSocket(139,kWiimmfiRoleProfile);
  assert(DOLWiimmfiSocketRole(139)==kWiimmfiRoleProfile);
}
"""
    with tempfile.TemporaryDirectory() as temp:
        cpp = Path(temp) / 'roles.cpp'
        cpp.write_text(program)
        binary = Path(temp) / 'roles'
        compiler = shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)],
                       check=True)
        subprocess.run([str(binary)], check=True)
    print('PASS: shipped endpoint roles, steps and offline no-op x100; names and addresses stay unexported')


def check_patch_engine():
    """Run RewindBox's shipped Wiimmfi patcher on synthetic Mario Kart Wii files.

    No game data: each region's main.dol is rebuilt from the shipped layout
    with filler bytes and the original strings at the shipped offsets, and its
    section hashes are computed here. The shipped tables are also checked
    against addresses the Priiloader patch of Leseratte (a Wiimmfi developer)
    writes, an independent source of the same patch.
    """
    core = (Path(__file__).resolve().parents[1] /
            'packages/dolphin_internal_bridge/core/NeoStationWiimmfiPatch.inc').read_text()
    begin = core.index('// WIIMMFI_PATCH_ENGINE_BEGIN')
    block = core[begin:core.index('// WIIMMFI_PATCH_ENGINE_END', begin)]
    program = r"""
#include <algorithm>
#include <array>
#include <cassert>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <iterator>
#include <string>
#include <string_view>
#include <vector>
""" + block + r"""
// Plain SHA-1 (FIPS 180-1) for the synthetic sections.
std::array<uint8_t, 20> Sha1(const uint8_t* data, size_t size) {
  uint32_t h[5] = {0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0};
  std::vector<uint8_t> m(data, data + size);
  m.push_back(0x80);
  while (m.size() % 64 != 56) m.push_back(0);
  const uint64_t bits = uint64_t(size) * 8;
  for (int i = 7; i >= 0; --i) m.push_back(uint8_t(bits >> (8 * i)));
  const auto rol = [](uint32_t v, int n) { return (v << n) | (v >> (32 - n)); };
  for (size_t chunk = 0; chunk < m.size(); chunk += 64) {
    uint32_t w[80];
    for (int i = 0; i < 16; ++i)
      w[i] = uint32_t(m[chunk + 4 * i]) << 24 | uint32_t(m[chunk + 4 * i + 1]) << 16 |
             uint32_t(m[chunk + 4 * i + 2]) << 8 | m[chunk + 4 * i + 3];
    for (int i = 16; i < 80; ++i) w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; ++i) {
      const uint32_t f = i < 20 ? (b & c) | (~b & d) : i < 40 ? b ^ c ^ d
                       : i < 60 ? (b & c) | (b & d) | (c & d) : b ^ c ^ d;
      const uint32_t k = i < 20 ? 0x5a827999 : i < 40 ? 0x6ed9eba1 : i < 60 ? 0x8f1bbcdc : 0xca62c1d6;
      const uint32_t t = rol(a, 5) + f + e + k + w[i];
      e = d; d = c; c = rol(b, 30); b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
  }
  std::array<uint8_t, 20> out{};
  for (int i = 0; i < 20; ++i) out[i] = uint8_t(h[i / 4] >> (24 - 8 * (i % 4)));
  return out;
}
uint32_t Target(uint32_t from, uint32_t instruction) {
  assert((instruction & 0xfc000003u) == 0x48000000u);
  uint32_t offset = instruction & 0x03fffffcu;
  if (offset & 0x02000000u) offset |= 0xfc000000u;
  return from + offset;
}
uint32_t AddressOf(const WiimmfiPatchRegion& r, uint32_t offset) {
  for (const auto& s : r.sections)
    if (s[2] && offset >= s[0] && offset < s[0] + s[2]) return s[1] + (offset - s[0]);
  return 0;
}
bool Holds(const std::vector<uint8_t>& d, uint32_t offset, std::string_view text, size_t span) {
  for (size_t i = 0; i < span; ++i)
    if (d[offset + i] != (i < text.size() ? uint8_t(text[i]) : 0)) return false;
  return true;
}
struct Expected { char id; uint32_t login, https, hooks[2], store; };
// The probe's answers, as the bridge (DOLWiimmfiPatchProbe) and Dart read them.
static_assert(kWiimmfiPatchOriginal == 1 && kWiimmfiPatchAlreadyWiimmfi == 2 &&
              kWiimmfiPatchUnsupported == 0 && kWiimmfiPatchUnreadable == -1 &&
              kWiimmfiPatchModified == -2 && kWiimmfiPatchFailed == -3 && kWiimmfiPatchApplied == 3);
int main() {
  // Independent facts: login URLs, kept "https://", hooks and store per region.
  const Expected expected[] = {
    {'P', 0x8027a400, 0x802a1468, {0x800ee3a0, 0x801d4efc}, 0x800ecaac},
    {'E', 0x802760c0, 0x8029d128, {0x800ee300, 0x801d4e5c}, 0x800eca0c},
    {'J', 0x80279da0, 0x802a0e08, {0x800ee2c0, 0x801d4e1c}, 0x800ec9cc},
    {'K', 0x802682b0, 0x8028f470, {0x800ee418, 0x801d5258}, 0x800ecb24},
  };
  assert(WiimmfiPatchRegionFor("RMCP01") == &kWiimmfiRegionPal);
  assert(WiimmfiPatchRegionFor("RMCK01") == &kWiimmfiRegionKor);
  assert(!WiimmfiPatchRegionFor("RMCX01") && !WiimmfiPatchRegionFor("RSBE01") && !WiimmfiPatchRegionFor("RMCP"));
  const WiimmfiPatchRegion& pal = kWiimmfiRegionPal;
  for (size_t index = 0; index < std::size(kWiimmfiPatchRegions); ++index) {
    const WiimmfiPatchRegion& shipped = *kWiimmfiPatchRegions[index];
    const Expected& e = expected[index];
    assert(shipped.letter == e.id && shipped.store_address == e.store);
    assert(shipped.hooks[0] == e.hooks[0] && shipped.hooks[1] == e.hooks[1]);
    // The update code differs from PAL only in its region addresses.
    size_t differences = 0;
    for (int i = 0; i < 64; ++i) differences += shipped.code[i] != pal.code[i];
    assert(differences == (e.id == 'P' ? 0u : e.id == 'K' ? 9u : 3u));
    assert(shipped.code[19] == 0 && shipped.code[63] == 0);
    for (int i = 2; i < 7; ++i) assert(shipped.sections[i][2] == 0);  // T2-T6 free
    // Rebuild a main.dol with the shipped layout; filler, then the strings.
    size_t end = 0x100;
    for (const auto& s : shipped.sections) if (s[2]) end = std::max<size_t>(end, s[0] + s[2]);
    std::vector<uint8_t> dol(end);
    for (size_t i = 0x100; i < end; ++i) dol[i] = uint8_t((i * 2654435761u) >> 13);
    for (size_t i = 0; i < 18; ++i) {
      WiimmfiWrite32(dol, i * 4, shipped.sections[i][0]);
      WiimmfiWrite32(dol, 0x48 + i * 4, shipped.sections[i][1]);
      WiimmfiWrite32(dol, 0x90 + i * 4, shipped.sections[i][2]);
    }
    WiimmfiWrite32(dol, 0xd8, shipped.bss[0]);
    WiimmfiWrite32(dol, 0xdc, shipped.bss[1]);
    WiimmfiWrite32(dol, 0xe0, shipped.entry);
    size_t rel_end = 0, dol_sites = 0, login = 0, kept = 0;
    for (size_t i = 0; i < shipped.site_count; ++i) {
      const WiimmfiPatchSite& site = shipped.sites[i];
      const std::string original = WiimmfiSiteOriginal(site);
      assert(original.size() == site.length);
      assert(WiimmfiSiteReplacement(site, shipped.letter).size() <= site.length);
      if (site.flags & 1) {
        ++dol_sites;
        const uint32_t address = AddressOf(shipped, site.offset);
        assert(address && AddressOf(shipped, site.offset + site.length) == address + site.length);
        std::copy(original.begin(), original.end(), dol.begin() + site.offset);
        dol[site.offset + site.length] = 0;
        if (site.flags & 4) {
          ++login;
          assert(address == e.login + (site.server == 3 ? 0 : site.server == 1 ? 0x28 : 0x4c));
        }
        if ((site.flags & 8) && (address == e.https || address == e.https + 0xe20)) ++kept;
      } else {
        rel_end = std::max<size_t>(rel_end, site.offset + site.length + 1);
      }
    }
    assert(login == 3 && kept == 2 && dol_sites > 30);
    size_t second = 0, id = 0, store = 0, hook0 = 0, hook1 = 0;
    assert(WiimmfiDolOffset(shipped, shipped.second_host, 4, &second));
    assert(WiimmfiDolOffset(shipped, shipped.id_address, kWiimmfiIdSize, &id));
    assert(WiimmfiDolOffset(shipped, shipped.store_address, 4, &store));
    assert(WiimmfiDolOffset(shipped, shipped.hooks[0], 4, &hook0));
    assert(WiimmfiDolOffset(shipped, shipped.hooks[1], 4, &hook1));
    WiimmfiWrite32(dol, second, shipped.second_host_original);
    WiimmfiPatchRegion region = shipped;  // the synthetic sections' own hashes
    for (size_t i = 0; i < 18; ++i)
      if (region.sections[i][2]) {
        const auto digest = Sha1(dol.data() + region.sections[i][0], region.sections[i][2]);
        std::copy(digest.begin(), digest.end(), region.sha1[i]);
      }
    // The shipped hashes are not the synthetic ones: refused, input untouched.
    std::vector<uint8_t> untouched = dol;
    assert(WiimmfiPatchDol(untouched, shipped, Sha1) == kWiimmfiPatchModified && untouched == dol);
    // One changed byte anywhere in a section, a URL or the header: refused.
    size_t url = 0;
    for (size_t i = 0; i < shipped.site_count && !url; ++i)
      if (shipped.sites[i].flags & 1) url = shipped.sites[i].offset + 2;
    for (const size_t offset : {size_t{0x100}, end - 1, url, size_t{0xdc}}) {
      assert(offset < dol.size());
      std::vector<uint8_t> changed = dol;
      changed[offset] ^= 1;
      const std::vector<uint8_t> before = changed;
      assert(WiimmfiPatchDol(changed, region, Sha1) == kWiimmfiPatchModified && changed == before);
    }
    std::vector<uint8_t> patched = dol;
    assert(WiimmfiPatchDol(patched, region, Sha1) == kWiimmfiPatchApplied);
    const size_t section = (end + 31) & ~size_t{31};
    assert(patched.size() == section + 256);
    assert(WiimmfiRead32(patched, 8) == section && WiimmfiRead32(patched, 0x50) == 0x80001000 &&
           WiimmfiRead32(patched, 0x98) == 256);
    assert(WiimmfiRead32(patched, second) == 0x60000000);
    assert(Holds(patched, uint32_t(id), "RewindBox Wiimmfi patch r1                ", 42));
    assert(WiimmfiRead32(patched, store) == 0x3bc00000);
    assert(Target(shipped.hooks[0], WiimmfiRead32(patched, hook0)) == 0x80001000);
    assert(Target(shipped.hooks[1], WiimmfiRead32(patched, hook1)) == 0x80001050);
    for (int i = 0; i < 64; ++i) {
      const uint32_t word = WiimmfiRead32(patched, section + 4 * i);
      if (i == 19) assert(Target(0x80001000 + 4 * 19, word) == shipped.hooks[0] + 4);
      else if (i == 63) assert(Target(0x80001000 + 4 * 63, word) == shipped.hooks[1] + 4);
      else assert(word == shipped.code[i]);
    }
    for (size_t i = 0; i < shipped.site_count; ++i) {
      const WiimmfiPatchSite& site = shipped.sites[i];
      if (!(site.flags & 1)) continue;
      assert(Holds(patched, site.offset, WiimmfiSiteReplacement(site, shipped.letter), site.length + 1u));
    }
    const char payload[] = {'h','t','t','p','s',':','/','/','m','a','i','n','.','n','a','s','.',
                            'w','i','i','m','m','f','i','.','d','e','/','p', char(std::tolower(e.id))};
    bool payload_found = false;
    for (size_t i = 0; i < shipped.site_count; ++i)
      if (shipped.sites[i].server == 2 && (shipped.sites[i].flags & 4))
        payload_found = Holds(patched, shipped.sites[i].offset, std::string_view(payload, sizeof(payload)), 31);
    assert(payload_found);
    // Nothing else changed outside the patched places.
    size_t other = 0;
    for (size_t i = 0x100; i < end; ++i) other += patched[i] != dol[i];
    assert(other > 0 && other < 2000);
    // A patched main.dol reads as already prepared for Wiimmfi.
    std::vector<uint8_t> again = patched;
    assert(WiimmfiPatchDol(again, region, Sha1) == kWiimmfiPatchAlreadyWiimmfi && again == patched);
    // StaticR.rel: the original strings at the shipped offsets.
    std::vector<uint8_t> rel(rel_end + 64, 0x5a);
    for (size_t i = 0; i < shipped.site_count; ++i) {
      const WiimmfiPatchSite& site = shipped.sites[i];
      if (site.flags & 1) continue;
      const std::string original = WiimmfiSiteOriginal(site);
      std::copy(original.begin(), original.end(), rel.begin() + site.offset);
      rel[site.offset + site.length] = 0;
    }
    std::vector<uint8_t> rel_patched = rel;
    assert(WiimmfiPatchRel(rel_patched, shipped) == kWiimmfiPatchApplied);
    for (size_t i = 0; i < shipped.site_count; ++i) {
      const WiimmfiPatchSite& site = shipped.sites[i];
      if (site.flags & 1) continue;
      assert(Holds(rel_patched, site.offset, WiimmfiSiteReplacement(site, shipped.letter), site.length + 1u));
      if (site.server == 0) assert(Holds(rel_patched, site.offset, "http", site.length + 1u));
    }
    std::vector<uint8_t> rel_again = rel_patched;
    assert(WiimmfiPatchRel(rel_again, shipped) == kWiimmfiPatchAlreadyWiimmfi && rel_again == rel_patched);
    // wstrt --wc24 keeps the two WC24 URLs: still prepared for Wiimmfi.
    std::vector<uint8_t> wc24 = rel_patched;
    for (size_t i = 0; i < shipped.site_count; ++i) {
      const WiimmfiPatchSite& site = shipped.sites[i];
      if ((site.flags & 1) || !(site.flags & 2)) continue;
      const std::string original = WiimmfiSiteOriginal(site);
      std::fill(wc24.begin() + site.offset, wc24.begin() + site.offset + site.length + 1, 0);
      std::copy(original.begin(), original.end(), wc24.begin() + site.offset);
    }
    assert(WiimmfiPatchRel(wc24, shipped) == kWiimmfiPatchAlreadyWiimmfi);
    // A partly patched or foreign StaticR.rel is refused unchanged.
    std::vector<uint8_t> mixed = rel;
    for (size_t i = 0; i < shipped.site_count; ++i)
      if (!(shipped.sites[i].flags & 1)) { WiimmfiWriteSite(mixed, shipped.sites[i], shipped.letter); break; }
    const std::vector<uint8_t> mixed_before = mixed;
    assert(WiimmfiPatchRel(mixed, shipped) == kWiimmfiPatchModified && mixed == mixed_before);
    std::vector<uint8_t> short_rel(64, 0);
    assert(WiimmfiPatchRel(short_rel, shipped) == kWiimmfiPatchModified);
    assert(WiimmfiPatchClassify(kWiimmfiPatchApplied, kWiimmfiPatchApplied) == kWiimmfiPatchOriginal);
    assert(WiimmfiPatchClassify(kWiimmfiPatchAlreadyWiimmfi, kWiimmfiPatchAlreadyWiimmfi) == kWiimmfiPatchAlreadyWiimmfi);
    assert(WiimmfiPatchClassify(kWiimmfiPatchApplied, kWiimmfiPatchAlreadyWiimmfi) == kWiimmfiPatchModified);
    assert(WiimmfiPatchClassify(kWiimmfiPatchAlreadyWiimmfi, kWiimmfiPatchApplied) == kWiimmfiPatchModified);
  }
}
"""
    with tempfile.TemporaryDirectory() as temp:
        cpp = Path(temp) / 'patch.cpp'
        cpp.write_text(program)
        binary = Path(temp) / 'patch'
        compiler = shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)],
                       check=True)
        subprocess.run([str(binary)], check=True)
    print('PASS: shipped Wiimmfi patcher on synthetic main.dol/StaticR.rel x4 regions; '
          'all-or-nothing, already-patched detection, tables match independent addresses')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--upstream', type=Path, required=True)
    root = parser.parse_args().upstream
    check_session_network_config(root)
    check_endpoint_roles()
    check_patch_engine()
    top = (root / 'Source/Core/Core/IOS/Network/IP/Top.cpp').read_text()
    socket = (root / 'Source/Core/Core/IOS/Network/Socket.cpp').read_text()
    ioctl = function(top, 'std::optional<IPCReply> NetIPTopDevice::IOCtl(')
    ioctlv = function(top, 'std::optional<IPCReply> NetIPTopDevice::IOCtlV(')
    new_socket = function(socket, 's32 WiiSockMan::NewSocket(')
    logger = (root / 'Source/Core/Common/Logging/LogManager.cpp').read_text()
    resolver = function(top, 'IPCReply NetIPTopDevice::HandleGetAddressInfoRequest(')
    hints = resolver[resolver.index('  addrinfo hints'):resolver.index('  // getaddrinfo allows')]
    constants = sorted(set(re.findall(r'case (IOCTL\w+):', ioctl + ioctlv)))
    core = (Path(__file__).resolve().parents[1] /
            'packages/dolphin_internal_bridge/core/NeoStationWiimmfi.inc').read_text()
    policy = function(core, 'extern "C" bool neostation_dolphin_wiimmfi_network_allowed()')
    policy += '\n' + function(core, 'extern "C" bool neostation_dolphin_wiimmfi_network_request()')
    program = r'''
#include <atomic>
#include <optional>
#include <cassert>
#include <cstdint>
#include <array>
#include <string>
#include <vector>
using s32=int32_t;
int host_work=0;
int socket_observations=0;
extern "C" void neostation_dolphin_wiimmfi_observe(s32 event) {
  assert(event==2); ++socket_observations;
}
std::atomic<bool> g_wiimmfi_network_allowed{false};
// Defined with the real counting gate in the policy translation unit.
extern std::atomic<uint32_t> g_wiimmfi_offline_refusals;
extern "C" bool neostation_dolphin_wiimmfi_network_request();
constexpr int SO_ENETUNREACH=28,SO_EAFNOSUPPORT=5,SO_EPROTONOSUPPORT=6,SO_EPROTOTYPE=7;
constexpr int AF_INET=2,AF_INET6=10,IPC_SUCCESS=0,IPC_EACCES=-1;
namespace Core { bool WantsDeterminism() {return false;} }
namespace Common::Log { enum class LogType {IOS_NET}; }
struct IPCReply { int value; explicit IPCReply(int v):value(v){} };
struct Request { int request; template<class... T> void DumpUnknown(T...) const {} };
using IOCtlRequest=Request; using IOCtlVRequest=Request;
int socket(int,int,int) {++host_work;return 43;}
struct WiiSockMan {
  s32 NewSocket(s32,s32,s32);
  int AddSocket(int fd,bool) {assert(fd==43);return fd;}
};
struct addrinfo {
  int ai_flags, ai_family, ai_socktype, ai_protocol, ai_addrlen;
  void *ai_addr, *ai_canonname, *ai_next;
};
struct ResolverVector { unsigned address, size; };
struct ResolverMemory {
  mutable unsigned fields=0;
  unsigned Read_U32(unsigned offset) const { assert(offset<16); ++fields; return offset/4+4; }
};
'''
    program += '''void CheckResolverHints(unsigned size) {
  ResolverMemory memory;
  struct { std::vector<ResolverVector> in_vectors; } request{{{0, 0}, {0, 0}, {0, size}}};
''' + hints + '''
  assert(!hints.ai_addrlen && !hints.ai_addr && !hints.ai_next && !hints.ai_canonname);
  if (size >= 16) {
    assert(hints_valid && memory.fields==4 && hints.ai_flags==4 && hints.ai_family==5 &&
           hints.ai_socktype==6 && hints.ai_protocol==7);
  } else {
    assert(!hints_valid && memory.fields==0);
  }
}
'''
    # Keep the real policy in its own translation unit, like the Core bridge.
    # The logger imports it weakly on Apple; ELF uses the equivalent weak symbol.
    program += r'''
#ifdef __APPLE__
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() __attribute__((weak_import));
#else
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() __attribute__((weak));
#endif
'''
    program += '\nenum { ' + ','.join(constants) + ' };\n'
    handlers = set(re.findall(r'(Handle\w+)\(', ioctl + ioctlv))
    handlers.update(re.findall(r'&NetIPTopDevice::(Handle\w+)', ioctl + ioctlv))
    program += 'struct NetIPTopDevice {\n'
    for name in sorted(handlers):
        program += f'IPCReply {name}(const Request&) {{++host_work;return IPCReply(77);}}\n'
    program += '''
  int GetSystem() const {return 0;} const char* GetDeviceName()const{return "test";}
  template<class F> IPCReply LaunchAsyncTask(F,const Request&) {++host_work;return IPCReply(77);}
  std::optional<IPCReply> IOCtl(const IOCtlRequest&);
  std::optional<IPCReply> IOCtlV(const IOCtlVRequest&);
};
'''
    program += ioctl + '\n' + ioctlv + '\n' + new_socket + '\n'
    program += r'''
using LogLevel=int; using LogType=int;
int log_formats=0, log_writes=0;
constexpr char LOG_LEVEL_TO_CHAR[]="N";
namespace fmt { template<class... T> std::string format(T...) {++log_formats;return "public fixture";} }
struct Listener { void Log(LogLevel,const char*) {++log_writes;} };
struct LogManager {
  struct Entry { bool m_enable=true; };
  Entry m_log[1]; Listener listener;
  std::array<int,1> m_listener_ids{0};
  std::array<Listener*,1> m_listeners{&listener};
  LogLevel GetLogLevel() const {return 0;}
  const char* GetTimestamp()const{return "test";}
  const char* GetShortName(LogType)const{return "test";}
  bool IsEnabled(LogType,LogLevel)const;
  void LogWithFullPath(LogLevel,LogType,const char*,int,const char*);
};
'''
    program += function(logger, 'bool LogManager::IsEnabled(') + '\n'
    program += function(logger, 'void LogManager::LogWithFullPath(') + '\n'
    program += f'constexpr unsigned REFUSED_PER_CYCLE={len(constants) + 1};\n'
    program += 'int main(){NetIPTopDevice top;WiiSockMan sockets;for(unsigned size:{0, 8, 15, 16, 32}) CheckResolverHints(size);\n'
    program += 'for(int cycle=0;cycle<100;++cycle){g_wiimmfi_network_allowed=false;int before=host_work;\n'
    for constant in constants:
        target = 'IOCtlV' if constant.startswith('IOCTLV') else 'IOCtl'
        program += f'assert(top.{target}(Request{{{constant}}})->value==-SO_ENETUNREACH);\n'
    program += '''
  assert(sockets.NewSocket(2,1,0)==-SO_ENETUNREACH);assert(host_work==before);
  assert(socket_observations==cycle);
  // Every refused request is counted: the session can then say why the game
  // reports a network start failure (Mario Kart Wii: error 50130).
  assert(g_wiimmfi_offline_refusals==unsigned(cycle+1)*REFUSED_PER_CYCLE);
  g_wiimmfi_network_allowed=true;
  assert(top.IOCtl(Request{IOCTL_SO_GETHOSTBYNAME})->value==77);
  assert(sockets.NewSocket(2,1,0)==43);assert(host_work==before+2);
  assert(socket_observations==cycle+1);
  assert(sockets.NewSocket(99,1,0)==-SO_EAFNOSUPPORT);
  assert(g_wiimmfi_offline_refusals==unsigned(cycle+1)*REFUSED_PER_CYCLE);
}
  LogManager logger;
  for(int cycle=0;cycle<100;++cycle) {
    g_wiimmfi_network_allowed=true;
    assert(!logger.IsEnabled(0,0));
    logger.LogWithFullPath(0,0,"fixture",1,"public diagnostic");
    assert(log_writes==cycle && log_formats==cycle);
    g_wiimmfi_network_allowed=false;
    assert(logger.IsEnabled(0,0));
    logger.LogWithFullPath(0,0,"fixture",1,"public diagnostic");
    assert(log_writes==cycle+1 && log_formats==cycle+1);
  }
}
'''
    with tempfile.TemporaryDirectory() as temp:
        source = Path(temp) / 'offline.cpp'
        binary = Path(temp) / 'offline'
        source.write_text(program)
        policy_source = Path(temp) / 'policy.cpp'
        policy_source.write_text('#include <atomic>\n#include <cstdint>\n'
                                 'extern std::atomic<bool> g_wiimmfi_network_allowed;\n'
                                 'std::atomic<uint32_t> g_wiimmfi_offline_refusals{0};\n' + policy)
        compiler = shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler, '-std=c++20', '-Werror', '-DIPHONEOS',
                        str(source), str(policy_source), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
    print(f'PASS: real IOS IP/IOCtlV/NewSocket offline gates, {len(constants)} requests x100; zero host work offline, every refusal counted')
    print('PASS: actual logger entry points suppress formatting/listeners online and restore offline x100')
    print('PASS: Wii resolver hints initialize Darwin output-only members and read only the four input fields')


if __name__ == '__main__':
    main()
