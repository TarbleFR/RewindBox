// SPDX-License-Identifier: GPL-3.0-or-later
// NeoStation host adapter for ARMSX2 iOS 2.7.0 (962e9eb242). No application/scene delegate,
// URL, shortcut, VPN or detached VM worker is used. Optional interpreter mode is supported
// when LocalDevVPN / StikJIT is unavailable.
#define SDL_MAIN_HANDLED
#include "ARMSX2CoreABI.h"
#include "ARMSX2GraphicsHacks.h"
#include "ARMSX2MetalSettings.h"
#import <Metal/Metal.h>
#import <objc/message.h>
#include <unistd.h>
#include "Runtime/IOSRuntime.h"
#import "Runtime/ARMSX2GameView.h"
#import "ARMSX2Bridge.h"
#include "common/Darwin/DarwinMisc.h"
#include "common/Error.h"
#include "common/FileSystem.h"
#include "common/HostSys.h"
#include "common/Path.h"
#include "pcsx2/Host.h"
#include "pcsx2/LayeredSettingsInterface.h"
#include "ARMSX2RALaunchSettings.h"
#include <memory>
#include "pcsx2/Config.h"
#include "pcsx2/Memory.h"
#include "pcsx2/Patch.h"
#include "pcsx2/GameDatabase.h"
#include "pcsx2/Achievements.h"
#include "pcsx2/VMManager.h"
#include "pcsx2/PerformanceMetrics.h"
#include "pcsx2/no-jit-improvements.h"
#include "pcsx2/CDVD/CDVDcommon.h"
#include "pcsx2/ps2/BiosTools.h"
#include "pcsx2/vtlb.h"
// Build 485 (ABI 8): HD replacement textures (ARMSX2TextureReplacements.inc).
#include "pcsx2/MTGS.h"
#include "pcsx2/GS/GS.h"
#include "pcsx2/GS/GSPerfMon.h"
#include "pcsx2/GS/Renderers/Common/GSDevice.h"
#include "pcsx2/GS/Renderers/Common/GSRenderer.h"
#include "pcsx2/GS/Renderers/HW/GSTextureReplacements.h"
#include "Runtime/TexturePackPaths.h"
#include "Runtime/TexturePackTar.h"
#include "Runtime/TexturePackZstd.h"
#include <map>
#include <os/proc.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <exception>
#include <stdexcept>
#include <vector>
#include <pthread.h>
#include <mutex>
#include <string>
#include <thread>
#include <condition_variable>
#include <signal.h>
#include <setjmp.h>
#include <dispatch/dispatch.h>
#include <sys/stat.h>

#ifndef NEO_ARMSX2_SOURCE_REVISION
#error The exact ARMSX2 source revision must be supplied by the build.
#endif

float NeoARMSX2GetLastPresentGPUTimeMs();

namespace {
struct InterpProfileWindow {
  std::mutex mutex;
  bool initialized = false;
  u64 last_wall_ticks = 0;
  NoJITImprovements::InterpProfileTotals last_totals{};
  float vu1_interp_ms = -1.0f;
  float vu0_interp_ms = -1.0f;
  float iop_interp_ms = -1.0f;
  float ee_block_hit_pct = -1.0f;
  float ee_fast_op_pct = -1.0f;
};
InterpProfileWindow s_interpProfileWindow;

void reset_interp_profile_window() {
  std::lock_guard lock(s_interpProfileWindow.mutex);
  s_interpProfileWindow.initialized = false;
  s_interpProfileWindow.last_wall_ticks = GetCPUTicks();
  NoJITImprovements::ReadInterpProfileTotals(s_interpProfileWindow.last_totals);
  s_interpProfileWindow.vu1_interp_ms = -1.0f;
  s_interpProfileWindow.vu0_interp_ms = -1.0f;
  s_interpProfileWindow.iop_interp_ms = -1.0f;
  s_interpProfileWindow.ee_block_hit_pct = -1.0f;
  s_interpProfileWindow.ee_fast_op_pct = -1.0f;
}

void sample_interp_profile_window(float fps_hint, float vps_hint,
                                  float& vu1_ms, float& vu0_ms, float& iop_ms,
                                  float& hit_pct, float& fast_pct) {
  std::lock_guard lock(s_interpProfileWindow.mutex);
  const u64 now = GetCPUTicks();
  const u64 freq = GetTickFrequency();
  if (!s_interpProfileWindow.initialized || freq == 0) {
    s_interpProfileWindow.initialized = true;
    s_interpProfileWindow.last_wall_ticks = now;
    NoJITImprovements::ReadInterpProfileTotals(s_interpProfileWindow.last_totals);
  } else {
    const u64 dt_ticks = (now >= s_interpProfileWindow.last_wall_ticks)
        ? (now - s_interpProfileWindow.last_wall_ticks) : 0;
    const double dt_sec = static_cast<double>(dt_ticks) / static_cast<double>(freq);
    if (dt_sec >= 0.40) {
      NoJITImprovements::InterpProfileTotals cur{};
      NoJITImprovements::ReadInterpProfileTotals(cur);
      const u64 d_vu1 = (cur.vu1_ticks >= s_interpProfileWindow.last_totals.vu1_ticks)
          ? (cur.vu1_ticks - s_interpProfileWindow.last_totals.vu1_ticks) : 0;
      const u64 d_vu0 = (cur.vu0_ticks >= s_interpProfileWindow.last_totals.vu0_ticks)
          ? (cur.vu0_ticks - s_interpProfileWindow.last_totals.vu0_ticks) : 0;
      const u64 d_iop = (cur.iop_ticks >= s_interpProfileWindow.last_totals.iop_ticks)
          ? (cur.iop_ticks - s_interpProfileWindow.last_totals.iop_ticks) : 0;
      const u64 d_hits = (cur.ee_block_hits >= s_interpProfileWindow.last_totals.ee_block_hits)
          ? (cur.ee_block_hits - s_interpProfileWindow.last_totals.ee_block_hits) : 0;
      const u64 d_misses = (cur.ee_block_misses >= s_interpProfileWindow.last_totals.ee_block_misses)
          ? (cur.ee_block_misses - s_interpProfileWindow.last_totals.ee_block_misses) : 0;
      const u64 d_fast = (cur.ee_fast_ops >= s_interpProfileWindow.last_totals.ee_fast_ops)
          ? (cur.ee_fast_ops - s_interpProfileWindow.last_totals.ee_fast_ops) : 0;
      const u64 d_fb = (cur.ee_fallback_ops >= s_interpProfileWindow.last_totals.ee_fallback_ops)
          ? (cur.ee_fallback_ops - s_interpProfileWindow.last_totals.ee_fallback_ops) : 0;

      const double eff_fps = (std::isfinite(vps_hint) && vps_hint > 0.5f)
          ? static_cast<double>(vps_hint)
          : ((std::isfinite(fps_hint) && fps_hint > 0.5f) ? static_cast<double>(fps_hint) : 1.0);
      const double frames = std::max(1.0, eff_fps * dt_sec);
      const double ticks_to_ms_per_frame = 1000.0 / (static_cast<double>(freq) * frames);
      s_interpProfileWindow.vu1_interp_ms = static_cast<float>(static_cast<double>(d_vu1) * ticks_to_ms_per_frame);
      s_interpProfileWindow.vu0_interp_ms = static_cast<float>(static_cast<double>(d_vu0) * ticks_to_ms_per_frame);
      s_interpProfileWindow.iop_interp_ms = static_cast<float>(static_cast<double>(d_iop) * ticks_to_ms_per_frame);
      const u64 total_blocks = d_hits + d_misses;
      s_interpProfileWindow.ee_block_hit_pct = (total_blocks > 0)
          ? static_cast<float>((static_cast<double>(d_hits) * 100.0) / static_cast<double>(total_blocks))
          : -1.0f;
      const u64 total_ops = d_fast + d_fb;
      s_interpProfileWindow.ee_fast_op_pct = (total_ops > 0)
          ? static_cast<float>((static_cast<double>(d_fast) * 100.0) / static_cast<double>(total_ops))
          : -1.0f;
      s_interpProfileWindow.last_wall_ticks = now;
      s_interpProfileWindow.last_totals = cur;
    }
  }
  vu1_ms = s_interpProfileWindow.vu1_interp_ms;
  vu0_ms = s_interpProfileWindow.vu0_interp_ms;
  iop_ms = s_interpProfileWindow.iop_interp_ms;
  hit_pct = s_interpProfileWindow.ee_block_hit_pct;
  fast_pct = s_interpProfileWindow.ee_fast_op_pct;
}

enum class Phase { Empty, Preparing, Prepared, Booting, Running, Stopping, Exited };
struct Runtime {
  std::mutex mutex;
  std::condition_variable changed;
  pthread_t worker = {};
  bool worker_owned = false; // Joined before retry; never detached.
  Phase phase = Phase::Empty;
  bool stop = false;
  bool boot_requested = false;
  bool initialized = false;
  bool force_interpreter = false;
  // SDL is process-lifetime in the embedded host. ARMSX2Core itself is never
  // dlclosed, so tearing down UIKit's SDL event subsystem between sessions can
  // race controller/render callbacks owned by the loaded core.
  bool sdl_initialized = false;
  std::string failure, data, resources, bios_directory, bios_name, game;
  ARMSX2RALaunchPolicy achievements;
  std::unique_ptr<ARMSX2RALaunchSettings> achievement_base, achievement_secrets, achievement_launch;
  SettingsInterface* previous_command_line = nullptr;
  uint32_t kind = 0;
  uint64_t transaction = 0;
  NeoARMSX2Event event = nullptr;
  void* context = nullptr;
  struct sigaction old_bus = {}, old_segv = {};
  bool signal_snapshot = false;
};
// Intentionally process-lifetime storage. dyld/ObjC frameworks must not be
// unloaded while UIKit/runtime callbacks may still refer to their classes.
Runtime& runtime() { static Runtime* value = new Runtime; return *value; }

int error_out(const std::string& message, char* output, size_t capacity) {
  if (output && capacity) {
    const size_t size = std::min(capacity - 1, message.size());
    memcpy(output, message.data(), size); output[size] = 0;
  }
  return 0;
}
void event(const char* name, const std::string& message = {}) {
  auto& r = runtime();
  if (r.event) r.event(r.context, r.transaction, name, message.c_str());
}
bool stopped() { auto& r=runtime(); std::lock_guard lock(r.mutex); return r.stop; }
bool jit_busy() { return s_vmThreadActive.load(std::memory_order_acquire); }
void fail(const std::string& message) {
  auto& r = runtime();
  { std::lock_guard lock(r.mutex); r.failure = message; r.stop = true; }
  r.changed.notify_all();
  event("failed", message);
}
void folder(std::string& slot, const std::string& root, const char* name) {
  slot = Path::Combine(root, name);
  if (!FileSystem::DirectoryExists(slot.c_str()) && !FileSystem::CreateDirectoryPath(slot.c_str(), false))
    throw std::runtime_error("Cannot create ARMSX2 data directory: " + slot);
}
void repair_shader_paths();
void armsx2_suppress_builtin_osd() {
  EmuConfig.GS.OsdPerformancePos = OsdOverlayPos::None;
  EmuConfig.GS.OsdShowFPS = false;
  EmuConfig.GS.OsdShowSpeed = false;
  EmuConfig.GS.OsdShowCPU = false;
  EmuConfig.GS.OsdShowVersion = false;
  EmuConfig.GS.OsdShowVPS = false;
  EmuConfig.GS.OsdShowGPU = false;
  EmuConfig.GS.OsdShowResolution = false;
  EmuConfig.GS.OsdShowIndicators = false;
  EmuConfig.GS.OsdShowGSStats = false;
  EmuConfig.GS.OsdShowFrameTimes = false;
  EmuConfig.GS.OsdShowHardwareInfo = false;
  EmuConfig.GS.OsdShowSettings = false;
  EmuConfig.GS.OsdShowInputs = false;
  EmuConfig.GS.OsdShowInputRec = false;
  if (MTGS::IsOpen()) MTGS::ApplySettings();
}
void apply_texture_boot_preference();
static void armsx2_configure_moltenvk_env();
static GSRendererType armsx2_resolve_configured_renderer(INISettingsInterface& si, bool* needs_write);
void initialize_settings() {
  auto& r=runtime();
  EmuFolders::DataRoot = r.data;
  EmuFolders::AppRoot = r.resources;
  EmuFolders::Resources = r.resources;
  folder(EmuFolders::Settings,r.data,"inis");
  folder(EmuFolders::Logs,r.data,"logs");
  std::string saves_root; folder(saves_root,r.data,"Saves");
  folder(EmuFolders::Savestates,saves_root,"Savestates");
  folder(EmuFolders::MemoryCards,saves_root,"Memory Cards");
  folder(EmuFolders::Snapshots,r.data,"snaps");
  folder(EmuFolders::Cheats,r.data,"cheats");
  folder(EmuFolders::Patches,r.data,"patches");
  folder(EmuFolders::Cache,r.data,"cache");
  folder(EmuFolders::Covers,r.data,"covers");
  folder(EmuFolders::GameSettings,r.data,"gamesettings");
  folder(EmuFolders::Textures,r.data,"textures");
  folder(EmuFolders::InputProfiles,r.data,"inputprofiles");
  folder(EmuFolders::UserResources,r.data,"resources");
  std::string bios_state; folder(bios_state,r.data,"bios-state");
  EmuFolders::Bios = r.bios_directory; // Read-only external scope belongs to host.

  repair_shader_paths();
  s_settings_interface = new INISettingsInterface(Path::Combine(EmuFolders::Settings,"PCSX2.ini"));
  s_settings_interface->Load();
  s_secrets_settings_interface = new INISettingsInterface(Path::Combine(EmuFolders::Settings,"secrets.ini"));
  s_secrets_settings_interface->Load();
  // Reuse the native INI/authentication infrastructure, but read launch-owned
  // RA values from memory. Saving unrelated settings never writes this token.
  r.achievement_base = std::make_unique<ARMSX2RALaunchSettings>(
      s_settings_interface, r.achievements, ARMSX2RALaunchSettings::Scope::Base);
  r.achievement_secrets = std::make_unique<ARMSX2RALaunchSettings>(
      s_secrets_settings_interface, r.achievements, ARMSX2RALaunchSettings::Scope::Secrets);
  Host::Internal::SetBaseSettingsLayer(r.achievement_base.get());
  Host::Internal::SetSecretsSettingsLayer(r.achievement_secrets.get());
  {
    auto settings_lock = Host::GetSettingsLock();
    // The pinned Host returns its LayeredSettingsInterface here. Use its public
    // command-line layer so per-game files cannot override the app's snapshot.
    auto* layers = static_cast<LayeredSettingsInterface*>(Host::GetSettingsInterface());
    r.previous_command_line = layers->GetLayer(LayeredSettingsInterface::LAYER_CMDLINE);
    r.achievement_launch = std::make_unique<ARMSX2RALaunchSettings>(
        r.previous_command_line, r.achievements, ARMSX2RALaunchSettings::Scope::Launch,
        [layers] {
          // Query current lower layers, including a later per-game INI. The
          // caller already owns Host's settings lock while reading settings.
          return std::vector<SettingsInterface*>{
              layers->GetLayer(LayeredSettingsInterface::LAYER_GAME),
              layers->GetLayer(LayeredSettingsInterface::LAYER_INPUT),
              layers->GetLayer(LayeredSettingsInterface::LAYER_SECRETS),
              layers->GetLayer(LayeredSettingsInterface::LAYER_BASE)};
        });
    layers->SetLayer(LayeredSettingsInterface::LAYER_CMDLINE, r.achievement_launch.get());
  }
  auto& si=*s_settings_interface;
  si.SetStringValue("Folders","Bios",r.bios_directory.c_str());
  si.SetStringValue("Folders","MemoryCards",EmuFolders::MemoryCards.c_str());
  si.SetStringValue("Folders","Savestates",EmuFolders::Savestates.c_str());
  si.SetStringValue("SPU2/Output","Backend","SDL");
  armsx2_configure_moltenvk_env();
  bool write_renderer=false;
  const GSRendererType selected_renderer=armsx2_resolve_configured_renderer(si,&write_renderer);
  if (write_renderer)
    si.SetIntValue("EmuCore/GS","Renderer",static_cast<int>(selected_renderer));
  // RA preferences and credentials are intentionally not copied into this INI.
  // The application migrates legacy files once; every launch uses its snapshot.
  si.SetBoolValue("PINE","Enabled",false);
  si.SetBoolValue("UI","EnableDiscordPresence",false);
  si.SetStringValue("ARMSX2iOS/JIT","ScriptProtocol","universal");
  // Set iPSX2_FORCE_EE_INTERP BEFORE ARMSX2RepairIOSARM64JITSettings so
  // interpreter launches never probe DarwinMisc::IsJITAvailable() (which
  // caches s_jit_mode_detected=true on iOS when CS_DEBUGGED==0) and never
  // overwrite the user's saved recompiler settings in PCSX2.ini.
  DarwinMisc::iPSX2_FORCE_EE_INTERP = r.force_interpreter ? 1 : 0;
  if (!r.force_interpreter)
    setenv("ARMSX2_JIT_PROTOCOL","universal",1);
  ARMSX2EnsureIOSSpeedhackDefaults(&si);
  ARMSX2RepairIOSARM64JITSettings(&si,"neostation");
  ARMSX2ApplyIOSMultitapConfig("neostation");
  ARMSX2SanitizeFrameLimiterConfig("neostation");

  std::vector<std::string> candidates;
  if (!r.bios_name.empty()) candidates.push_back(r.bios_name);
  else {
    @autoreleasepool {
      NSString* directory=[NSString stringWithUTF8String:r.bios_directory.c_str()];
      NSArray<NSString*>* files=[[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];
      for (NSString* file in [files sortedArrayUsingSelector:@selector(compare:)])
        candidates.emplace_back(file.UTF8String);
    }
  }
  bool found=false;
  for (const auto& name:candidates) {
    if (name.empty() || name.find('/')!=std::string::npos) continue;
    u32 version=0,region=0; std::string description,zone;
    const std::string path=Path::Combine(r.bios_directory,name);
    if (IsConsoleBIOS(path.c_str(),version,description,region,zone)) {
      r.bios_name=name; si.SetStringValue("Filenames","BIOS",name.c_str());
      EmuConfig.BaseFilenames.Bios=name; found=true; break;
    }
  }
  if (!found) throw std::runtime_error("No valid PS2 BIOS in the selected bios directory.");
  si.Save();
  VMManager::Internal::LoadStartupSettings();
  EmuFolders::Bios=r.bios_directory;
  EmuConfig.BaseFilenames.Bios=r.bios_name;
  EmuConfig.GS.Renderer=selected_renderer;
  ARMSX2ConfigureImGuiFonts("neostation");
  DarwinMisc::SetJITActivityQuery(&jit_busy);
}

void vm_worker() {
  auto& r=runtime();
  s_cpuThreadId=std::this_thread::get_id();
  { std::lock_guard lock(s_vmMutex); s_vmThreadCreated=true; }
  bool cpu_initialized=false;
  @autoreleasepool {
    try {
      initialize_settings();
      if (stopped()) throw std::runtime_error("ARMSX2 preparation cancelled.");
      if (!r.force_interpreter && !DarwinMisc::IsJITAvailable())
        throw std::runtime_error("ARMSX2 JIT is unavailable.");
      // SysMemory installs its page-fault handlers. Restore the previous engine's
      // handlers only after every ARMSX2 CPU/GS worker has terminated.
      r.signal_snapshot=(sigaction(SIGBUS,nullptr,&r.old_bus)==0 && sigaction(SIGSEGV,nullptr,&r.old_segv)==0);
      cpu_initialized=VMManager::Internal::CPUThreadInitialize();
      if (!cpu_initialized) throw std::runtime_error("ARMSX2 CPUThreadInitialize failed.");
      if (!r.force_interpreter) {
        if (DarwinMisc::iPSX2_FORCE_EE_INTERP || !SysMemory::HasCodeMemory() ||
            DarwinMisc::g_code_rw_base==0 || DarwinMisc::g_code_rw_size==0)
          throw std::runtime_error("ARMSX2 did not allocate executable JIT memory.");
      } else if (SysMemory::HasCodeMemory()) {
        throw std::runtime_error("ARMSX2 interpreter mode unexpectedly allocated JIT code memory.");
      }
      {
        std::unique_lock lock(r.mutex);
        r.initialized=true;
        if (!r.stop) r.phase=Phase::Prepared;
        r.changed.notify_all();
        r.changed.wait(lock,[&]{return r.stop || r.boot_requested;});
        if (r.stop) throw std::runtime_error("ARMSX2 launch cancelled before boot.");
        r.phase=Phase::Booting;
      }
      s_vmThreadActive.store(true,std::memory_order_release);
      DarwinMisc::WaitForJITValidation();
      VMBootParameters parameters;
      parameters.fast_boot=(r.kind!=NEO_ARMSX2_BOOT_BIOS);
      // Normal game launches must honor the persisted RA mode. This flag is
      // only for one-off boot flows which intentionally suspend Hardcore.
      parameters.disable_achievements_hardcore_mode=false;
      if (r.kind==NEO_ARMSX2_BOOT_BIOS) {
        // The real PS2 browser/system configuration, with no disc inserted.
        // Shutdown(false) persists the BIOS NVRAM through the upstream path.
        parameters.source_type=CDVD_SourceType::NoDisc;
      } else if (r.kind==NEO_ARMSX2_BOOT_ELF) {
        parameters.elf_override=r.game;
        parameters.source_type=CDVD_SourceType::NoDisc;
      } else {
        parameters.filename=r.game;
        parameters.source_type=CDVD_SourceType::Iso;
      }
      if (vtlb_FastmemAreaUnavailable()) EmuConfig.Cpu.Recompiler.EnableFastmem=false;
      if (r.force_interpreter || DarwinMisc::iPSX2_FORCE_EE_INTERP) {
        // Runtime-only interpreter clamp: keep PCSX2.ini recompiler defaults
        // intact so a later session with LocalDevVPN/StikJIT resumes in JIT.
        EmuConfig.Cpu.Recompiler.EnableEE = false;
        EmuConfig.Cpu.Recompiler.EnableIOP = false;
        EmuConfig.Cpu.Recompiler.EnableVU0 = false;
        EmuConfig.Cpu.Recompiler.EnableVU1 = false;
        EmuConfig.Cpu.Recompiler.EnableFastmem = false;
        EmuConfig.Speedhacks.vuThread = false;
      }
      Error boot_error;
      if (VMManager::Initialize(parameters,&boot_error)!=VMBootResult::StartupSuccess)
        throw std::runtime_error("ARMSX2 boot failed: "+boot_error.GetDescription());
      if (stopped()) throw std::runtime_error("ARMSX2 launch cancelled during boot.");
      // Serial and CRC are known from here: a per-game HD texture choice made in
      // the library reaches this game's INI before its first frame (ABI 8).
      reset_interp_profile_window();
      armsx2_suppress_builtin_osd();
      apply_texture_boot_preference();
      VMManager::SetState(VMState::Running);
      if (VMManager::GetState()!=VMState::Running) throw std::runtime_error("ARMSX2 did not enter Running.");
      { std::lock_guard lock(r.mutex); r.phase=Phase::Running; }
      r.changed.notify_all();
      event("running",r.game);
      while (true) {
        ARMSX2DrainCPUThreadTasks();
        // Transition the VM to Stopping on its owned CPU thread before
        // VMManager::Shutdown. The old loop exited as soon as the stop flag was
        // raised, skipping the normal state transition used by upstream.
        if (s_requestVMStop.load(std::memory_order_acquire) || stopped()) {
          if (VMManager::HasValidVM()) {
            const VMState current=VMManager::GetState();
            if (current!=VMState::Stopping && current!=VMState::Shutdown)
              VMManager::SetState(VMState::Stopping);
          }
          break;
        }
        const VMState state=VMManager::GetState();
        if (state==VMState::Running) VMManager::Execute();
        else if (state==VMState::Stopping || state==VMState::Shutdown) break;
        else {
          std::unique_lock lock(s_vmMutex);
          s_vmCV.wait(lock,[]{
            if (s_requestVMStop.load()) return true;
            std::lock_guard tasks(s_cpuTaskMutex); return !s_cpuTasks.empty();
          });
        }
      }
    } catch (const std::exception& e) { fail(e.what()); }
    catch (...) { fail("Unknown ARMSX2 native exception."); }
    // HasValidVM deliberately excludes Stopping. A stopped execution loop
    // still owns the VM devices until Shutdown closes them and stores Shutdown.
    // CPUThreadShutdown only releases CPU resources; it cannot replace this.
    if (VMManager::HasValidVM() || VMManager::GetState()==VMState::Stopping)
      VMManager::Shutdown(false);
    s_vmThreadActive.store(false,std::memory_order_release);
    DarwinMisc::WaitForJITValidation();
    if (cpu_initialized) VMManager::Internal::CPUThreadShutdown();
    else SysMemory::Release(); // Allocation failure must not retain a half-arena.
    DarwinMisc::iPSX2_FORCE_EE_INTERP = 0;
    if (r.signal_snapshot) {
      sigaction(SIGBUS,&r.old_bus,nullptr); sigaction(SIGSEGV,&r.old_segv,nullptr);
      r.signal_snapshot=false;
    }
    {
      auto settings_lock = Host::GetSettingsLock();
      auto* layers = static_cast<LayeredSettingsInterface*>(Host::GetSettingsInterface());
      if (r.achievement_launch)
        layers->SetLayer(LayeredSettingsInterface::LAYER_CMDLINE, r.previous_command_line);
      r.previous_command_line = nullptr;
      // Initialization setters assert that their layer has never been set.
      // Clear via the same public layer interface before deleting the adapters.
      layers->SetLayer(LayeredSettingsInterface::LAYER_BASE, nullptr);
      layers->SetLayer(LayeredSettingsInterface::LAYER_SECRETS, nullptr);
    }
    r.achievement_launch.reset(); r.achievement_secrets.reset(); r.achievement_base.reset();
    delete s_settings_interface; s_settings_interface=nullptr;
    delete s_secrets_settings_interface; s_secrets_settings_interface=nullptr;
    { std::lock_guard lock(s_vmMutex); s_vmThreadCreated=false; }
    // Complete abandoned CPU tasks so callers cannot remain blocked on teardown.
    { std::lock_guard lock(s_cpuTaskMutex);
      for (auto& task:s_cpuTasks) {
        { std::lock_guard t(task->mutex); task->complete=true; }
        task->cv.notify_all();
      }
      s_cpuTasks.clear();
    }
    { std::lock_guard lock(r.mutex); r.initialized=false; r.phase=Phase::Exited; }
    r.changed.notify_all(); s_vmCV.notify_all(); event("stopped");
  }
}

void* create_view(char* error,size_t capacity) {
  if (![NSThread isMainThread]) { error_out("create_render_view must run on main.",error,capacity); return nullptr; }
  auto& r=runtime();
  bool initialize_sdl=false;
  { std::lock_guard lock(r.mutex); initialize_sdl=!r.sdl_initialized; }
  if (initialize_sdl) {
    SDL_SetMainReady();
    if (!SDL_InitSubSystem(SDL_INIT_AUDIO|SDL_INIT_GAMEPAD|SDL_INIT_EVENTS)) {
      error_out(std::string("SDL initialization failed: ")+SDL_GetError(),error,capacity); return nullptr;
    }
    std::lock_guard lock(r.mutex); r.sdl_initialized=true;
  }
  // Deliberately do not install the standalone app's persistent GCController
  // dpad handlers: they would steal handlers from NeoStation/other cores.
  [ARMSX2Bridge prepareGameRenderViewForCurrentRenderer];
  return (void*)g_gameRenderView;
}
void release_view() {
  if (![NSThread isMainThread]) return;
  auto& r=runtime();
  { std::lock_guard lock(r.mutex); if(r.phase!=Phase::Empty) return; }
  for(auto& pad:s_gamepads) { if(pad) SDL_CloseGamepad(pad); pad=nullptr; }
  // Do not SDL_QuitSubSystem here. UIKit/GCController event infrastructure is
  // owned for the process lifetime just like this dlopened Objective-C core.
  if (g_gameRenderView) {
    [g_gameRenderView removeFromSuperview];
    [g_gameRenderView release];
    g_gameRenderView=nil;
  }
  memset(g_touchPadState,0,sizeof(g_touchPadState));
}
int prepare(const NeoARMSX2Configuration* config,uint32_t timeout,char* error,size_t capacity) {
  const size_t min_config_size = offsetof(NeoARMSX2Configuration, jit_mode);
  if (!config || config->size<min_config_size || !config->transaction ||
      !config->data_directory || !config->resource_directory || !config->bios_directory ||
      config->data_directory[0]!='/' || config->resource_directory[0]!='/' || config->bios_directory[0]!='/')
    return error_out("Invalid ARMSX2 configuration.",error,capacity);
  const uint32_t requested_jit_mode =
      (config->size >= offsetof(NeoARMSX2Configuration, jit_mode) + sizeof(config->jit_mode))
          ? config->jit_mode
          : NEO_ARMSX2_JIT_MODE_REQUIRED;
  if (requested_jit_mode != NEO_ARMSX2_JIT_MODE_REQUIRED &&
      requested_jit_mode != NEO_ARMSX2_JIT_MODE_INTERPRETER)
    return error_out("Invalid ARMSX2 JIT mode configuration.",error,capacity);
  auto& r=runtime(); std::unique_lock lock(r.mutex);
  if(r.phase!=Phase::Empty || r.worker_owned) return error_out("ARMSX2 still owns a transaction.",error,capacity);
  r.stop=false; r.boot_requested=false; r.force_interpreter=(requested_jit_mode==NEO_ARMSX2_JIT_MODE_INTERPRETER);
  r.failure.clear(); r.game.clear(); r.kind=0;
  r.data=config->data_directory; r.resources=config->resource_directory;
  r.bios_directory=config->bios_directory; r.bios_name=config->bios_filename?config->bios_filename:"";
  r.transaction=config->transaction; r.event=config->event; r.context=config->context;
  r.achievements = ARMSX2RALaunchPolicy::Copy(config->achievements);
  r.phase=Phase::Preparing; s_requestVMStop.store(false);
  pthread_attr_t attributes;
  pthread_attr_init(&attributes);
  const int stack_error=pthread_attr_setstacksize(&attributes,VMManager::EMU_THREAD_STACK_SIZE);
  const int start_error=stack_error ? stack_error : pthread_create(&r.worker,&attributes,
      +[](void*)->void* { vm_worker(); return nullptr; },nullptr);
  pthread_attr_destroy(&attributes);
  if(start_error) { r.phase=Phase::Empty; r.context=nullptr; r.event=nullptr;
    r.achievements.Clear();
    return error_out("Cannot start owned ARMSX2 CPU thread: "+std::to_string(start_error),error,capacity); }
  r.worker_owned=true;
  if (!r.changed.wait_for(lock,std::chrono::milliseconds(timeout),[&]{return r.phase==Phase::Prepared||r.phase==Phase::Exited||!r.failure.empty();})) {
    r.stop=true; r.changed.notify_all();
    return error_out("ARMSX2 memory preparation timed out; cleanup is required before retry.",error,capacity);
  }
  if(r.phase!=Phase::Prepared || !r.failure.empty()) return error_out(r.failure.empty()?"ARMSX2 preparation cancelled.":r.failure,error,capacity);
  return 1;
}
#if defined(__arm64__)
__attribute__((naked, noinline)) static void jit_detach_breakpoint() {
  __asm__("mov x16, #0\n" "brk #0xf00d\n" "ret");
}
#else
static void jit_detach_breakpoint() {}
#endif
int request_jit_detach(char* error,size_t capacity) {
  auto& r=runtime();
  {
    std::lock_guard lock(r.mutex);
    if(r.phase!=Phase::Prepared || !r.initialized || r.stop)
      return error_out("ARMSX2 cannot detach JIT outside Prepared state.",error,capacity);
    if(r.force_interpreter)
      return 1;
  }
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR && defined(__arm64__)
  if (DarwinMisc::GetJitMode() == DarwinMisc::JitMode::Legacy)
    return 1;
  // If the debugger disappeared unexpectedly, catch the local SIGTRAP instead
  // of terminating NeoStation. A real helper advances PC and detaches, so this
  // handler is never invoked on the successful path.
  static thread_local sigjmp_buf detach_context;
  static thread_local volatile sig_atomic_t detach_trapped=0;
  struct sigaction old_action={}, action={};
  action.sa_handler=+[](int){ detach_trapped=1; siglongjmp(detach_context,1); };
  sigemptyset(&action.sa_mask);
  if(sigaction(SIGTRAP,&action,&old_action)!=0)
    return error_out("ARMSX2 could not install detach safety handler.",error,capacity);
  detach_trapped=0;
  if(sigsetjmp(detach_context,1)==0) jit_detach_breakpoint();
  sigaction(SIGTRAP,&old_action,nullptr);
  if(detach_trapped)
    return error_out("ARMSX2 debugger detached before the explicit detach handshake.",error,capacity);
#endif
  return 1;
}
int validate_jit(char* error,size_t capacity) {
  auto& r=runtime(); std::lock_guard lock(r.mutex);
  if(r.phase!=Phase::Prepared || !r.initialized || r.stop)
    return error_out("ARMSX2 post-detach JIT canary failed.",error,capacity);
  if(r.force_interpreter)
    return SysMemory::HasCodeMemory()
        ? error_out("ARMSX2 interpreter mode unexpectedly allocated JIT code memory.",error,capacity)
        : 1;
  if(!SysMemory::HasCodeMemory() || !DarwinMisc::g_code_rw_base || !DarwinMisc::g_code_rw_size ||
      DarwinMisc::iPSX2_FORCE_EE_INTERP || !DarwinMisc::ValidateJITAlive())
    return error_out("ARMSX2 post-detach JIT canary failed.",error,capacity);
  return 1;
}
int boot(const char* path,uint32_t kind,uint32_t timeout,char* error,size_t capacity) {
  const bool bios_only=(kind==NEO_ARMSX2_BOOT_BIOS);
  if (bios_only) {
    if (!path || path[0]!=0)
      return error_out("ARMSX2 BIOS boot must not include a game path.",error,capacity);
  } else if(!path || path[0]!='/' || !FileSystem::FileExists(path) ||
      (kind!=NEO_ARMSX2_BOOT_DISC && kind!=NEO_ARMSX2_BOOT_ELF)) {
    return error_out("ARMSX2 requires an existing absolute ISO/CHD/disc or ELF path.",error,capacity);
  }
  auto& r=runtime(); std::unique_lock lock(r.mutex);
  if(r.phase!=Phase::Prepared || r.stop || r.boot_requested) return error_out("ARMSX2 is not ready for exactly one boot.",error,capacity);
  r.game=path; r.kind=kind; r.boot_requested=true; r.changed.notify_all();
  if(!r.changed.wait_for(lock,std::chrono::milliseconds(timeout),[&]{return r.phase==Phase::Running||r.phase==Phase::Exited||!r.failure.empty();})) {
    r.stop=true; s_requestVMStop.store(true); r.changed.notify_all(); s_vmCV.notify_all();
    return error_out("ARMSX2 boot timed out.",error,capacity);
  }
  return r.phase==Phase::Running && r.failure.empty()?1:error_out(r.failure.empty()?"ARMSX2 boot cancelled.":r.failure,error,capacity);
}
void request_stop() {
  auto& r=runtime();
  {
    std::lock_guard lock(r.mutex);
    r.stop=true;
    if (r.phase!=Phase::Empty && r.phase!=Phase::Exited)
      r.phase=Phase::Stopping;
  }
  s_requestVMStop.store(true); r.changed.notify_all(); s_vmCV.notify_all();
}
int shutdown(uint32_t timeout,char* error,size_t capacity) {
  auto& r=runtime(); request_stop(); std::unique_lock lock(r.mutex);
  if(r.phase==Phase::Empty) return 1;
  if(!r.changed.wait_for(lock,std::chrono::milliseconds(timeout),[&]{return r.phase==Phase::Exited;}))
    return error_out("ARMSX2 cleanup pending: the old worker must terminate before another launch.",error,capacity);
  lock.unlock(); if(r.worker_owned) pthread_join(r.worker,nullptr); lock.lock();
  r.worker_owned=false;
  r.phase=Phase::Empty; r.initialized=false; r.force_interpreter=false; r.context=nullptr; r.event=nullptr;
  r.transaction=0; r.failure.clear(); r.stop=false; r.boot_requested=false;
  r.achievements.Clear();
  return 1;
}
void paused(int value) {
  if(!s_vmThreadActive.load()) return;
  Host::RunOnCPUThread([value]{if(VMManager::HasValidVM()) VMManager::SetState(value?VMState::Paused:VMState::Running);},false);
  s_vmCV.notify_all();
}
void button(uint32_t index,int value) {
  if(index>=16 || !s_vmThreadActive.load()) return;
  Host::RunOnCPUThread([index,value]{[ARMSX2Bridge setPadButton:(ARMSX2PadButton)index pressed:value!=0];},false);
  s_vmCV.notify_all();
}
void sticks(float lx,float ly,float rx,float ry) {
  if(!s_vmThreadActive.load() || !std::isfinite(lx)||!std::isfinite(ly)||!std::isfinite(rx)||!std::isfinite(ry))return;
  Host::RunOnCPUThread([=]{[ARMSX2Bridge setLeftStickX:std::clamp(lx,-1.f,1.f) Y:std::clamp(ly,-1.f,1.f)];
    [ARMSX2Bridge setRightStickX:std::clamp(rx,-1.f,1.f) Y:std::clamp(ry,-1.f,1.f)];},false);
  s_vmCV.notify_all();
}

bool has_running_game() {
  return s_vmThreadActive.load(std::memory_order_acquire) && VMManager::HasValidVM();
}
float get_upscale_multiplier() {
  if(!has_running_game()) return 1.0f;
  const float global=[ARMSX2Bridge getINIFloat:@"EmuCore/GS" key:@"upscale_multiplier" defaultValue:1.0f];
  return [ARMSX2Bridge getPerGameINIFloat:@"EmuCore/GS" key:@"upscale_multiplier" defaultValue:global forISO:nil];
}
uint32_t aspect_index(NSString* value) {
  if([value isEqualToString:@"4:3"]) return 1;
  if([value isEqualToString:@"16:9"]) return 2;
  if([value isEqualToString:@"10:7"]) return 3;
  if([value isEqualToString:@"Stretch"]) return 4;
  return 0;
}
uint32_t get_aspect_ratio() {
  if(!has_running_game()) return 0;
  NSString* global=[ARMSX2Bridge getINIString:@"EmuCore/GS" key:@"AspectRatio" defaultValue:@"Auto 4:3/3:2"];
  NSString* value=[ARMSX2Bridge getPerGameINIString:@"EmuCore/GS" key:@"AspectRatio" defaultValue:global forISO:nil];
  return aspect_index(value);
}
// The launch policy closes the login-pending window; native state remains the
// authority reported as hardcoreActive. Only call under the RA lock/CPU thread.
bool hardcore_restrictions_active() {
  return runtime().achievements.HardcoreGuard() || Achievements::IsHardcoreModeActive();
}
int get_cheats_enabled() {
  if(!has_running_game()) return 0;
  bool enabled=false;
  Host::RunOnCPUThread([&] { enabled=EmuConfig.EnableCheats; },true);
  return enabled ? 1 : 0;
}
int set_upscale_multiplier(float value,char* error,size_t capacity) {
  if(!has_running_game()) return error_out("ARMSX2 game settings require a running game.",error,capacity);
  if(!std::isfinite(value) || value<0.25f || value>8.0f)
    return error_out("ARMSX2 internal resolution must be between 0.25x and 8x.",error,capacity);
  [ARMSX2Bridge setPerGameINIFloat:@"EmuCore/GS" key:@"upscale_multiplier" value:value forISO:nil];
  [ARMSX2Bridge applyGraphicsSettingsNow];
  Host::RunOnCPUThread([] { armsx2_suppress_builtin_osd(); }, false);
  return 1;
}
int set_aspect_ratio(uint32_t value,char* error,size_t capacity) {
  if(!has_running_game()) return error_out("ARMSX2 game settings require a running game.",error,capacity);
  static NSString* values[] = {@"Auto 4:3/3:2",@"4:3",@"16:9",@"10:7",@"Stretch"};
  if(value>=5) return error_out("Unsupported ARMSX2 aspect ratio.",error,capacity);
  [ARMSX2Bridge setPerGameINIString:@"EmuCore/GS" key:@"AspectRatio" value:values[value] forISO:nil];
  [ARMSX2Bridge applyGraphicsSettingsNow];
  Host::RunOnCPUThread([] { armsx2_suppress_builtin_osd(); }, false);
  return 1;
}
int set_cheats_enabled(int enabled,char* error,size_t capacity) {
  if(!has_running_game()) return error_out("ARMSX2 cheats require a running game.",error,capacity);
  bool applied=false, hardcore_blocked=false;
  Host::RunOnCPUThread([&] {
    if(enabled && hardcore_restrictions_active()) { hardcore_blocked=true; return; }
    [ARMSX2Bridge setPerGameINIBool:@"EmuCore" key:@"EnableCheats" value:enabled!=0 forISO:nil];
    VMManager::ReloadGameSettings();
    armsx2_suppress_builtin_osd();
    Patch::ReloadPatches(VMManager::GetDiscSerial(),VMManager::GetDiscCRC(),true,true,true,true);
    Patch::UpdateActivePatches(true,true,true,true);
    applied=(EmuConfig.EnableCheats==(enabled!=0));
  },true);
  return applied ? 1 : error_out(hardcore_blocked ? "hardcore_blocked" :
      "ARMSX2 could not apply the cheats setting.",error,capacity);
}
int reload_cheats(char* error,size_t capacity) {
  if(!has_running_game()) return error_out("ARMSX2 cheats require a running game.",error,capacity);
  Host::RunOnCPUThread([] {
    VMManager::ReloadGameSettings();
    armsx2_suppress_builtin_osd();
    Patch::ReloadPatches(VMManager::GetDiscSerial(),VMManager::GetDiscCRC(),true,true,true,true);
    Patch::UpdateActivePatches(true,true,true,true);
  },true);
  return 1;
}

#include "ARMSX2Patches.inc"

int has_save_state(uint32_t slot) {
  if(!has_running_game() || slot<1 || slot>10) return 0;
  for(ARMSX2SaveStateSlotInfo* info in [ARMSX2Bridge saveStateSlots])
    if((uint32_t)info.slot==slot) return info.occupied ? 1 : 0;
  return 0;
}
int state_operation(bool load,uint32_t slot,uint32_t timeout,char* error,size_t capacity) {
  if(!has_running_game()) return error_out("ARMSX2 save states require a running game.",error,capacity);
  if(slot<1 || slot>10) return error_out("ARMSX2 save-state slot must be between 1 and 10.",error,capacity);
  if(load) {
    const auto achievements_lock=Achievements::GetLock();
    if(hardcore_restrictions_active())
      return error_out("hardcore_blocked",error,capacity);
  }
  __block BOOL success=NO;
  dispatch_semaphore_t done=dispatch_semaphore_create(0);
  void (^completion)(BOOL, NSString* _Nullable, NSString* _Nullable)=^(BOOL ok, NSString* _Nullable, NSString* _Nullable){
    success=ok;
    dispatch_semaphore_signal(done);
  };
  // The embedded menu keeps its existing slot behavior; it has no undo UI.
  if(load) [ARMSX2Bridge loadStateFromSlot:(NSInteger)slot expectedModified:nil keepingUndo:NO completion:completion];
  else [ARMSX2Bridge saveStateToSlot:(NSInteger)slot completion:completion];
  const int64_t nanos=(int64_t)std::max<uint32_t>(timeout,1000u)*NSEC_PER_MSEC;
  if(dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,nanos))!=0)
    return error_out(load ? "ARMSX2 load state timed out." : "ARMSX2 save state timed out.",error,capacity);
  if(!success)
    return error_out(load ? "ARMSX2 could not load the selected state." : "ARMSX2 could not save the selected state.",error,capacity);
  return 1;
}
int save_state(uint32_t slot,uint32_t timeout,char* error,size_t capacity) {
  return state_operation(false,slot,timeout,error,capacity);
}
int load_state(uint32_t slot,uint32_t timeout,char* error,size_t capacity) {
  return state_operation(true,slot,timeout,error,capacity);
}

int get_retroachievements_state_json(char* output,size_t capacity) {
  if(!output || capacity<2 || !has_running_game()) return 0;
  @autoreleasepool {
    NSDictionary* state=[ARMSX2Bridge retroAchievementsState];
    if(![state isKindOfClass:NSDictionary.class] || ![NSJSONSerialization isValidJSONObject:state]) return 0;
    NSData* data=[NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    if(!data || data.length+1>capacity) return 0;
    memcpy(output,data.bytes,data.length); output[data.length]=0;
    return 1;
  }
}
// All GS-setting operations use the existing upstream INI and apply paths.
// Never write BIOS bytes, arbitrary INI keys or a global performance preset.
int get_graphics_hacks_json(char* output,size_t capacity) {
  if (!output || capacity<2 || !has_running_game()) return 0;
  NSData* encoded=nil;
  Host::RunOnCPUThread([&]{
    @autoreleasepool {
      const BOOL available=VMManager::HasValidVM() &&
          [ARMSX2Bridge perGameIdentityKeyForCurrentGame].length>0;
      NSMutableArray* entries=[NSMutableArray array];
      if (available) {
        NSDictionary* effective=[ARMSX2Bridge graphicsHackState];
        for (const auto& hack : kNeoARMSX2GraphicsHacks) {
          NSString* key=[NSString stringWithUTF8String:hack.key];
          const BOOL overridden=[ARMSX2Bridge hasPerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
          const int configured=overridden ?
              ([ARMSX2Bridge getPerGameINIBool:@"EmuCore/GS" key:key defaultValue:NO forISO:nil] ? 1 : 0) : -1;
          NSMutableDictionary* entry=[@{
            @"key":key, @"english":[NSString stringWithUTF8String:hack.english],
            @"french":[NSString stringWithUTF8String:hack.french], @"value":@(configured),
          } mutableCopy];
          NSDictionary* state=effective[key];
          if ([state isKindOfClass:NSDictionary.class]) entry[@"runtime"]=state;
          if ([key isEqualToString:@"UserHacks"])
            entry[@"runtime"]=@{@"effective":@(EmuConfig.GS.ManualUserHacks ? 1 : 0), @"reason":@0};
          [entries addObject:entry];
          [entry release];
        }
      }
      // The core is MRC; retain bytes across the CPU thread's autorelease pool.
      encoded=[[NSJSONSerialization dataWithJSONObject:@{
        @"available":@(available), @"items":entries
      } options:0 error:nil] retain];
    }
  },true);
  if (!encoded) return 0;
  const BOOL fits=encoded.length+1<=capacity;
  if (fits) { memcpy(output,encoded.bytes,encoded.length); output[encoded.length]=0; }
  [encoded release];
  return fits ? 1 : 0;
}
int set_graphics_hack(const char* name,int value,char* error,size_t capacity) {
  if (!name || !NeoARMSX2ValidGraphicsHack(name,value))
    return error_out("Unsupported ARMSX2 graphics hack or value.",error,capacity);
  if (!has_running_game())
    return error_out("Graphics hacks require a running game.",error,capacity);
  BOOL success=NO;
  Host::RunOnCPUThread([&]{
    @autoreleasepool {
      if (!VMManager::HasValidVM() || ![ARMSX2Bridge perGameIdentityKeyForCurrentGame].length) return;
      NSString* key=[NSString stringWithUTF8String:name];
      if (value==-1) {
        [ARMSX2Bridge deletePerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
      } else {
        [ARMSX2Bridge setPerGameINIBool:@"EmuCore/GS" key:key value:value!=0 forISO:nil];
      }
      // The upstream per-game writer derives UserHackOverrides from keys
      // present in this game's INI. Its global pin setter is intentionally NOT
      // used here: changing one game must not alter every other game's hacks.
      // The writer also coalesces and queues the native per-game reload.
      const BOOL present=[ARMSX2Bridge hasPerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
      success=value==-1 ? !present : present &&
          [ARMSX2Bridge getPerGameINIBool:@"EmuCore/GS" key:key defaultValue:NO forISO:nil]==(value!=0);
    }
  },true);
  return success ? 1 : error_out("ARMSX2 could not persist this game's graphics hack.",error,capacity);
}

#include "ARMSX2GraphicsAssets.inc"
#include "ARMSX2BlendingAccuracy.inc"
#include "ARMSX2TextureReplacements.inc"
#include "ARMSX2MetalSettings.inc"

int get_stats(NeoARMSX2Stats* out) {
  const size_t base_size = offsetof(NeoARMSX2Stats, target_fps);
  if (!out || out->size < base_size || !has_running_game()) return 0;
  const size_t caller_size = out->size;
  const size_t write_size = std::min<size_t>(caller_size, sizeof(NeoARMSX2Stats));
  std::memset(out, 0, write_size);
  out->size = static_cast<uint32_t>(write_size);
  auto finite_or = [](float v, float fallback) -> float {
    return std::isfinite(v) ? v : fallback;
  };
  out->fps = finite_or(PerformanceMetrics::GetFPS(), -1.0f);
  out->vps = finite_or(PerformanceMetrics::GetAvgVPS(), -1.0f);
  out->speed_pct = finite_or(PerformanceMetrics::GetSpeed(), -1.0f);
  out->frame_ms = finite_or(PerformanceMetrics::GetAverageFrameTime(), -1.0f);
  const auto& hist = PerformanceMetrics::GetFrameTimeHistory();
  std::vector<float> samples;
  samples.reserve(PerformanceMetrics::NUM_FRAME_TIME_SAMPLES);
  for (float ms : hist) {
    if (std::isfinite(ms) && ms > 0.0f && ms < 10000.0f) samples.push_back(ms);
  }
  if (!samples.empty()) {
    std::sort(samples.begin(), samples.end());
    const size_t idx = std::min(samples.size() - 1,
        (size_t)std::ceil(static_cast<double>(samples.size()) * 0.99) - 1);
    out->p99_ms = samples[idx];
  } else {
    out->p99_ms = -1.0f;
  }
  PerformanceMetrics::WindowSnapshot win;
  const bool has_win = PerformanceMetrics::TryGetWindowSnapshot(&win);
  const bool timer_ok = has_win ? win.has_gpu_timer : PerformanceMetrics::HasGPUTimer();
  out->gpu_timer_ok = timer_ok ? 1u : 0u;
  if (timer_ok) {
    out->gpu_ms = finite_or(has_win ? win.gpu_ms : PerformanceMetrics::GetGPUAverageTime(), -1.0f);
  } else {
    out->gpu_ms = -1.0f;
  }
  out->gs_ms = finite_or(has_win ? win.gs_ms : PerformanceMetrics::GetGSThreadAverageTime(), -1.0f);
  out->ee_ms = finite_or(has_win ? win.ee_ms : static_cast<float>(PerformanceMetrics::GetCPUThreadAverageTime()), -1.0f);
  out->upscale_multiplier = EmuConfig.GS.UpscaleMultiplier > 0.0f ? EmuConfig.GS.UpscaleMultiplier : 1.0f;
  const RenderAPI api_kind = GSGetCurrentRenderAPI();
  if (api_kind == RenderAPI::Metal) out->renderer = NEO_ARMSX2_RENDERER_METAL;
  else if (api_kind == RenderAPI::Vulkan) out->renderer = NEO_ARMSX2_RENDERER_VULKAN;
  else if (!GSIsHardwareRenderer()) out->renderer = NEO_ARMSX2_RENDERER_SOFTWARE;
  else out->renderer = static_cast<int32_t>(GSGetCurrentRenderer());
  out->jit_active = CHECK_EEREC ? 1u : 0u;
  const size_t ext_size = offsetof(NeoARMSX2Stats, disc_serial) + sizeof(out->disc_serial);
  if (write_size >= ext_size) {
    out->target_fps = finite_or(VMManager::GetFrameRate(), -1.0f);
    out->present_gpu_ms = (api_kind == RenderAPI::Metal)
        ? finite_or(NeoARMSX2GetLastPresentGPUTimeMs(), -1.0f)
        : -1.0f;
    out->vu_ms = finite_or(PerformanceMetrics::GetVUThreadAverageTime(), -1.0f);
    out->draw_calls = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::DrawCalls)), -1.0f);
    out->render_passes = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::RenderPasses)), -1.0f);
    out->barriers = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::Barriers)), -1.0f);
    out->texture_uploads = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::TextureUploads)), -1.0f);
    out->texture_copies = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::TextureCopies)), -1.0f);
    out->readbacks = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::Readbacks)), -1.0f);
    out->gpu_waits = finite_or(
        has_win ? win.gpu_waits_per_frame : static_cast<float>(g_perfmon.Get(GSPerfMon::GpuBlockingWaits)),
        -1.0f);
    out->pipeline_switches = finite_or(static_cast<float>(g_perfmon.Get(GSPerfMon::PipelineSwitches)), -1.0f);
    out->metalfx_active =
        (api_kind == RenderAPI::Metal && EmuConfig.GS.Upscaler == GSUpscaler::MetalFXSpatial) ? 1u : 0u;
    out->disc_crc = VMManager::GetDiscCRC();
    const std::string serial = VMManager::GetDiscSerial();
    if (!serial.empty()) {
      const size_t n = std::min(serial.size(), sizeof(out->disc_serial) - 1);
      std::memcpy(out->disc_serial, serial.data(), n);
      out->disc_serial[n] = '\0';
    }
  }
  if (write_size >= sizeof(NeoARMSX2Stats)) {
    if (!CHECK_EEREC) {
      sample_interp_profile_window(out->fps, out->vps,
                                   out->vu1_interp_ms, out->vu0_interp_ms, out->iop_interp_ms,
                                   out->ee_block_hit_pct, out->ee_fast_op_pct);
    } else {
      out->vu1_interp_ms = -1.0f;
      out->vu0_interp_ms = -1.0f;
      out->iop_interp_ms = -1.0f;
      out->ee_block_hit_pct = -1.0f;
      out->ee_fast_op_pct = -1.0f;
    }
  }
  return 1;
}

const NeoARMSX2API api={sizeof(NeoARMSX2API),NEO_ARMSX2_ABI_VERSION,NEO_ARMSX2_SOURCE_REVISION,
  create_view,release_view,prepare,request_jit_detach,validate_jit,boot,request_stop,shutdown,paused,button,sticks,
  get_upscale_multiplier,get_aspect_ratio,get_cheats_enabled,set_upscale_multiplier,set_aspect_ratio,
  set_cheats_enabled,reload_cheats,get_available_patches_json,set_patch_state,
  has_save_state,save_state,load_state,
  get_retroachievements_state_json,
  get_graphics_hacks_json,set_graphics_hack,
  get_graphics_assets_json,set_shader_preset,set_performance_overlay,install_shader_pack,
  get_blending_accuracy_json,set_blending_accuracy,
  get_texture_replacements_json,set_texture_replacements,reload_texture_replacements,
  set_texture_boot_preferences,expand_texture_archive,
  get_graphics_settings_json,set_graphics_setting,get_stats};
}
extern "C" bool ARMSX2_IsIdleVMPrewarmResolved() { return false; } // No autonomous prewarm in NeoStation.
extern "C" const NeoARMSX2API* NeoARMSX2_GetAPI(uint32_t version) {
  return version==NEO_ARMSX2_ABI_VERSION?&api:nullptr;
}
