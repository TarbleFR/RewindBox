// SPDX-License-Identifier: GPL-2.0-or-later
// Owned C ABI: the frontend never reaches through to Dolphin C++ exports.
#include "DiscIO/NANDImporter.h"
#include "Common/IOFile.h"
#include "Common/SettingsHandler.h"
#include "Common/Version.h"
#include <cctype>
#include <initializer_list>
#include <stdexcept>
#include <string_view>

extern "C" bool neostation_dolphin_wiimmfi_tls_files_valid(const std::string& root);

namespace
{
std::atomic<bool> g_wiimmfi_cancel{false};
std::atomic<int> g_wiimmfi_progress{0}; // reading 0..100, extracting 1000..1100
std::atomic<int32_t> g_wiimmfi_nand_stage{0}; // 1 armed, 2 verified before IOS, negative: refused
std::array<std::atomic<uint32_t>, 9> g_wiimmfi_network_events{};

// WIIMMFI_ENDPOINT_ROLES_BEGIN
// Wii network requests refused because this session is offline. The game then
// reports a network start failure (Mario Kart Wii: error 50130); the session
// can say why instead of leaving a bare code. Reset by each new launch setup.
std::atomic<uint32_t> g_wiimmfi_offline_refusals{0};

// Coarse roles of the game's own Nintendo WFC endpoints. Host names and
// addresses stay in this process; only these roles and counters are exported.
constexpr int32_t kWiimmfiRoleNone = 0;
constexpr int32_t kWiimmfiRoleConnectionTest = 1;
constexpr int32_t kWiimmfiRoleAuthentication = 2;  // NAS: nas/naswii
constexpr int32_t kWiimmfiRoleProfile = 3;         // GameSpy presence and login: gpcm
constexpr int32_t kWiimmfiRoleSearch = 4;          // GameSpy profile search: gpsp
constexpr int32_t kWiimmfiRolePresence = 5;        // QR2 availability and heartbeats
constexpr int32_t kWiimmfiRoleNatNegotiation = 6;
constexpr int32_t kWiimmfiRoleBrowser = 7;         // room/server list
constexpr int32_t kWiimmfiRoleStatistics = 8;
constexpr int32_t kWiimmfiRoleStorage = 9;
constexpr int32_t kWiimmfiRoleOtherServer = 10;
constexpr int32_t kWiimmfiRolePeer = 11;           // datagram address no lookup produced: another player
constexpr int32_t kWiimmfiRoleCount = 12;
constexpr int32_t kWiimmfiMetricAttempt = 0;
constexpr int32_t kWiimmfiMetricFailure = 1;
constexpr int32_t kWiimmfiMetricSent = 2;
constexpr int32_t kWiimmfiMetricReceived = 3;
constexpr int32_t kWiimmfiMetricCount = 4;
// Name lookups by provider: Wiimmfi, original Nintendo/GameSpy service, other.
constexpr int32_t kWiimmfiProviderWiimmfi = 0;
constexpr int32_t kWiimmfiProviderOriginal = 1;
constexpr int32_t kWiimmfiProviderOther = 2;
constexpr int32_t kWiimmfiProviderCount = 3;
std::array<std::atomic<uint32_t>, kWiimmfiRoleCount * kWiimmfiMetricCount> g_wiimmfi_role_events{};
// Latest outcome before any reply: 1 contacted (a retry waits again), 3 failed.
std::array<std::atomic<int32_t>, kWiimmfiRoleCount> g_wiimmfi_role_last{};
std::array<std::atomic<uint32_t>, kWiimmfiProviderCount * 2> g_wiimmfi_lookup_events{};
// role << 32 | IPv4 address in network order: one atomic word, never a torn pair.
std::array<std::atomic<uint64_t>, 32> g_wiimmfi_endpoints{};
std::atomic<uint32_t> g_wiimmfi_endpoint_cursor{0};
// 1 << 63 | role << 32 | host socket, recorded when the game connects it.
std::array<std::atomic<uint64_t>, 32> g_wiimmfi_socket_roles{};
std::atomic<uint32_t> g_wiimmfi_socket_cursor{0};

void DOLWiimmfiResetEndpoints()
{
  for (auto& counter : g_wiimmfi_role_events) counter = 0;
  for (auto& last : g_wiimmfi_role_last) last = 0;
  for (auto& counter : g_wiimmfi_lookup_events) counter = 0;
  for (auto& entry : g_wiimmfi_endpoints) entry = 0;
  for (auto& entry : g_wiimmfi_socket_roles) entry = 0;
  g_wiimmfi_endpoint_cursor = 0;
  g_wiimmfi_socket_cursor = 0;
}

void DOLWiimmfiCount(int32_t role, int32_t metric)
{
  if (role <= kWiimmfiRoleNone || role >= kWiimmfiRoleCount) return;
  g_wiimmfi_role_events[role * kWiimmfiMetricCount + metric].fetch_add(1, std::memory_order_relaxed);
  if (metric != kWiimmfiMetricReceived)
    g_wiimmfi_role_last[role].store(metric == kWiimmfiMetricFailure ? 3 : 1, std::memory_order_relaxed);
}

bool DOLWiimmfiInDomain(std::string_view host, std::string_view domain)
{
  return host == domain ||
         (host.size() > domain.size() &&
          host.compare(host.size() - domain.size(), domain.size(), domain) == 0 &&
          host[host.size() - domain.size() - 1] == '.');
}

int32_t DOLWiimmfiHostRole(const char* name, int32_t* provider)
{
  std::string host = name ? std::string(name, strnlen(name, 255)) : std::string{};
  for (char& c : host) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  while (!host.empty() && host.back() == '.') host.pop_back();
  *provider = DOLWiimmfiInDomain(host, "wiimmfi.de") ? kWiimmfiProviderWiimmfi :
      DOLWiimmfiInDomain(host, "nintendowifi.net") || DOLWiimmfiInDomain(host, "gamespy.com") ?
      kWiimmfiProviderOriginal : kWiimmfiProviderOther;
  if (host.empty()) return kWiimmfiRoleNone;
  const std::string_view view(host);
  for (size_t start = 0, index = 0;; ++index)
  {
    const size_t end = view.find('.', start);
    const std::string_view label =
        view.substr(start, end == std::string_view::npos ? std::string_view::npos : end - start);
    if (index == 0 && label == "conntest") return kWiimmfiRoleConnectionTest;
    if (label == "nas" || label == "naswii") return kWiimmfiRoleAuthentication;
    if (label == "gpcm") return kWiimmfiRoleProfile;
    if (label == "gpsp") return kWiimmfiRoleSearch;
    if (label == "available" || label == "master") return kWiimmfiRolePresence;
    if (label.substr(0, 6) == "natneg") return kWiimmfiRoleNatNegotiation;
    if (label.size() > 2 && label.substr(0, 2) == "ms" &&
        std::all_of(label.begin() + 2, label.end(), [](char c) { return c >= '0' && c <= '9'; }))
      return kWiimmfiRoleBrowser;
    if (label == "gamestats" || label == "gamestats2") return kWiimmfiRoleStatistics;
    if (label == "sake") return kWiimmfiRoleStorage;
    if (end == std::string_view::npos) break;
    start = end + 1;
  }
  return kWiimmfiRoleOtherServer;
}

// Port in host order. GameSpy services keep fixed ports even when several
// names share one address.
int32_t DOLWiimmfiPortRole(uint16_t port, bool tcp)
{
  if (tcp)
  {
    if (port == 29900) return kWiimmfiRoleProfile;
    if (port == 29901) return kWiimmfiRoleSearch;
    if (port == 28910) return kWiimmfiRoleBrowser;
    if (port == 29920) return kWiimmfiRoleStatistics;
  }
  else
  {
    if (port == 27900) return kWiimmfiRolePresence;
    if (port == 27901) return kWiimmfiRoleNatNegotiation;
  }
  return kWiimmfiRoleNone;
}

// IPv4 address in network order, port in host order.
int32_t DOLWiimmfiEndpointRole(uint32_t address, uint16_t port, bool tcp)
{
  if (const int32_t by_port = DOLWiimmfiPortRole(port, tcp)) return by_port;
  if (!address) return kWiimmfiRoleNone;
  // The newest lookup that produced this address names the service.
  const uint32_t newest = g_wiimmfi_endpoint_cursor.load(std::memory_order_relaxed);
  for (uint32_t back = 1; back <= g_wiimmfi_endpoints.size(); ++back)
  {
    const uint64_t entry =
        g_wiimmfi_endpoints[(newest - back) % g_wiimmfi_endpoints.size()].load(std::memory_order_relaxed);
    if (entry && static_cast<uint32_t>(entry) == address) return static_cast<int32_t>(entry >> 32);
  }
  // Datagrams to an address that no lookup produced are peer-to-peer play.
  return tcp ? kWiimmfiRoleOtherServer : kWiimmfiRolePeer;
}

void DOLWiimmfiRememberSocket(int32_t fd, int32_t role)
{
  const uint64_t entry = (uint64_t{1} << 63) |
      (static_cast<uint64_t>(static_cast<uint32_t>(role)) << 32) | static_cast<uint32_t>(fd);
  for (auto& slot : g_wiimmfi_socket_roles)
  {
    const uint64_t value = slot.load(std::memory_order_relaxed);
    if (value && static_cast<uint32_t>(value) == static_cast<uint32_t>(fd))
    {
      slot.store(entry, std::memory_order_relaxed);
      return;
    }
  }
  g_wiimmfi_socket_roles[g_wiimmfi_socket_cursor.fetch_add(1, std::memory_order_relaxed) %
                         g_wiimmfi_socket_roles.size()].store(entry, std::memory_order_relaxed);
}

int32_t DOLWiimmfiSocketRole(int32_t fd)
{
  for (const auto& slot : g_wiimmfi_socket_roles)
  {
    const uint64_t value = slot.load(std::memory_order_relaxed);
    if (value && static_cast<uint32_t>(value) == static_cast<uint32_t>(fd))
      return static_cast<int32_t>((value >> 32) & 0x7fffffff);
  }
  return kWiimmfiRoleNone;
}

// Ordered steps: 0 Wii network settings read, 1 Wiimmfi names resolved,
// 2 authentication server, 3 profile server, 4 matchmaking, 5 other players.
// State: 0 not observed, 1 contacted and waiting for a reply, 2 reply
// received, 3 latest attempt failed without any reply. A reply is not a login
// or matchmaking success.
int32_t DOLWiimmfiStepState(int32_t step)
{
  const auto state = [](std::initializer_list<int32_t> roles) {
    bool waiting = false, failed = false;
    for (const int32_t role : roles)
    {
      if (g_wiimmfi_role_events[role * kWiimmfiMetricCount + kWiimmfiMetricReceived].load(
              std::memory_order_relaxed))
        return 2;
      const int32_t last = g_wiimmfi_role_last[role].load(std::memory_order_relaxed);
      waiting = waiting || last == 1;
      failed = failed || last == 3;
    }
    return waiting ? 1 : failed ? 3 : 0;
  };
  switch (step)
  {
  case 0: return g_wiimmfi_network_events[8].load(std::memory_order_relaxed) ? 2 : 0;
  case 1:
    return g_wiimmfi_lookup_events[kWiimmfiProviderWiimmfi * 2].load(std::memory_order_relaxed) ? 2 :
           g_wiimmfi_lookup_events[kWiimmfiProviderWiimmfi * 2 + 1].load(std::memory_order_relaxed) ? 3 : 0;
  case 2: return state({kWiimmfiRoleAuthentication});
  case 3: return state({kWiimmfiRoleProfile, kWiimmfiRoleSearch});
  case 4: return state({kWiimmfiRolePresence, kWiimmfiRoleBrowser, kWiimmfiRoleNatNegotiation});
  case 5: return state({kWiimmfiRolePeer});
  default: return 0;
  }
}
// WIIMMFI_ENDPOINT_ROLES_END

bool DOLWiimmfiNANDReady(const std::string& root)
{
  // Structural readiness only. The real service validates console identity.
  File::IOFile keys(root + "/keys.bin", "rb");
  std::array<u8, 0x400> bytes{};
  if (keys.GetSize() != bytes.size() || !keys.ReadBytes(bytes.data(), bytes.size())) return false;
  const u32 id = Common::swap32(bytes.data() + 0x124);
  if (id == 0 || id == 0xffffffff || id == 0x0403ac68) return false;
  const auto nonzero = [](auto begin, auto end) {
    return std::any_of(begin, end, [](u8 b) { return b != 0; }) &&
           std::any_of(begin, end, [](u8 b) { return b != 0xff; });
  };
  if (!nonzero(bytes.begin() + 0x128, bytes.begin() + 0x146)) return false;
  // IOSC builds the device certificate from both ECC signature components and
  // its CA/MS issuers. Missing components cannot be repaired by a TLS probe.
  if (!nonzero(bytes.begin() + 0x20c, bytes.begin() + 0x22a) ||
      !nonzero(bytes.begin() + 0x22a, bytes.begin() + 0x248)) return false;
  for (const size_t offset : {size_t{0x200}, size_t{0x204}})
  {
    const u32 issuer = Common::swap32(bytes.data() + offset);
    if (issuer == 0 || issuer == 0xffffffff) return false;
  }
  File::IOFile settings(root + "/title/00000001/00000002/data/setting.txt", "rb");
  Common::SettingsBuffer settings_bytes{};
  if (settings.GetSize() != settings_bytes.size() ||
      !settings.ReadBytes(settings_bytes.data(), settings_bytes.size())) return false;
  const auto serial = Common::SettingsReader(settings_bytes).GetValue("SERNO");
  // Boot must not invent a serial number for an online console identity.
  if (serial.empty() || serial == "000000000") return false;
  for (const char* name : {"clientca.pem", "clientcakey.pem", "rootca.pem"})
  {
    File::IOFile certificate(root + "/" + name, "rb");
    if (certificate.GetSize() < 32 || certificate.GetSize() > 64 * 1024) return false;
  }
  return File::IsDirectory(root + "/title") && File::IsDirectory(root + "/shared2");
}
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_abi() { return 8; }

extern "C" __attribute__((visibility("default")))
const char* neostation_dolphin_wiimmfi_core_revision() { return Common::GetScmRevGitStr().c_str(); }

extern "C" bool neostation_dolphin_wiimmfi_network_allowed()
{
  return g_wiimmfi_network_allowed.load();
}

// The offline gate of the Wii IP stack: same decision, and a refusal is
// counted so that the session can explain the game's network error.
extern "C" bool neostation_dolphin_wiimmfi_network_request()
{
  if (neostation_dolphin_wiimmfi_network_allowed()) return true;
  g_wiimmfi_offline_refusals.fetch_add(1, std::memory_order_relaxed);
  return false;
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_nand_ready(const char* root)
{
  return root && DOLWiimmfiNANDReady(root) ? 1 : 0;
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_tls_ready(const char* root)
{
  return root && neostation_dolphin_wiimmfi_tls_files_valid(root) ? 1 : 0;
}

extern "C" void neostation_dolphin_wiimmfi_observe(int32_t event)
{
  if (neostation_dolphin_wiimmfi_network_allowed() && event >= 0 &&
      static_cast<size_t>(event) < g_wiimmfi_network_events.size())
    g_wiimmfi_network_events[event].fetch_add(1, std::memory_order_relaxed);
}

// Name lookups made by the game. The name and its addresses are classified
// here and are neither logged nor exported.
extern "C" void neostation_dolphin_wiimmfi_observe_lookup(const char* host, const uint32_t* addresses,
                                                          uint32_t count)
{
  if (!neostation_dolphin_wiimmfi_network_allowed()) return;
  neostation_dolphin_wiimmfi_observe(count ? 0 : 1);
  int32_t provider = kWiimmfiProviderOther;
  const int32_t role = DOLWiimmfiHostRole(host, &provider);
  if (role == kWiimmfiRoleNone) return;
  if (role != kWiimmfiRoleConnectionTest)
    g_wiimmfi_lookup_events[provider * 2 + (count ? 0 : 1)].fetch_add(1, std::memory_order_relaxed);
  if (!count) DOLWiimmfiCount(role, kWiimmfiMetricFailure);
  for (uint32_t index = 0; addresses && index < count && index < 8; ++index)
  {
    if (!addresses[index]) continue;
    const uint32_t slot = g_wiimmfi_endpoint_cursor.fetch_add(1, std::memory_order_relaxed);
    g_wiimmfi_endpoints[slot % g_wiimmfi_endpoints.size()].store(
        (static_cast<uint64_t>(static_cast<uint32_t>(role)) << 32) | addresses[index],
        std::memory_order_relaxed);
  }
}

// status: 0 connected, 1 still connecting, 2 refused or failed.
extern "C" void neostation_dolphin_wiimmfi_observe_connect(int32_t fd, uint32_t address, uint16_t port,
                                                           bool tcp, int32_t status)
{
  if (!neostation_dolphin_wiimmfi_network_allowed()) return;
  const int32_t role = DOLWiimmfiEndpointRole(address, port, tcp);
  DOLWiimmfiRememberSocket(fd, role);
  DOLWiimmfiCount(role, kWiimmfiMetricAttempt);
  if (status == 2) DOLWiimmfiCount(role, kWiimmfiMetricFailure);
}

// result: bytes moved, 0 when nothing moved, negative after a socket error.
// A datagram address names its endpoint; 0 uses the connected socket's role.
extern "C" void neostation_dolphin_wiimmfi_observe_transfer(int32_t fd, uint32_t address, uint16_t port,
                                                            bool tcp, bool sent, int32_t result)
{
  if (!result || !neostation_dolphin_wiimmfi_network_allowed()) return;
  const int32_t role = address ? DOLWiimmfiEndpointRole(address, port, tcp) : DOLWiimmfiSocketRole(fd);
  DOLWiimmfiCount(role, result < 0 ? kWiimmfiMetricFailure :
                        sent ? kWiimmfiMetricSent : kWiimmfiMetricReceived);
}

extern "C" void neostation_dolphin_wiimmfi_observe_socket_failure(int32_t fd)
{
  if (neostation_dolphin_wiimmfi_network_allowed())
    DOLWiimmfiCount(DOLWiimmfiSocketRole(fd), kWiimmfiMetricFailure);
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_diagnostic(int32_t field)
{
  if (field == -1) return g_wiimmfi_nand_stage.load();
  // ABI 7: 12 Wii network requests refused while this session is offline.
  if (field == 12)
    return static_cast<int32_t>(g_wiimmfi_offline_refusals.load(std::memory_order_relaxed));
  // ABI 8: 13 RewindBox's Wiimmfi patch for the last launch (0 not requested,
  // 3 applied, negative refused: the online launch then did not start).
  if (field == 13) return g_wiimmfi_patch_state.load();
  // ABI 6: 16-21 step states, 24-29 lookups by provider, 32-79 role counters.
  if (field >= 16 && field < 22) return DOLWiimmfiStepState(field - 16);
  if (field >= 24 && field < 24 + static_cast<int32_t>(g_wiimmfi_lookup_events.size()))
    return static_cast<int32_t>(g_wiimmfi_lookup_events[field - 24].load(std::memory_order_relaxed));
  if (field >= 32 && field < 32 + static_cast<int32_t>(g_wiimmfi_role_events.size()))
    return static_cast<int32_t>(g_wiimmfi_role_events[field - 32].load(std::memory_order_relaxed));
  if (field < 0 || static_cast<size_t>(field) >= g_wiimmfi_network_events.size()) return 0;
  return static_cast<int32_t>(g_wiimmfi_network_events[field].load(std::memory_order_relaxed));
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_import_progress() { return g_wiimmfi_progress.load(); }

extern "C" __attribute__((visibility("default")))
void neostation_dolphin_wiimmfi_cancel_import() { g_wiimmfi_cancel = true; }

// May be called by the foreground observer while the runtime queue is booting.
// Never change the network/log policy or touch Core services from that thread.
extern "C" __attribute__((visibility("default")))
void neostation_dolphin_wiimmfi_interrupt_boot()
{
  g_wiimmfi_boot_interrupted = true;
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_import(const char* image, const char* keys, const char* stage)
{
  std::lock_guard<std::mutex> lock(g_state_mutex);
  if (!image || !stage || g_running || g_cleanup_started ||
      !Core::IsUninitialized(Core::System::GetInstance())) return 2;
  g_wiimmfi_cancel = false;
  g_wiimmfi_progress = 0;
  try
  {
    // A fresh, private stage is required. No process-wide NAND path is changed.
    if (!File::IsDirectory(stage)) return 3;
    DiscIO::NANDImporter importer(stage);
    importer.ImportNANDBin(image, [&] {
      if (g_wiimmfi_cancel) throw std::runtime_error("cancelled");
      g_wiimmfi_progress = (importer.IsExtracting() ? 1000 : 0) + importer.GetProgress();
    }, [keys] { return keys ? std::string(keys) : std::string{}; });
    if (!importer.Succeeded() || !DOLWiimmfiNANDReady(stage)) return 3;
    if (!neostation_dolphin_wiimmfi_tls_files_valid(stage)) return 4;
    return 0;
  }
  catch (...) { return g_wiimmfi_cancel ? 1 : 3; }
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_wiimmfi_configure(int32_t enabled)
{
  if (g_running || g_cleanup_started || !Core::IsUninitialized(Core::System::GetInstance())) return 0;
  // Reconfiguration is allowed while idle, including after a failed preflight.
  // Return the previous NAND ownership before saving a new session override.
  g_wiimmfi_network_allowed = false;
  g_wiimmfi_session = false;
  // Every launch, online or not, starts its own count of refused requests
  // and asks for RewindBox's patch again if it needs it.
  g_wiimmfi_offline_refusals = 0;
  g_wiimmfi_patch_requested = false;
  g_wiimmfi_patch_state = 0;
  if (!g_wiimmfi_previous_nand_root.empty())
  {
    DOLHostQueueRunSync(^{
      File::SetUserPath(D_WIIROOT_IDX, std::exchange(g_wiimmfi_previous_nand_root, {}));
    });
  }
  if (enabled)
  {
    for (auto& counter : g_wiimmfi_network_events) counter = 0;
    DOLWiimmfiResetEndpoints();
    g_wiimmfi_nand_stage = 0;
    const std::string root = g_user_directory + "/Wii";
    if (!g_initialized || !DOLWiimmfiNANDReady(root)) { g_wiimmfi_nand_stage = -1; return 0; }
    if (!neostation_dolphin_wiimmfi_tls_files_valid(root)) { g_wiimmfi_nand_stage = -2; return 0; }
    DOLHostQueueRunSync(^{
      g_wiimmfi_previous_nand_root = File::GetUserPath(D_WIIROOT_IDX);
      File::SetUserPath(D_WIIROOT_IDX, root);
    });
    g_wiimmfi_nand_stage = 1;
  }
  g_wiimmfi_boot_interrupted = false;
  g_wiimmfi_session = enabled != 0;
  g_wiimmfi_network_allowed = enabled != 0;
  return 1;
}

extern "C" void neostation_dolphin_wiimmfi_boot_policy()
{
  // BootManager calls this after metadata and per-title settings are loaded.
  // CurrentRun is removed by upstream RestoreConfig; offline preferences stay.
  if (!g_wiimmfi_session) return;
  Config::SetCurrent(Config::MAIN_ENABLE_CHEATS, false);
  Config::SetCurrent(Config::MAIN_EMULATION_SPEED, 1.0f);
  Config::SetCurrent(Config::MAIN_OVERCLOCK_ENABLE, false);
  Config::SetCurrent(Config::MAIN_VI_OVERCLOCK_ENABLE, false);
  Config::SetCurrent(Config::MAIN_SYNC_GPU_OVERCLOCK, 1.0f);
  // Session diagnostics must not inherit optional decrypted-payload dumps.
  Config::SetCurrent(Config::MAIN_NETWORK_SSL_DUMP_READ, false);
  Config::SetCurrent(Config::MAIN_NETWORK_SSL_DUMP_WRITE, false);
  Config::SetCurrent(Config::MAIN_NETWORK_SSL_DUMP_ROOT_CA, false);
  Config::SetCurrent(Config::MAIN_NETWORK_SSL_DUMP_PEER_CERT, false);
  Config::SetCurrent(Config::MAIN_NETWORK_DUMP_BBA, false);
  Config::SetCurrent(Config::MAIN_NETWORK_DUMP_AS_PCAP, false);
  Config::SetCurrent(Config::MAIN_NETWORK_SSL_VERIFY_CERTIFICATES, true);
}

extern "C" bool neostation_dolphin_wiimmfi_validate_boot_nand(bool deterministic)
{
  if (!g_wiimmfi_session) return true;
  if (deterministic || File::GetUserPath(D_WIIROOT_IDX) != g_user_directory + "/Wii/")
  {
    g_wiimmfi_nand_stage = -3;
    return false;
  }
  g_wiimmfi_nand_stage = 2;
  return true;
}

extern "C" void neostation_dolphin_wiimmfi_observe_ios_identity(bool personal)
{
  if (neostation_dolphin_wiimmfi_network_allowed())
    g_wiimmfi_nand_stage = personal &&
        File::GetUserPath(D_SESSION_WIIROOT_IDX) == g_user_directory + "/Wii/" ? 3 : -4;
}
