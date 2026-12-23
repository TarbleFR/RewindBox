// NeoStation Dolphin NetPlay bridge built strictly on upstream DolphiniOS NetPlay.
// SPDX-License-Identifier: GPL-2.0-or-later
namespace
{
std::recursive_mutex g_netplay_lifecycle_mutex;
dispatch_queue_t DOLNetPlayWorkQueue()
{
  static dispatch_queue_t queue = dispatch_queue_create("com.neogamelab.neostation.dolphin.netplay", DISPATCH_QUEUE_SERIAL);
  return queue;
}

std::string g_netplay_gc_dir;
std::string g_netplay_wii_dir;
std::unique_ptr<NetPlay::NetPlayServer> g_netplay_server;
std::unique_ptr<NetPlay::NetPlayClient> g_netplay_client;
std::atomic<bool> g_netplay_active_fast{false};
bool g_netplay_use_traversal = true;
bool g_netplay_golf_mode = false;

std::string DOLNetPlayFormatTraversalAddress(const Common::TraversalInetAddress& addr)
{
  if (addr.isIPV6) return "";
  const auto* ipv4 = reinterpret_cast<const u8*>(addr.address);
  char buf[64]{};
  snprintf(buf, sizeof(buf), "%u.%u.%u.%u:%u", ipv4[0], ipv4[1], ipv4[2], ipv4[3],
           static_cast<unsigned>(ntohs(addr.port)));
  return std::string(buf);
}

const char* DOLNetPlayComparisonName(NetPlay::SyncIdentifierComparison cmp)
{
  switch (cmp)
  {
  case NetPlay::SyncIdentifierComparison::SameGame: return "sameGame";
  case NetPlay::SyncIdentifierComparison::DifferentHash: return "differentHash";
  case NetPlay::SyncIdentifierComparison::DifferentDiscNumber: return "differentDiscNumber";
  case NetPlay::SyncIdentifierComparison::DifferentRevision: return "differentRevision";
  case NetPlay::SyncIdentifierComparison::DifferentRegion: return "differentRegion";
  case NetPlay::SyncIdentifierComparison::DifferentGame: return "differentGame";
  case NetPlay::SyncIdentifierComparison::Unknown:
  default: return "unknown";
  }
}

const char* DOLNetPlayTraversalStateName(Common::TraversalClient::State state)
{
  switch (state)
  {
  case Common::TraversalClient::State::Connecting: return "connecting";
  case Common::TraversalClient::State::Connected: return "connected";
  case Common::TraversalClient::State::Failure: return "failure";
  default: return "disconnected";
  }
}

const char* DOLNetPlayTraversalFailureName(Common::TraversalClient::FailureReason reason)
{
  switch (reason)
  {
  case Common::TraversalClient::FailureReason::BadHost: return "badHost";
  case Common::TraversalClient::FailureReason::VersionTooOld: return "versionTooOld";
  case Common::TraversalClient::FailureReason::ServerForgotAboutUs: return "serverForgotAboutUs";
  case Common::TraversalClient::FailureReason::SocketSendError: return "socketSendError";
  case Common::TraversalClient::FailureReason::ResendTimeout: return "resendTimeout";
  default: return "unknown";
  }
}

std::string DOLNetPlayPlatformSystem(DiscIO::Platform platform)
{
  if (platform == DiscIO::Platform::GameCubeDisc) return "gc";
  if (platform == DiscIO::Platform::WiiDisc || platform == DiscIO::Platform::WiiWAD) return "wii";
  return "";
}

struct DOLNetPlayChatEntry
{
  uint64_t id = 0;
  int64_t timestamp_ms = 0;
  std::string kind;
  std::string text;
};

struct DOLNetPlayCachedGame
{
  std::shared_ptr<const UICommon::GameFile> file;
  std::string path;
  std::string system;
  std::string game_id;
  std::string netplay_name;
  u16 revision = 0;
  std::string region;
  std::optional<NetPlay::SyncIdentifier> sync_id;
};

std::mutex g_netplay_games_mutex;
std::vector<DOLNetPlayCachedGame> g_netplay_games;
std::map<std::string, NetPlay::SyncIdentifier> g_netplay_sync_cache;

void DOLNetPlayRefreshGamesLocked()
{
  std::vector<std::string_view> dirs;
  if (!g_netplay_gc_dir.empty()) dirs.emplace_back(g_netplay_gc_dir);
  if (!g_netplay_wii_dir.empty()) dirs.emplace_back(g_netplay_wii_dir);
  static constexpr std::array<std::string_view, 9> exts = {
      ".iso", ".gcm", ".ciso", ".gcz", ".rvz", ".wia", ".tgc", ".wbfs", ".wad"};
  std::vector<std::string> paths = dirs.empty() ? std::vector<std::string>{} : Common::DoFileSearch(dirs, exts, true);
  if (!g_validated_game.empty() &&
      std::find(paths.begin(), paths.end(), g_validated_game) == paths.end())
    paths.push_back(g_validated_game);

  Core::TitleDatabase title_db;
  std::vector<DOLNetPlayCachedGame> next;
  next.reserve(paths.size());
  for (const auto& file_path : paths)
  {
    auto gf = std::make_shared<UICommon::GameFile>(file_path);
    if (!gf->IsValid()) continue;
    const std::string sys = DOLNetPlayPlatformSystem(gf->GetPlatform());
    if (sys.empty()) continue;
    DOLNetPlayCachedGame entry;
    entry.file = gf;
    entry.path = file_path;
    entry.system = sys;
    entry.game_id = gf->GetGameID();
    entry.netplay_name = gf->GetNetPlayName(title_db);
    entry.revision = gf->GetRevision();
    switch (gf->GetRegion())
    {
    case DiscIO::Region::NTSC_J: entry.region = "JAP"; break;
    case DiscIO::Region::NTSC_U: entry.region = "USA"; break;
    case DiscIO::Region::PAL: entry.region = "EUR"; break;
    default: entry.region = "unknown"; break;
    }
    auto it = g_netplay_sync_cache.find(file_path);
    if (it != g_netplay_sync_cache.end()) entry.sync_id = it->second;
    next.push_back(std::move(entry));
  }
  std::sort(next.begin(), next.end(), [](const DOLNetPlayCachedGame& a, const DOLNetPlayCachedGame& b) {
    return a.netplay_name < b.netplay_name;
  });
  g_netplay_games = std::move(next);
}

std::optional<DOLNetPlayCachedGame> DOLNetPlayResolveGameByPath(const std::string& path)
{
  std::lock_guard<std::mutex> lock(g_netplay_games_mutex);
  for (auto& entry : g_netplay_games)
  {
    if (entry.path == path)
    {
      if (!entry.sync_id)
      {
        entry.sync_id = entry.file->GetSyncIdentifier();
        g_netplay_sync_cache[entry.path] = *entry.sync_id;
      }
      return entry;
    }
  }
  auto gf = std::make_shared<UICommon::GameFile>(path);
  if (!gf->IsValid()) return std::nullopt;
  const std::string sys = DOLNetPlayPlatformSystem(gf->GetPlatform());
  if (sys.empty()) return std::nullopt;
  Core::TitleDatabase title_db;
  DOLNetPlayCachedGame entry;
  entry.file = gf;
  entry.path = path;
  entry.system = sys;
  entry.game_id = gf->GetGameID();
  entry.netplay_name = gf->GetNetPlayName(title_db);
  entry.revision = gf->GetRevision();
  entry.sync_id = gf->GetSyncIdentifier();
  g_netplay_sync_cache[path] = *entry.sync_id;
  g_netplay_games.push_back(entry);
  return entry;
}

class DOLNetPlayUI final : public NetPlay::NetPlayUI
{
public:
  mutable std::mutex mutex;
  bool hosting = false;
  bool in_game = false;
  bool host_input_authority = false;
  u32 pad_buffer = 5;
  std::string traversal_state = "disconnected";
  std::string traversal_failure;
  std::string last_error;
  bool index_added = false;
  std::string index_error;
  NetPlay::SyncIdentifier selected_game_id{};
  std::string selected_game_name;
  std::string selected_game_path;
  std::string selected_game_system;
  std::string selected_game_status = "unknown";
  bool boot_pending = false;
  std::string pending_boot_path;
  std::string pending_boot_system;
  std::unique_ptr<BootSessionData> pending_boot_data;
  bool stop_pending = false;
  u32 desync_frame = 0;
  std::string desync_player;
  bool is_golfer = false;
  std::string golfer_name;
  bool digest_running = false;
  std::string digest_title;
  std::map<int, int> digest_progress;
  std::map<int, std::string> digest_results;
  bool chunked_active = false;
  std::string chunked_title;
  u64 chunked_total = 0;
  std::map<int, u64> chunked_progress;
  uint64_t next_chat_id = 1;
  std::vector<DOLNetPlayChatEntry> chat;
  uint64_t revision_counter = 1;

  void Reset(bool is_host)
  {
    std::lock_guard<std::mutex> lock(mutex);
    hosting = is_host;
    in_game = false;
    host_input_authority = false;
    pad_buffer = Config::Get(Config::NETPLAY_BUFFER_SIZE);
    traversal_state = "disconnected";
    traversal_failure.clear();
    last_error.clear();
    index_added = false;
    index_error.clear();
    selected_game_id = {};
    selected_game_name.clear();
    selected_game_path.clear();
    selected_game_system.clear();
    selected_game_status = "unknown";
    boot_pending = false;
    pending_boot_path.clear();
    pending_boot_system.clear();
    pending_boot_data.reset();
    stop_pending = false;
    desync_frame = 0;
    desync_player.clear();
    is_golfer = false;
    golfer_name.clear();
    digest_running = false;
    digest_title.clear();
    digest_progress.clear();
    digest_results.clear();
    chunked_active = false;
    chunked_title.clear();
    chunked_total = 0;
    chunked_progress.clear();
    chat.clear();
    ++revision_counter;
  }

  void PushChat(const std::string& kind, const std::string& text)
  {
    std::lock_guard<std::mutex> lock(mutex);
    const int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    chat.push_back({next_chat_id++, now, kind, text});
    if (chat.size() > 200) chat.erase(chat.begin(), chat.begin() + (chat.size() - 200));
    ++revision_counter;
  }

  void BootGame(const std::string& filename,
                std::unique_ptr<BootSessionData> boot_session_data) override
  {
    std::string sys;
    if (auto resolved = DOLNetPlayResolveGameByPath(filename)) sys = resolved->system;
    {
      std::lock_guard<std::mutex> lock(mutex);
      pending_boot_path = filename;
      pending_boot_system = sys;
      pending_boot_data = std::move(boot_session_data);
      boot_pending = !filename.empty() && !sys.empty();
      stop_pending = false;
      ++revision_counter;
    }
    Log("netplay.boot_queued", "NetPlay game boot queued: " + filename);
  }

  void StopGame() override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      in_game = false;
      boot_pending = false;
      pending_boot_data.reset();
      stop_pending = true;
      ++revision_counter;
    }
    Log("netplay.stop_requested", "NetPlay requested game stop.");
  }

  bool IsHosting() const override
  {
    std::lock_guard<std::mutex> lock(mutex);
    return hosting;
  }

  void Update() override
  {
    std::lock_guard<std::mutex> lock(mutex);
    ++revision_counter;
  }

  void AppendChat(const std::string& msg) override { PushChat("chat", msg); }

  void OnMsgChangeGame(const NetPlay::SyncIdentifier& sync_identifier,
                       const std::string& netplay_name) override
  {
    NetPlay::SyncIdentifierComparison cmp = NetPlay::SyncIdentifierComparison::Unknown;
    auto game = FindGameFile(sync_identifier, &cmp);
    {
      std::lock_guard<std::mutex> lock(mutex);
      selected_game_id = sync_identifier;
      selected_game_name = netplay_name;
      selected_game_path = game ? game->GetFilePath() : "";
      selected_game_system = game ? DOLNetPlayPlatformSystem(game->GetPlatform()) : "";
      selected_game_status = game ? DOLNetPlayComparisonName(cmp) : "missing";
      ++revision_counter;
    }
    PushChat("system", "Game: " + netplay_name);
  }

  void OnMsgChangeGBARom(int, const NetPlay::GBAConfig&) override {}

  void OnMsgStartGame() override
  {
    PushChat("system", "Starting NetPlay game...");
    // Dispatch off the NetPlayClient network thread to avoid locking m_crit.game recursively.
    dispatch_async(DOLNetPlayWorkQueue(), ^{
      std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
      if (!g_netplay_client) return;
      NetPlay::SyncIdentifier wanted{};
      {
        std::lock_guard<std::mutex> lock(mutex);
        wanted = selected_game_id;
      }
      auto game = FindGameFile(wanted, nullptr);
      if (!game)
      {
        {
          std::lock_guard<std::mutex> lock(mutex);
          last_error = "game_missing";
          ++revision_counter;
        }
        PushChat("error", "Selected game was not found in the local RewindBox library.");
        return;
      }
      // If a solo game is currently running on the active Metal view, join its
      // emulation thread cleanly BEFORE NetPlay_Enable() activates GetNetPads().
      if (g_running.load() && !NetPlay::IsNetPlayRunning())
      {
        g_running = false;
        DOLHostQueueRunSync(^{
          auto& system = Core::System::GetInstance();
          if (!Core::IsUninitialized(system))
          {
            Core::Stop(system);
            Core::Shutdown(system);
          }
        });
      }
      g_netplay_client->StartGame(game->GetFilePath());
    });
  }

  void OnMsgStopGame() override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      in_game = false;
      stop_pending = true;
      ++revision_counter;
    }
    PushChat("system", "Game stopped.");
  }

  void OnMsgPowerButton() override { OnMsgStopGame(); }

  void OnPlayerConnect(const std::string& player) override
  {
    PushChat("system", player + " joined.");
  }

  void OnPlayerDisconnect(const std::string& player) override
  {
    PushChat("system", player + " left.");
  }

  void OnPadBufferChanged(u32 buffer) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      pad_buffer = buffer;
      ++revision_counter;
    }
    PushChat("system", "Buffer: " + std::to_string(buffer));
  }

  void OnHostInputAuthorityChanged(bool enabled) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      host_input_authority = enabled;
      ++revision_counter;
    }
    PushChat("system", enabled ? "Host Input Authority enabled." : "Host Input Authority disabled.");
  }

  void OnDesync(u32 frame, const std::string& player) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      desync_frame = frame;
      desync_player = player;
      ++revision_counter;
    }
    PushChat("error", "Desync detected for " + player + " at frame " + std::to_string(frame));
  }

  void OnConnectionLost() override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      last_error = "connection_lost";
      in_game = false;
      stop_pending = true;
      ++revision_counter;
    }
    PushChat("error", "Lost connection to NetPlay server.");
  }

  void OnConnectionError(const std::string& message) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      last_error = message;
      ++revision_counter;
    }
    PushChat("error", message);
  }

  void OnTraversalError(Common::TraversalClient::FailureReason error) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      traversal_state = "failure";
      traversal_failure = DOLNetPlayTraversalFailureName(error);
      ++revision_counter;
    }
    PushChat("error", std::string("Traversal error: ") + DOLNetPlayTraversalFailureName(error));
  }

  void OnTraversalStateChanged(Common::TraversalClient::State state) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    traversal_state = DOLNetPlayTraversalStateName(state);
    if (state != Common::TraversalClient::State::Failure) traversal_failure.clear();
    ++revision_counter;
  }

  void OnGameStartAborted() override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      boot_pending = false;
      pending_boot_data.reset();
      chunked_active = false;
      ++revision_counter;
    }
    PushChat("system", "Game start aborted.");
  }

  void OnGolferChanged(bool golfer, const std::string& name) override
  {
    {
      std::lock_guard<std::mutex> lock(mutex);
      is_golfer = golfer;
      golfer_name = name;
      ++revision_counter;
    }
    PushChat("system", "Golfer: " + name);
  }

  void OnTtlDetermined(u8) override {}

  bool IsRecording() override { return false; }

  std::shared_ptr<const UICommon::GameFile>
  FindGameFile(const NetPlay::SyncIdentifier& sync_identifier,
               NetPlay::SyncIdentifierComparison* found = nullptr) override
  {
    std::lock_guard<std::mutex> lock(g_netplay_games_mutex);
    if (g_netplay_games.empty()) DOLNetPlayRefreshGamesLocked();
    NetPlay::SyncIdentifierComparison best_cmp = NetPlay::SyncIdentifierComparison::DifferentGame;
    std::shared_ptr<const UICommon::GameFile> best;
    for (const auto& entry : g_netplay_games)
    {
      if (!entry.file) continue;
      if (entry.game_id != sync_identifier.game_id)
      {
        if (entry.game_id.size() >= 3 && sync_identifier.game_id.size() >= 3 &&
            entry.game_id.compare(0, 3, sync_identifier.game_id, 0, 3) == 0 &&
            NetPlay::SyncIdentifierComparison::DifferentRegion < best_cmp)
        {
          best_cmp = NetPlay::SyncIdentifierComparison::DifferentRegion;
          best = entry.file;
        }
        continue;
      }
      const auto cmp = entry.file->CompareSyncIdentifier(sync_identifier);
      if (cmp < best_cmp)
      {
        best_cmp = cmp;
        best = entry.file;
        if (best_cmp == NetPlay::SyncIdentifierComparison::SameGame) break;
      }
    }
    if (found) *found = best ? best_cmp : NetPlay::SyncIdentifierComparison::DifferentGame;
    return best;
  }

  std::string FindGBARomPath(const std::array<u8, 20>&, std::string_view, int) override { return {}; }

  void ShowGameDigestDialog(const std::string& title) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    digest_running = true;
    digest_title = title;
    digest_progress.clear();
    digest_results.clear();
    ++revision_counter;
  }

  void SetGameDigestProgress(int pid, int progress) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    digest_progress[pid] = progress;
    ++revision_counter;
  }

  void SetGameDigestResult(int pid, const std::string& result) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    digest_results[pid] = result;
    digest_progress[pid] = 100;
    ++revision_counter;
  }

  void AbortGameDigest() override
  {
    std::lock_guard<std::mutex> lock(mutex);
    digest_running = false;
    ++revision_counter;
  }

  void OnIndexAdded(bool success, std::string error) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    index_added = success;
    index_error = std::move(error);
    ++revision_counter;
  }

  void OnIndexRefreshFailed(std::string error) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    index_added = false;
    index_error = std::move(error);
    ++revision_counter;
  }

  void ShowChunkedProgressDialog(const std::string& title, u64 data_size,
                                 std::span<const int> players) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    chunked_active = true;
    chunked_title = title;
    chunked_total = data_size;
    chunked_progress.clear();
    for (int pid : players) chunked_progress[pid] = 0;
    ++revision_counter;
  }

  void HideChunkedProgressDialog() override
  {
    std::lock_guard<std::mutex> lock(mutex);
    chunked_active = false;
    ++revision_counter;
  }

  void SetChunkedProgress(int pid, u64 progress) override
  {
    std::lock_guard<std::mutex> lock(mutex);
    chunked_progress[pid] = progress;
    ++revision_counter;
  }

  void SetHostWiiSyncData(std::vector<u64> titles, std::string redirect_folder) override
  {
    if (g_netplay_client)
      g_netplay_client->SetWiiSyncData(nullptr, std::move(titles), std::move(redirect_folder));
  }
};

DOLNetPlayUI g_netplay_ui;

bool DOLNetPlayHasPendingBoot()
{
  std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
  return g_netplay_ui.boot_pending && g_netplay_ui.pending_boot_data != nullptr;
}

bool DOLNetPlayConsumePendingBoot(std::string* out_path, std::string* out_system,
                                  std::unique_ptr<BootSessionData>* out_data)
{
  std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
  if (!g_netplay_ui.boot_pending || !g_netplay_ui.pending_boot_data) return false;
  if (out_path) *out_path = g_netplay_ui.pending_boot_path;
  if (out_system) *out_system = g_netplay_ui.pending_boot_system;
  if (out_data) *out_data = std::move(g_netplay_ui.pending_boot_data);
  g_netplay_ui.boot_pending = false;
  g_netplay_ui.in_game = true;
  ++g_netplay_ui.revision_counter;
  return true;
}

// Must run BEFORE Core::Shutdown so GetNetPads / WiimoteUpdate wake up cleanly.
void DOLNetPlayBeforeCoreStop()
{
  std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
  if (NetPlay::IsNetPlayRunning())
  {
    if (g_netplay_client) g_netplay_client->StopGame();
    else NetPlay::NetPlay_Disable();
  }
  std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
  g_netplay_ui.in_game = false;
  g_netplay_ui.stop_pending = false;
}

void DOLNetPlayResetSessionLocked()
{
  if (NetPlay::IsNetPlayRunning())
  {
    if (g_netplay_client) g_netplay_client->StopGame();
    else NetPlay::NetPlay_Disable();
  }
  // Destroy client before server (exact upstream MainWindow::NetPlayQuit order).
  g_netplay_client.reset();
  g_netplay_server.reset();
  g_netplay_active_fast.store(false, std::memory_order_release);
  g_netplay_golf_mode = false;
  g_netplay_ui.Reset(false);
}

char* DOLNetPlayEncodeJSON(NSDictionary* payload)
{
  if (!payload) return nullptr;
  NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
  NSString* text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
  return text.UTF8String ? strdup(text.UTF8String) : nullptr;
}

NSDictionary* DOLNetPlayDecodeJSON(const char* json_str)
{
  if (!json_str || !*json_str) return @{};
  NSData* data = [NSData dataWithBytes:json_str length:strlen(json_str)];
  id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
}

std::string DOLNetPlayString(NSDictionary* dict, NSString* key, const std::string& fallback = "")
{
  id val = dict[key];
  if ([val isKindOfClass:NSString.class] && [val UTF8String]) return std::string([val UTF8String]);
  return fallback;
}
}  // namespace

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_netplay_abi(void)
{
  return 1;
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_version(void)
{
  @autoreleasepool {
    NSMutableArray* regions = [NSMutableArray array];
    for (const auto& [code, name] : NetPlayIndex::GetRegions())
      [regions addObject:@{@"code": DOLNSString(code), @"name": DOLNSString(name)}];
    return DOLNetPlayEncodeJSON(@{
      @"abi": @1,
      @"version": DOLNSString(Common::GetScmDescStr()),
      @"netplayVersion": DOLNSString(Common::GetNetplayDolphinVer()),
      @"scmRev": DOLNSString(Common::GetScmRevStr()),
      @"traversalServer": DOLNSString(Config::NETPLAY_TRAVERSAL_SERVER.GetDefaultValue()),
      @"traversalPort": @(Config::NETPLAY_TRAVERSAL_PORT.GetDefaultValue()),
      @"defaultPort": @(Config::NETPLAY_HOST_PORT.GetDefaultValue()),
      @"indexUrl": DOLNSString(Config::NETPLAY_INDEX_URL.GetDefaultValue()),
      @"regions": regions,
    });
  }
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_netplay_set_library_roots(const char* gc_dir, const char* wii_dir)
{
  std::lock_guard<std::mutex> lock(g_netplay_games_mutex);
  g_netplay_gc_dir = gc_dir ? std::string(gc_dir) : "";
  g_netplay_wii_dir = wii_dir ? std::string(wii_dir) : "";
  DOLNetPlayRefreshGamesLocked();
  return static_cast<int32_t>(g_netplay_games.size());
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_list_local_games(void)
{
  @autoreleasepool {
    std::lock_guard<std::mutex> lock(g_netplay_games_mutex);
    DOLNetPlayRefreshGamesLocked();
    NSMutableArray* items = [NSMutableArray arrayWithCapacity:g_netplay_games.size()];
    for (const auto& entry : g_netplay_games)
    {
      [items addObject:@{
        @"path": DOLNSString(entry.path),
        @"system": DOLNSString(entry.system),
        @"gameId": DOLNSString(entry.game_id),
        @"name": DOLNSString(entry.netplay_name),
        @"revision": @(entry.revision),
        @"region": DOLNSString(entry.region),
      }];
    }
    return DOLNetPlayEncodeJSON(@{@"games": items});
  }
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_index_list(const char* filters_json)
{
  @autoreleasepool {
    NSDictionary* req = DOLNetPlayDecodeJSON(filters_json);
    std::map<std::string, std::string> filters;
    if (req)
    {
      for (NSString* key in @[@"name", @"region", @"version", @"in_game", @"password"])
      {
        std::string val = DOLNetPlayString(req, key);
        if (!val.empty()) filters[std::string(key.UTF8String)] = val;
      }
    }
    NetPlayIndex index;
    const auto list = index.List(filters);
    const std::string local_version = Common::GetScmDescStr();
    if (!list)
    {
      return DOLNetPlayEncodeJSON(@{
        @"ok": @NO,
        @"error": DOLNSString(index.GetLastError()),
        @"localVersion": DOLNSString(local_version),
        @"sessions": @[],
      });
    }
    NSMutableArray* sessions = [NSMutableArray arrayWithCapacity:list->size()];
    for (const auto& s : *list)
    {
      [sessions addObject:@{
        @"name": DOLNSString(s.name),
        @"region": DOLNSString(s.region),
        @"method": DOLNSString(s.method),
        @"serverId": DOLNSString(s.server_id),
        @"gameId": DOLNSString(s.game_id),
        @"version": DOLNSString(s.version),
        @"playerCount": @(s.player_count),
        @"port": @(s.port),
        @"hasPassword": @(s.has_password),
        @"inGame": @(s.in_game),
        @"versionCompatible": @(s.version == local_version),
      }];
    }
    return DOLNetPlayEncodeJSON(@{
      @"ok": @YES,
      @"error": @"",
      @"localVersion": DOLNSString(local_version),
      @"sessions": sessions,
    });
  }
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_decrypt_session_id(const char* server_id, const char* password)
{
  @autoreleasepool {
    if (!server_id || !password || !*server_id || !*password)
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"serverId": @""});
    NetPlaySession session;
    session.server_id = server_id;
    const auto decrypted = session.DecryptID(password);
    if (!decrypted) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"serverId": @""});
    return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"serverId": DOLNSString(*decrypted)});
  }
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_host(const char* config_json)
{
  @autoreleasepool {
    if (!g_initialized)
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"core_not_initialized"});
    NSDictionary* cfg = DOLNetPlayDecodeJSON(config_json);
    if (!cfg) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_json"});

    const std::string game_path = DOLNetPlayString(cfg, @"gamePath");
    std::string nickname = DOLNetPlayString(cfg, @"nickname", "Player");
    if (nickname.empty()) nickname = "Player";
    if (nickname.size() > NetPlay::MAX_NAME_LENGTH) nickname.resize(NetPlay::MAX_NAME_LENGTH);
    const bool use_traversal = cfg[@"useTraversal"] ? [cfg[@"useTraversal"] boolValue] : true;
    const int port_in = cfg[@"port"] ? [cfg[@"port"] intValue] : static_cast<int>(Config::NETPLAY_HOST_PORT.GetDefaultValue());
    const u16 host_port = (port_in > 0 && port_in <= 65535) ? static_cast<u16>(port_in) : Config::NETPLAY_HOST_PORT.GetDefaultValue();
    const bool use_index = [cfg[@"useIndex"] boolValue];
    const std::string index_name = DOLNetPlayString(cfg, @"indexName");
    const std::string index_region = DOLNetPlayString(cfg, @"indexRegion", "EU");
    const std::string index_password = DOLNetPlayString(cfg, @"indexPassword");
    const int buffer_in = cfg[@"buffer"] ? [cfg[@"buffer"] intValue] : 5;
    const u32 buffer_size = static_cast<u32>(std::clamp(buffer_in, 0, 100));
    const std::string network_mode = DOLNetPlayString(cfg, @"networkMode", "fixeddelay");
    const bool host_input_authority = (network_mode == "hostinputauthority" || network_mode == "golf");
    const bool sync_saves = cfg[@"syncSaves"] ? [cfg[@"syncSaves"] boolValue] : true;
    const bool write_saves = cfg[@"writeSaves"] ? [cfg[@"writeSaves"] boolValue] : false;
    const bool sync_all_wii = [cfg[@"syncAllWiiSaves"] boolValue];
    const bool sync_codes = cfg[@"syncCodes"] ? [cfg[@"syncCodes"] boolValue] : true;
    const bool strict_settings = [cfg[@"strictSettingsSync"] boolValue];

    auto game = DOLNetPlayResolveGameByPath(game_path);
    if (!game || !game->sync_id)
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_game"});

    std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
    DOLNetPlayResetSessionLocked();
    g_netplay_ui.Reset(true);
    g_netplay_use_traversal = use_traversal;
    g_netplay_golf_mode = (network_mode == "golf");

    const PowerPC::CPUCore preferred_cpu =
        (g_jit_handshake.load() && g_executable_probe.load()) ? PowerPC::CPUCore::JITARM64
                                                              : PowerPC::CPUCore::CachedInterpreter;
    Config::SetBaseOrCurrent(Config::MAIN_CPU_CORE, preferred_cpu);
    Config::SetBaseOrCurrent(Config::MAIN_GFX_BACKEND, std::string("Metal"));
    Config::SetBaseOrCurrent(Config::NETPLAY_NICKNAME, nickname);
    Config::SetBaseOrCurrent(Config::NETPLAY_TRAVERSAL_CHOICE, use_traversal ? std::string("traversal") : std::string("direct"));
    Config::SetBaseOrCurrent(Config::NETPLAY_HOST_PORT, host_port);
    Config::SetBaseOrCurrent(Config::NETPLAY_USE_INDEX, use_index);
    Config::SetBaseOrCurrent(Config::NETPLAY_INDEX_NAME, index_name);
    Config::SetBaseOrCurrent(Config::NETPLAY_INDEX_REGION, index_region);
    Config::SetBaseOrCurrent(Config::NETPLAY_INDEX_PASSWORD, index_password);
    Config::SetBaseOrCurrent(Config::NETPLAY_BUFFER_SIZE, buffer_size);
    Config::SetBaseOrCurrent(Config::NETPLAY_SAVEDATA_LOAD, sync_saves);
    Config::SetBaseOrCurrent(Config::NETPLAY_SAVEDATA_WRITE, write_saves);
    Config::SetBaseOrCurrent(Config::NETPLAY_SAVEDATA_SYNC_ALL_WII, sync_all_wii);
    Config::SetBaseOrCurrent(Config::NETPLAY_SYNC_CODES, sync_codes);
    Config::SetBaseOrCurrent(Config::NETPLAY_STRICT_SETTINGS_SYNC, strict_settings);
    Config::SetBaseOrCurrent(Config::NETPLAY_NETWORK_MODE, network_mode);
    Config::SetBaseOrCurrent(Config::NETPLAY_USE_UPNP, false);

    const std::string traversal_host = Config::Get(Config::NETPLAY_TRAVERSAL_SERVER);
    const u16 traversal_port = Config::Get(Config::NETPLAY_TRAVERSAL_PORT);
    const u16 traversal_port_alt = Config::Get(Config::NETPLAY_TRAVERSAL_PORT_ALT);

    const u16 listen_port = use_traversal ? static_cast<u16>(0) : host_port;
    g_netplay_server = std::make_unique<NetPlay::NetPlayServer>(
        listen_port, false, &g_netplay_ui,
        NetPlay::NetTraversalConfig{use_traversal, traversal_host, traversal_port, traversal_port_alt});
    if (!g_netplay_server->is_connected)
    {
      DOLNetPlayResetSessionLocked();
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"server_listen_failed"});
    }

    g_netplay_server->SetHostInputAuthority(host_input_authority);
    g_netplay_server->AdjustPadBufferSize(buffer_size);
    g_netplay_server->ChangeGame(*game->sync_id, game->netplay_name);

    g_netplay_client = std::make_unique<NetPlay::NetPlayClient>(
        "127.0.0.1", g_netplay_server->GetPort(), &g_netplay_ui, nickname,
        NetPlay::NetTraversalConfig{false, traversal_host, traversal_port});
    if (!g_netplay_client->IsConnected())
    {
      std::string err;
      {
        std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
        err = g_netplay_ui.last_error;
      }
      DOLNetPlayResetSessionLocked();
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": err.empty() ? @"local_connect_failed" : DOLNSString(err)});
    }

    {
      std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
      g_netplay_ui.selected_game_id = *game->sync_id;
      g_netplay_ui.selected_game_name = game->netplay_name;
      g_netplay_ui.selected_game_path = game->path;
      g_netplay_ui.selected_game_system = game->system;
      g_netplay_ui.selected_game_status = "sameGame";
      g_netplay_ui.pad_buffer = buffer_size;
      g_netplay_ui.host_input_authority = host_input_authority;
      ++g_netplay_ui.revision_counter;
    }
    g_netplay_active_fast.store(true, std::memory_order_release);
    Log("netplay.host_started", "NetPlay room created for " + game->netplay_name);
    return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @"", @"port": @(g_netplay_server->GetPort())});
  }
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_join(const char* config_json)
{
  @autoreleasepool {
    if (!g_initialized)
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"core_not_initialized"});
    NSDictionary* cfg = DOLNetPlayDecodeJSON(config_json);
    if (!cfg) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_json"});

    const bool use_traversal = cfg[@"useTraversal"] ? [cfg[@"useTraversal"] boolValue] : true;
    const std::string address = DOLNetPlayString(cfg, @"address");
    if (address.empty()) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"missing_address"});
    std::string nickname = DOLNetPlayString(cfg, @"nickname", "Player");
    if (nickname.empty()) nickname = "Player";
    if (nickname.size() > NetPlay::MAX_NAME_LENGTH) nickname.resize(NetPlay::MAX_NAME_LENGTH);
    const int port_in = cfg[@"port"] ? [cfg[@"port"] intValue] : static_cast<int>(Config::NETPLAY_CONNECT_PORT.GetDefaultValue());
    const u16 connect_port = (port_in > 0 && port_in <= 65535) ? static_cast<u16>(port_in) : Config::NETPLAY_CONNECT_PORT.GetDefaultValue();

    std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
    DOLNetPlayResetSessionLocked();
    g_netplay_ui.Reset(false);
    g_netplay_use_traversal = use_traversal;
    g_netplay_golf_mode = false;

    Config::SetBaseOrCurrent(Config::NETPLAY_NICKNAME, nickname);
    Config::SetBaseOrCurrent(Config::NETPLAY_TRAVERSAL_CHOICE, use_traversal ? std::string("traversal") : std::string("direct"));
    if (use_traversal) Config::SetBaseOrCurrent(Config::NETPLAY_HOST_CODE, address);
    else
    {
      Config::SetBaseOrCurrent(Config::NETPLAY_ADDRESS, address);
      Config::SetBaseOrCurrent(Config::NETPLAY_CONNECT_PORT, connect_port);
    }

    const std::string traversal_host = Config::Get(Config::NETPLAY_TRAVERSAL_SERVER);
    const u16 traversal_port = Config::Get(Config::NETPLAY_TRAVERSAL_PORT);

    g_netplay_client = std::make_unique<NetPlay::NetPlayClient>(
        address, connect_port, &g_netplay_ui, nickname,
        NetPlay::NetTraversalConfig{use_traversal, traversal_host, traversal_port});
    if (!g_netplay_client->IsConnected())
    {
      std::string err;
      {
        std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
        err = g_netplay_ui.last_error;
      }
      DOLNetPlayResetSessionLocked();
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": err.empty() ? @"connect_failed" : DOLNSString(err)});
    }
    g_netplay_active_fast.store(true, std::memory_order_release);
    Log("netplay.join_connected", "Joined NetPlay room: " + address);
    return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
  }
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_netplay_is_active(void)
{
  return g_netplay_active_fast.load(std::memory_order_acquire) ? 1 : 0;
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_state(void)
{
  @autoreleasepool {
    std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
    const bool active = g_netplay_client != nullptr || g_netplay_server != nullptr;
    const bool connected = g_netplay_client != nullptr && g_netplay_client->IsConnected();
    const bool hosting = g_netplay_server != nullptr;
    const u16 listen_port = g_netplay_server ? g_netplay_server->GetPort() : 0;

    std::string host_code;
    std::string external_address;
    std::string live_traversal_state = "disconnected";
    if (Common::g_TraversalClient)
    {
      live_traversal_state = DOLNetPlayTraversalStateName(Common::g_TraversalClient->GetState());
      if (Common::g_TraversalClient->IsConnected())
      {
        const auto hid = Common::g_TraversalClient->GetHostID();
        if (hid[0] != '\0') host_code.assign(hid.begin(), hid.end());
        external_address = DOLNetPlayFormatTraversalAddress(Common::g_TraversalClient->GetExternalAddress());
      }
    }

    NSMutableArray* players = [NSMutableArray array];
    NSMutableArray* pad_map = [NSMutableArray arrayWithCapacity:4];
    NSMutableArray* wiimote_map = [NSMutableArray arrayWithCapacity:4];
    int local_pid = 0;
    bool all_have_game = false;
    if (g_netplay_client)
    {
      if (g_netplay_client->IsConnected())
      {
        local_pid = static_cast<int>(g_netplay_client->GetLocalPlayerId());
        all_have_game = g_netplay_client->DoAllPlayersHaveGame();
      }
      const auto pm = g_netplay_client->GetPadMapping();
      const auto wm = g_netplay_client->GetWiimoteMapping();
      const auto gc = g_netplay_client->GetGBAConfig();
      for (int i = 0; i < 4; ++i)
      {
        [pad_map addObject:@(static_cast<int>(pm[i]))];
        [wiimote_map addObject:@(static_cast<int>(wm[i]))];
      }
      for (const NetPlay::Player* p : g_netplay_client->GetPlayers())
      {
        if (!p) continue;
        const std::string mapping = NetPlay::GetPlayerMappingString(p->pid, pm, gc, wm);
        [players addObject:@{
          @"pid": @(static_cast<int>(p->pid)),
          @"name": DOLNSString(p->name),
          @"revision": DOLNSString(p->revision),
          @"ping": @(p->ping),
          @"gameStatus": @(DOLNetPlayComparisonName(p->game_status)),
          @"isHost": @(p->IsHost()),
          @"isLocal": @(p->pid == g_netplay_client->GetLocalPlayerId()),
          @"mapping": DOLNSString(mapping),
        }];
      }
    }
    else
    {
      for (int i = 0; i < 4; ++i)
      {
        [pad_map addObject:@0];
        [wiimote_map addObject:@0];
      }
    }

    NSMutableArray* chat_items = [NSMutableArray array];
    NSMutableDictionary* digest_map = [NSMutableDictionary dictionary];
    NSMutableDictionary* state_dict = [NSMutableDictionary dictionary];
    {
      std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
      for (const auto& c : g_netplay_ui.chat)
      {
        [chat_items addObject:@{
          @"id": @(c.id),
          @"timestampMs": @(c.timestamp_ms),
          @"kind": DOLNSString(c.kind),
          @"text": DOLNSString(c.text),
        }];
      }
      for (const auto& [pid, res] : g_netplay_ui.digest_results)
        digest_map[[NSString stringWithFormat:@"%d", pid]] = DOLNSString(res);
      [state_dict addEntriesFromDictionary:@{
        @"active": @(active),
        @"connected": @(connected),
        @"hosting": @(hosting),
        @"inGame": @(NetPlay::IsNetPlayRunning() && g_running.load()),
        @"useTraversal": @(g_netplay_use_traversal),
        @"traversalState": DOLNSString(g_netplay_use_traversal ? live_traversal_state : "direct"),
        @"traversalFailure": DOLNSString(g_netplay_ui.traversal_failure),
        @"hostCode": DOLNSString(host_code),
        @"externalAddress": DOLNSString(external_address),
        @"listenPort": @(listen_port),
        @"indexAdded": @(g_netplay_ui.index_added),
        @"indexError": DOLNSString(g_netplay_ui.index_error),
        @"lastError": DOLNSString(g_netplay_ui.last_error),
        @"localPid": @(local_pid),
        @"allPlayersHaveGame": @(all_have_game),
        @"selectedGameName": DOLNSString(g_netplay_ui.selected_game_name),
        @"selectedGameId": DOLNSString(g_netplay_ui.selected_game_id.game_id),
        @"selectedGamePath": DOLNSString(g_netplay_ui.selected_game_path),
        @"selectedGameSystem": DOLNSString(g_netplay_ui.selected_game_system),
        @"selectedGameStatus": DOLNSString(g_netplay_ui.selected_game_status),
        @"padBuffer": @(g_netplay_ui.pad_buffer),
        @"hostInputAuthority": @(g_netplay_ui.host_input_authority),
        @"golfMode": @(g_netplay_golf_mode),
        @"isGolfer": @(g_netplay_ui.is_golfer),
        @"golferName": DOLNSString(g_netplay_ui.golfer_name),
        @"bootPending": @(g_netplay_ui.boot_pending),
        @"bootPendingPath": DOLNSString(g_netplay_ui.pending_boot_path),
        @"bootPendingSystem": DOLNSString(g_netplay_ui.pending_boot_system),
        @"stopPending": @(g_netplay_ui.stop_pending),
        @"desyncFrame": @(g_netplay_ui.desync_frame),
        @"desyncPlayer": DOLNSString(g_netplay_ui.desync_player),
        @"digestRunning": @(g_netplay_ui.digest_running),
        @"digestTitle": DOLNSString(g_netplay_ui.digest_title),
        @"digestResults": digest_map,
        @"chunkedActive": @(g_netplay_ui.chunked_active),
        @"chunkedTitle": DOLNSString(g_netplay_ui.chunked_title),
        @"chunkedTotal": @(g_netplay_ui.chunked_total),
        @"players": players,
        @"padMapping": pad_map,
        @"wiimoteMapping": wiimote_map,
        @"chat": chat_items,
        @"revision": @(g_netplay_ui.revision_counter),
      }];
    }
    return DOLNetPlayEncodeJSON(state_dict);
  }
}

extern "C" __attribute__((visibility("default")))
char* neostation_dolphin_netplay_command(const char* command_json)
{
  @autoreleasepool {
    NSDictionary* cmd = DOLNetPlayDecodeJSON(command_json);
    if (!cmd) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_json"});
    const std::string kind = DOLNetPlayString(cmd, @"kind");
    std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
    if (!g_netplay_client)
      return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_connected"});

    if (kind == "chat")
    {
      const std::string message = DOLNetPlayString(cmd, @"message");
      if (message.empty()) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"empty_message"});
      g_netplay_client->SendChatMessage(message);
      g_netplay_ui.PushChat("self", Config::Get(Config::NETPLAY_NICKNAME) + ": " + message);
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "clearStopPending")
    {
      std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
      g_netplay_ui.stop_pending = false;
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "startGame")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      DOLClearAchievementSession();
      const PowerPC::CPUCore preferred_cpu =
          (g_jit_handshake.load() && g_executable_probe.load()) ? PowerPC::CPUCore::JITARM64
                                                                : PowerPC::CPUCore::CachedInterpreter;
      Config::SetBaseOrCurrent(Config::MAIN_CPU_CORE, preferred_cpu);
      Config::SetBaseOrCurrent(Config::MAIN_GFX_BACKEND, std::string("Metal"));
      const bool ok = g_netplay_server->RequestStartGame();
      return DOLNetPlayEncodeJSON(@{@"ok": @(ok), @"error": ok ? @"" : @"start_failed"});
    }
    if (kind == "stopGame")
    {
      g_netplay_client->RequestStopGame();
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "changeGame")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      const std::string path = DOLNetPlayString(cmd, @"gamePath");
      auto game = DOLNetPlayResolveGameByPath(path);
      if (!game || !game->sync_id) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_game"});
      const bool ok = g_netplay_server->ChangeGame(*game->sync_id, game->netplay_name);
      return DOLNetPlayEncodeJSON(@{@"ok": @(ok), @"error": ok ? @"" : @"change_failed"});
    }
    if (kind == "setBuffer")
    {
      const int raw_buf = cmd[@"buffer"] ? [cmd[@"buffer"] intValue] : 5;
      const u32 buf = static_cast<u32>(std::clamp(raw_buf, 0, 100));
      if (g_netplay_server && !g_netplay_ui.host_input_authority)
        g_netplay_server->AdjustPadBufferSize(buf);
      else
        g_netplay_client->AdjustPadBufferSize(buf);
      {
        std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
        g_netplay_ui.pad_buffer = buf;
        ++g_netplay_ui.revision_counter;
      }
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "setHostInputAuthority")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      const bool enabled = [cmd[@"enabled"] boolValue];
      g_netplay_server->SetHostInputAuthority(enabled);
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "setPadMapping")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      if ([cmd[@"gc"] isKindOfClass:NSArray.class] && [cmd[@"gc"] count] == 4)
      {
        NetPlay::PadMappingArray arr{};
        for (int i = 0; i < 4; ++i) arr[i] = static_cast<NetPlay::PlayerId>([cmd[@"gc"][i] intValue]);
        g_netplay_server->SetPadMapping(arr);
      }
      if ([cmd[@"wii"] isKindOfClass:NSArray.class] && [cmd[@"wii"] count] == 4)
      {
        NetPlay::PadMappingArray arr{};
        for (int i = 0; i < 4; ++i) arr[i] = static_cast<NetPlay::PlayerId>([cmd[@"wii"][i] intValue]);
        g_netplay_server->SetWiimoteMapping(arr);
      }
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "kickPlayer")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      const int pid = [cmd[@"pid"] intValue];
      if (pid <= 1 || pid > 255) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"invalid_pid"});
      g_netplay_server->KickPlayer(static_cast<NetPlay::PlayerId>(pid));
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "computeDigest")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      NetPlay::SyncIdentifier sid{};
      {
        std::lock_guard<std::mutex> lock(g_netplay_ui.mutex);
        sid = g_netplay_ui.selected_game_id;
      }
      const bool ok = g_netplay_server->ComputeGameDigest(sid);
      return DOLNetPlayEncodeJSON(@{@"ok": @(ok), @"error": ok ? @"" : @"digest_failed"});
    }
    if (kind == "abortDigest")
    {
      if (!g_netplay_server) return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"not_hosting"});
      g_netplay_server->AbortGameDigest();
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "requestGolfControl")
    {
      if (cmd[@"pid"])
        g_netplay_client->RequestGolfControl(static_cast<NetPlay::PlayerId>([cmd[@"pid"] intValue]));
      else
        g_netplay_client->RequestGolfControl();
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    if (kind == "reconnectTraversal")
    {
      if (Common::g_TraversalClient) Common::g_TraversalClient->ReconnectToServer();
      return DOLNetPlayEncodeJSON(@{@"ok": @YES, @"error": @""});
    }
    return DOLNetPlayEncodeJSON(@{@"ok": @NO, @"error": @"unknown_command"});
  }
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_netplay_commit_boot(void)
{
  // Hot-boot a queued NetPlay game onto the already-validated Metal surface (JITARM64 or CIR).
  if (!g_initialized || g_cleanup_started || !g_metal_surface)
    return 0;
  const PowerPC::CPUCore target_core =
      (g_jit_handshake.load() && g_executable_probe.load()) ? PowerPC::CPUCore::JITARM64
                                                            : PowerPC::CPUCore::CachedInterpreter;
  std::string boot_path, boot_system;
  std::unique_ptr<BootSessionData> session_data;
  if (!DOLNetPlayConsumePendingBoot(&boot_path, &boot_system, &session_data)) return 0;

  std::unique_ptr<DiscIO::Volume> volume = DiscIO::CreateVolume(boot_path);
  if (!volume || !ExpectedPlatform(volume->GetVolumeType(), boot_system))
  {
    DOLNetPlayBeforeCoreStop();
    return 0;
  }

  // Stop any running solo/previous game while keeping the Metal surface intact.
  const bool was_running = g_running.exchange(false);
  __block bool booted = false;
  __block WindowSystemInfo wsi;
  wsi.type = WindowSystemType::iOS;
  wsi.render_surface = g_metal_surface;
  wsi.render_surface_scale = g_metal_scale > 0.0 ? g_metal_scale : 1.0;

  DiscIO::Volume* vol_ptr = volume.get();
  BootSessionData* session_ptr = session_data.get();
  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();
    if (was_running || !Core::IsUninitialized(system))
    {
      Core::Stop(system);
      Core::Shutdown(system);
    }
    DOLClearAchievementSession();
    g_validated_game = boot_path;
    g_validated_system = boot_system;
    g_game_id = vol_ptr->GetGameID();
    g_gametdb_id = vol_ptr->GetGameTDBID();
    g_game_revision = vol_ptr->GetRevision().value_or(0);
    g_validated_wii_menu = false;

    ApplyConsolePreferences();
    ApplyGraphicsPreferences();
    ConfigurePhysicalControllers();
    SConfig::GetInstance().bBootToPause = true;
    Config::SetBase(Config::MAIN_CPU_CORE, target_core);
    Config::SetCurrent(Config::MAIN_CPU_CORE, target_core);
    Config::SetBase(Config::MAIN_GFX_BACKEND, std::string("Metal"));
    if (target_core == PowerPC::CPUCore::JITARM64)
    {
      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, VertexLoaderType::Native);
    }
    else
    {
      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, VertexLoaderType::Software);
      Config::SetCurrent(Config::GFX_VERTEX_LOADER_TYPE, VertexLoaderType::Software);
      Config::SetCurrent(Config::MAIN_FASTMEM, false);
      Config::SetCurrent(Config::MAIN_FASTMEM_ARENA, false);
      Config::SetCurrent(Config::MAIN_DSP_JIT, false);
    }
    if (!SelectRegionalIPL(boot_path)) return;
    Config::SetBase(Config::GFX_SHADER_CACHE, true);
    Config::SetBase(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, true);

    std::unique_ptr<BootParameters> boot =
        BootParameters::GenerateFromFile(boot_path, std::move(*session_ptr));
    if (boot) booted = BootManager::BootCore(system, std::move(boot), wsi);
  });

  if (!booted || !WaitForCoreToLeaveStarting(std::chrono::seconds(120)))
  {
    Log("netplay.boot_failed", "BootManager did not start the NetPlay image.");
    DOLNetPlayBeforeCoreStop();
    return 0;
  }
  auto& system = Core::System::GetInstance();
  if (Core::IsRunning(system) &&
      Config::Get(Config::MAIN_CPU_CORE) == target_core &&
      system.GetJitInterface().GetCore() != nullptr &&
      g_presenter != nullptr)
  {
    g_running = true;
    DOLHostQueueRunSync(^{
      Core::SetState(Core::System::GetInstance(), Core::State::Running);
    });
    Log("netplay.game_started",
        target_core == PowerPC::CPUCore::JITARM64
            ? "NetPlay game running on JITARM64/Metal."
            : "NetPlay game running on CachedInterpreter (CIR)/Metal.");
    return 1;
  }
  DOLNetPlayBeforeCoreStop();
  return 0;
}

extern "C" __attribute__((visibility("default")))
int32_t neostation_dolphin_netplay_leave(void)
{
  std::lock_guard<std::recursive_mutex> life(g_netplay_lifecycle_mutex);
  DOLNetPlayResetSessionLocked();
  Log("netplay.left", "Left NetPlay session cleanly.");
  return 1;
}
