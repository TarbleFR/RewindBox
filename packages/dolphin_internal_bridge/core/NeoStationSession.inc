// NeoStation session preferences and upstream DolphiniOS input profiles.
// SPDX-License-Identifier: GPL-2.0-or-later
enum class DOLManualSlotOverride : uint8_t
{
  None = 0,
  ForceTouchscreen = 1,
  ForceDisabled = 2,
};

std::string g_input_modes[2][4];
std::string g_remembered_physical_devices[2][4];
DOLManualSlotOverride g_manual_slot_override[2][4] = {};
std::vector<std::string> g_last_physical_devices;
bool g_slot_memory_loaded = false;
std::string g_last_logged_slot_summary;
std::atomic<uint32_t> g_telemetry_physical_count{0};
std::atomic<uint32_t> g_telemetry_gc_ports_mask{1};
std::atomic<uint32_t> g_telemetry_wii_ports_mask{1};

void ResetInputProfiles()
{
  for (auto& system : g_input_modes)
    for (auto& mode : system) mode.clear();
  for (auto& system : g_manual_slot_override)
    for (auto& manual : system) manual = DOLManualSlotOverride::None;
  g_last_logged_slot_summary.clear();
}

std::string SessionPreferencesPath()
{
  return g_user_directory + "/Config/NeoStationSession.ini";
}

void ApplyCorePreferences()
{
  // Explicit user choices in NeoStationSession.ini override base Dolphin.ini and
  // game INIs on boot; RetroAchievements Hardcore overrides are applied after this.
  Common::IniFile preferences;
  if (!preferences.Load(SessionPreferencesPath())) return;
  if (auto* core = preferences.GetSection("Core"))
  {
    int value = 0;
    if (core->Get("dualCore", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_CPU_THREAD, value != 0);
      Config::SetCurrent(Config::MAIN_CPU_THREAD, value != 0);
    }
    if (core->Get("syncGpu", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_SYNC_GPU, value != 0);
      Config::SetCurrent(Config::MAIN_SYNC_GPU, value != 0);
    }
    if (core->Get("syncOnSkipIdle", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_SYNC_ON_SKIP_IDLE, value != 0);
      Config::SetCurrent(Config::MAIN_SYNC_ON_SKIP_IDLE, value != 0);
    }
    if (core->Get("cpuClockPercent", &value) &&
        (value == 0 || (value >= 50 && value <= 300)))
    {
      const bool enabled = value != 0 && value != 100;
      const float clock = enabled ? static_cast<float>(value) / 100.0f : 1.0f;
      Config::SetBase(Config::MAIN_OVERCLOCK_ENABLE, enabled);
      Config::SetCurrent(Config::MAIN_OVERCLOCK_ENABLE, enabled);
      Config::SetBase(Config::MAIN_OVERCLOCK, clock);
      Config::SetCurrent(Config::MAIN_OVERCLOCK, clock);
    }
    if (core->Get("emulationSpeedPercent", &value) &&
        (value == 0 || (value >= 50 && value <= 200)))
    {
      const float speed = static_cast<float>(value) / 100.0f;
      Config::SetBase(Config::MAIN_EMULATION_SPEED, speed);
      Config::SetCurrent(Config::MAIN_EMULATION_SPEED, speed);
    }
    if (core->Get("fastDiscSpeed", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_FAST_DISC_SPEED, value != 0);
      Config::SetCurrent(Config::MAIN_FAST_DISC_SPEED, value != 0);
    }
    if (core->Get("mmu", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_MMU, value != 0);
      Config::SetCurrent(Config::MAIN_MMU, value != 0);
    }
  }
  if (auto* audio = preferences.GetSection("Audio"))
  {
    int value = 0;
    if (audio->Get("dspHle", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_DSP_HLE, value != 0);
      Config::SetCurrent(Config::MAIN_DSP_HLE, value != 0);
    }
    if (audio->Get("audioFillGaps", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_AUDIO_FILL_GAPS, value != 0);
      Config::SetCurrent(Config::MAIN_AUDIO_FILL_GAPS, value != 0);
    }
    if (audio->Get("audioVolume", &value) && value >= 0 && value <= 100)
    {
      Config::SetBase(Config::MAIN_AUDIO_VOLUME, value);
      Config::SetCurrent(Config::MAIN_AUDIO_VOLUME, value);
    }
    if (audio->Get("audioMuted", &value) && value >= 0 && value <= 1)
    {
      Config::SetBase(Config::MAIN_AUDIO_MUTED, value != 0);
      Config::SetCurrent(Config::MAIN_AUDIO_MUTED, value != 0);
    }
  }
}

void ApplyConsolePreferences()
{
  Common::IniFile preferences;
  if (!preferences.Load(SessionPreferencesPath())) return;
  auto* console = preferences.GetOrCreateSection("Console");
  int value = -1;
  if (console->Get("WiiLanguage", &value, -1) && value >= 0 && value <= 9)
    Config::SetBase(Config::SYSCONF_LANGUAGE, static_cast<u32>(value));
  if (console->Get("GCLanguage", &value, -1) && value >= 0 && value <= 5)
    Config::SetBase(Config::MAIN_GC_LANGUAGE, value);
  // The upstream loader refuses to write a running NAND. Called after join
  // during restart/shutdown, and before boot during initialization.
  if (!Core::IsRunning(Core::System::GetInstance())) Config::Save();
}

void ApplyGraphicsPreferences()
{
  // A game INI can override the base GFX.ini. Explicit in-game choices must
  // also populate CurrentRun on the next boot, which has higher priority.
  Common::IniFile preferences;
  if (!preferences.Load(SessionPreferencesPath())) return;
  auto* graphics = preferences.GetOrCreateSection("Graphics");
  int value = 0;
  if (graphics->Get("resolution", &value) && value >= 1 && value <= 4)
  {
    Config::SetBase(Config::GFX_EFB_SCALE, value);
    Config::SetCurrent(Config::GFX_EFB_SCALE, value);
  }
  if (graphics->Get("aspect", &value) && value >= 0 && value <= 3)
  {
    Config::SetBase(Config::GFX_ASPECT_RATIO, static_cast<AspectMode>(value));
    Config::SetCurrent(Config::GFX_ASPECT_RATIO, static_cast<AspectMode>(value));
  }
  if (graphics->Get("vsync", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_VSYNC, value != 0);
    Config::SetCurrent(Config::GFX_VSYNC, value != 0);
  }
  if (graphics->Get("anisotropy", &value) && value >= -1 && value <= 4)
  {
    Config::SetBase(Config::GFX_ENHANCE_MAX_ANISOTROPY, static_cast<AnisotropicFilteringMode>(value));
    Config::SetCurrent(Config::GFX_ENHANCE_MAX_ANISOTROPY, static_cast<AnisotropicFilteringMode>(value));
  }
  if (graphics->Get("metalFxUpscaling", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_MTL_METALFX_UPSCALING, value != 0);
    Config::SetCurrent(Config::GFX_MTL_METALFX_UPSCALING, value != 0);
  }
  if (graphics->Get("metalFxFrameGen", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_MTL_METALFX_FRAME_INTERPOLATION, value != 0);
    Config::SetCurrent(Config::GFX_MTL_METALFX_FRAME_INTERPOLATION, value != 0);
  }
  if (graphics->Get("gpuTextureDecoding", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_ENABLE_GPU_TEXTURE_DECODING, value != 0);
    Config::SetCurrent(Config::GFX_ENABLE_GPU_TEXTURE_DECODING, value != 0);
  }
  if (graphics->Get("shaderCompilationMode", &value) && value >= 0 && value <= 3)
  {
    Config::SetBase(Config::GFX_SHADER_COMPILATION_MODE, static_cast<ShaderCompilationMode>(value));
    Config::SetCurrent(Config::GFX_SHADER_COMPILATION_MODE, static_cast<ShaderCompilationMode>(value));
  }
  if (graphics->Get("msaa", &value) && (value == 1 || value == 2 || value == 4))
  {
    Config::SetBase(Config::GFX_MSAA, static_cast<u32>(value));
    Config::SetCurrent(Config::GFX_MSAA, static_cast<u32>(value));
  }
  if (graphics->Get("ssaa", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_SSAA, value != 0);
    Config::SetCurrent(Config::GFX_SSAA, value != 0);
  }
  if (graphics->Get("forceTrueColor", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_ENHANCE_FORCE_TRUE_COLOR, value != 0);
    Config::SetCurrent(Config::GFX_ENHANCE_FORCE_TRUE_COLOR, value != 0);
  }
  if (graphics->Get("pixelLighting", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_ENABLE_PIXEL_LIGHTING, value != 0);
    Config::SetCurrent(Config::GFX_ENABLE_PIXEL_LIGHTING, value != 0);
  }
  if (graphics->Get("disableCopyFilter", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_ENHANCE_DISABLE_COPY_FILTER, value != 0);
    Config::SetCurrent(Config::GFX_ENHANCE_DISABLE_COPY_FILTER, value != 0);
  }
  if (graphics->Get("disableFog", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_DISABLE_FOG, value != 0);
    Config::SetCurrent(Config::GFX_DISABLE_FOG, value != 0);
  }
  if (graphics->Get("widescreenHack", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_WIDESCREEN_HACK, value != 0);
    Config::SetCurrent(Config::GFX_WIDESCREEN_HACK, value != 0);
  }
  if (graphics->Get("backendMultithreading", &value) && value >= 0 && value <= 1)
  {
    Config::SetBase(Config::GFX_BACKEND_MULTITHREADING, value != 0);
    Config::SetCurrent(Config::GFX_BACKEND_MULTITHREADING, value != 0);
  }
  auto* hacks = preferences.GetOrCreateSection("Hacks");
  bool enabled = false;
#define APPLY_NEOSTATION_HACK(name, setting)                                      \
  if (hacks->Get(name, &enabled))                                                 \
  {                                                                               \
    Config::SetBase(setting, enabled);                                             \
    Config::SetCurrent(setting, enabled);                                          \
  }
  APPLY_NEOSTATION_HACK("viSkip", Config::GFX_HACK_VI_SKIP);
  APPLY_NEOSTATION_HACK("efbAccess", Config::GFX_HACK_EFB_ACCESS_ENABLE);
  APPLY_NEOSTATION_HACK("efbFormatChanges", Config::GFX_HACK_EFB_EMULATE_FORMAT_CHANGES);
  APPLY_NEOSTATION_HACK("efbCopyToTexture", Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM);
  APPLY_NEOSTATION_HACK("deferEfbCopies", Config::GFX_HACK_DEFER_EFB_COPIES);
  APPLY_NEOSTATION_HACK("fastDepth", Config::GFX_FAST_DEPTH_CALC);
  APPLY_NEOSTATION_HACK("boundingBox", Config::GFX_HACK_BBOX_ENABLE);
  APPLY_NEOSTATION_HACK("vertexRounding", Config::GFX_HACK_VERTEX_ROUNDING);
  APPLY_NEOSTATION_HACK("copyEfbScaled", Config::GFX_HACK_COPY_EFB_SCALED);
  APPLY_NEOSTATION_HACK("immediateXfb", Config::GFX_HACK_IMMEDIATE_XFB);
  APPLY_NEOSTATION_HACK("skipDuplicateXfbs", Config::GFX_HACK_SKIP_DUPLICATE_XFBS);
  APPLY_NEOSTATION_HACK("fastTextureSampling", Config::GFX_HACK_FAST_TEXTURE_SAMPLING);
#undef APPLY_NEOSTATION_HACK
}

std::string InputSection(bool wii, int slot, const std::string& mode)
{
  return std::string(wii ? "Wii" : "GC") + std::to_string(slot + 1) + "." + mode;
}

std::string InputSlotKey(bool wii, int slot)
{
  return std::string(wii ? "Wii" : "GC") + std::to_string(slot + 1);
}

bool DOLIsPhysicalQualifier(const std::string& device_name)
{
  return device_name.rfind("MFi/", 0) == 0;
}

bool DOLIsTouchscreenQualifier(const std::string& device_name)
{
  return device_name == "iOS/0/Touchscreen" || device_name == "iOS/4/Touchscreen";
}

void DOLLoadRememberedSlotsIfNeeded()
{
  if (g_slot_memory_loaded) return;
  g_slot_memory_loaded = true;
  Common::IniFile preferences;
  if (!preferences.Load(SessionPreferencesPath())) return;
  auto* section = preferences.GetSection("InputSlots");
  if (!section) return;
  for (bool wii : {false, true})
  {
    for (int slot = 0; slot < 4; ++slot)
    {
      std::string saved;
      if (section->Get(InputSlotKey(wii, slot), &saved, "") && DOLIsPhysicalQualifier(saved))
        g_remembered_physical_devices[wii][slot] = saved;
    }
  }
}

void DOLSaveRememberedSlots()
{
  Common::IniFile preferences;
  preferences.Load(SessionPreferencesPath());
  auto* section = preferences.GetOrCreateSection("InputSlots");
  bool changed = false;
  for (bool wii : {false, true})
  {
    for (int slot = 0; slot < 4; ++slot)
    {
      const std::string key = InputSlotKey(wii, slot);
      std::string existing;
      section->Get(key, &existing, "");
      if (existing != g_remembered_physical_devices[wii][slot])
      {
        section->Set(key, g_remembered_physical_devices[wii][slot]);
        changed = true;
      }
    }
  }
  if (changed) preferences.Save(SessionPreferencesPath());
}

bool IsDesktopDefault(ControllerEmu::EmulatedController* controller, bool wii)
{
  // Upgrade the unusable keyboard defaults from build 196, preserving custom
  // mappings (including qualified inputs and deliberately cleared bindings).
  std::vector<DOLControlEntry> entries;
  DOLCollectControls(controller, "", entries);
  const std::map<std::string, std::string> buttons = wii ?
      std::map<std::string, std::string>{{"Buttons/A", "`Left Click`"},
          {"Buttons/B", "`Right Click`"}, {"Buttons/1", "`1`"},
          {"Buttons/2", "`2`"}, {"Buttons/-", "Q"}, {"Buttons/+", "E"}} :
      std::map<std::string, std::string>{{"Buttons/A", "`X`"},
          {"Buttons/B", "`Z`"}, {"Buttons/X", "`C`"},
          {"Buttons/Y", "`S`"}, {"Buttons/Z", "`D`"}, {"Buttons/Start", "`Return`"}};
  size_t matches = 0;
  for (const auto& entry : entries)
  {
    const auto& expression = entry.control->control_ref->GetExpression();
    if (expression.find(':') != std::string::npos ||
        expression.find("Button ") != std::string::npos) return false;
    const auto found = buttons.find(entry.id);
    if (found != buttons.end())
    {
      if (expression != found->second) return false;
      ++matches;
    }
  }
  return matches == buttons.size();
}

// Touchscreen devices expose numeric `Button <id>` / `Axis <id>` controls, whereas MFi pads
// use named controls (`Button A`, `L Trigger`) and desktop defaults use keys/mouse (`X`, `Left Click`).
bool DOLHasTouchscreenExpression(const std::string& expression)
{
  auto has_numeric_token = [&](const char* prefix, size_t prefix_len) {
    size_t pos = 0;
    while ((pos = expression.find(prefix, pos)) != std::string::npos)
    {
      const bool valid_start =
          pos == 0 || expression[pos - 1] == '`' || expression[pos - 1] == ':';
      const size_t digit_pos = pos + prefix_len;
      if (valid_start && digit_pos < expression.size() &&
          expression[digit_pos] >= '0' && expression[digit_pos] <= '9')
      {
        return true;
      }
      pos += prefix_len;
    }
    return false;
  };
  return has_numeric_token("Button ", 7) || has_numeric_token("Axis ", 5);
}

bool DOLIsPoisonedTouchSection(const Common::IniFile::Section& section, bool wii)
{
  static constexpr const char* kGcKeys[] = {
      "Buttons/A",       "Buttons/B",       "Buttons/X",       "Buttons/Y",
      "Buttons/Z",       "Buttons/Start",   "D-Pad/Up",        "D-Pad/Down",
      "D-Pad/Left",      "D-Pad/Right",     "Main Stick/Up",   "Main Stick/Down",
      "Main Stick/Left", "Main Stick/Right","C-Stick/Up",      "Triggers/L",
      "Triggers/R",
  };
  static constexpr const char* kWiiKeys[] = {
      "Buttons/A",             "Buttons/B",             "Buttons/1",
      "Buttons/2",             "Buttons/-",             "Buttons/+",
      "D-Pad/Up",              "D-Pad/Down",            "D-Pad/Left",
      "D-Pad/Right",           "Nunchuk/Buttons/C",     "Nunchuk/Buttons/Z",
      "Nunchuk/Stick/Up",      "Classic/Buttons/A",     "Classic/Buttons/B",
      "Classic/Left Stick/Up",
  };
  auto check_keys = [&](const char* const* keys, size_t count) {
    for (size_t i = 0; i < count; ++i)
    {
      std::string expr;
      if (section.Get(keys[i], &expr, "") && DOLHasTouchscreenExpression(expr))
        return false;
    }
    return true;
  };
  return wii ? check_keys(kWiiKeys, std::size(kWiiKeys))
             : check_keys(kGcKeys, std::size(kGcKeys));
}

bool DOLIsPoisonedTouchController(ControllerEmu::EmulatedController* controller, bool wii)
{
  if (!controller) return true;
  if (IsDesktopDefault(controller, wii)) return true;
  std::vector<DOLControlEntry> entries;
  DOLCollectControls(controller, "", entries);
  for (const auto& entry : entries)
  {
    // On Wii, physical profiles augment IR/* and Shake/* with iOS/4/Touchscreen.
    // Ignore those when verifying whether gameplay controls actually bind to Touchscreen.
    if (wii && (entry.id.rfind("IR/", 0) == 0 || entry.id.rfind("Shake/", 0) == 0))
      continue;
    if (DOLHasTouchscreenExpression(entry.control->control_ref->GetExpression()))
      return false;
  }
  return true;
}

void StoreInputProfile(bool wii, int slot)
{
  if (slot < 0 || slot > 3) return;
  auto* config = DOLInputConfig(wii);
  if (!config || slot >= config->GetControllerCount()) return;
  auto* controller = config->GetController(slot);
  if (!controller) return;
  if (g_input_modes[wii][slot].empty())
  {
    if (IsDesktopDefault(controller, wii)) return;
    const auto def = controller->GetDefaultDevice();
    if (def.source == "MFi")
      g_input_modes[wii][slot] = "Physical";
    else if (def.name == "Touchscreen" && !DOLIsPoisonedTouchController(controller, wii))
      g_input_modes[wii][slot] = "Touch";
    else
      return;
  }
  else if (g_input_modes[wii][slot] == "Touch" &&
           DOLIsPoisonedTouchController(controller, wii))
  {
    return;
  }
  Common::IniFile profiles;
  profiles.Load(SessionPreferencesPath());
  controller->SaveConfig(
      profiles.GetOrCreateSection(InputSection(wii, slot, g_input_modes[wii][slot])));
  profiles.Save(SessionPreferencesPath());
}

bool DOLIsGameCubePortActive(int slot)
{
  if (slot < 0 || slot > 3) return false;
  return Config::Get(Config::GetInfoForSIDevice(slot)) != SerialInterface::SIDEVICE_NONE;
}

bool DOLIsWiiPortActive(int slot)
{
  if (slot < 0 || slot > 3) return false;
  return Config::Get(Config::GetInfoForWiimoteSource(slot)) != WiimoteSource::None;
}

bool DOLSetGameCubePortEnabled(int slot, bool enabled)
{
  if (slot < 0 || slot > 3) return false;
  if (NetPlay::IsNetPlayRunning()) return false;
  const auto& info = Config::GetInfoForSIDevice(slot);
  const auto current = Config::Get(info);
  const auto desired =
      enabled ? SerialInterface::SIDEVICE_GC_CONTROLLER : SerialInterface::SIDEVICE_NONE;
  // Preserve specialized SI peripherals (e.g. steering wheel, bongos, GBA) if explicitly configured.
  if (current != SerialInterface::SIDEVICE_NONE &&
      current != SerialInterface::SIDEVICE_GC_CONTROLLER)
    return false;
  if (current == desired) return false;
  // SI::UpdateDevices() polls Config::Get(GetInfoForSIDevice(slot)) on the CPU thread and
  // triggers ChangeDeviceDeterministic() live (including the unplug pulse required by GC games).
  Config::SetBaseOrCurrent(info, desired);
  return true;
}

bool DOLSetWiiPortEnabled(int slot, bool enabled)
{
  if (slot < 0 || slot > 3) return false;
  if (NetPlay::IsNetPlayRunning()) return false;
  const auto& info = Config::GetInfoForWiimoteSource(slot);
  const auto current = Config::Get(info);
  const auto desired = enabled ? WiimoteSource::Emulated : WiimoteSource::None;
  if (current == WiimoteSource::Real) return false;
  if (current == desired) return false;
  Config::SetBaseOrCurrent(info, desired);
  return true;
}

void DOLUpdatePortTelemetryMasks()
{
  uint32_t gc_mask = 0;
  uint32_t wii_mask = 0;
  for (int slot = 0; slot < 4; ++slot)
  {
    if (DOLIsGameCubePortActive(slot)) gc_mask |= (1u << slot);
    if (DOLIsWiiPortActive(slot)) wii_mask |= (1u << slot);
  }
  g_telemetry_gc_ports_mask.store(gc_mask, std::memory_order_relaxed);
  g_telemetry_wii_ports_mask.store(wii_mask, std::memory_order_relaxed);
}

void DOLSyncGCControllerPlayerIndices(bool active_wii)
{
  auto* config = DOLInputConfig(active_wii);
  if (!config) return;
  std::map<std::string, int> qualifier_to_slot;
  for (int slot = 0; slot < 4 && slot < config->GetControllerCount(); ++slot)
  {
    auto* controller = config->GetController(slot);
    if (!controller) continue;
    const auto def = controller->GetDefaultDevice();
    if (def.source == "MFi")
      qualifier_to_slot[def.ToString()] = slot;
  }
  NSMutableArray<NSDictionary*>* updates = [NSMutableArray array];
  for (const auto& device : g_controller_interface.GetAllDevices())
  {
    const auto* mfi = dynamic_cast<const ciface::iOS::MFiController*>(device.get());
    if (!mfi) continue;
    GCController* gc = mfi->GetGCController();
    if (!gc) continue;
    ciface::Core::DeviceQualifier q;
    q.FromDevice(device.get());
    const auto it = qualifier_to_slot.find(q.ToString());
    const NSInteger target_idx =
        (it != qualifier_to_slot.end() && it->second >= 0 && it->second <= 3)
            ? static_cast<NSInteger>(it->second)
            : static_cast<NSInteger>(GCControllerPlayerIndexUnset);
    [updates addObject:@{@"controller": gc, @"index": @(target_idx)}];
  }
  if (updates.count == 0) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    for (NSDictionary* item in updates)
    {
      GCController* gc = item[@"controller"];
      const GCControllerPlayerIndex idx =
          static_cast<GCControllerPlayerIndex>([item[@"index"] integerValue]);
      if (gc.playerIndex != idx)
        gc.playerIndex = idx;
    }
  });
}

// Differential sync between iOS [GCController controllers] and Dolphin's ControllerInterface.
// Unlike RefreshDevices(), this never tears down already-connected controllers or haptic engines
// when adding a 2nd/3rd/4th controller that connected before scanner init or while backgrounded.
bool DOLSyncMFiDevicesFromiOS()
{
  NSArray<GCController*>* live_controllers = [GCController controllers];
  NSMutableArray<GCController*>* live_gamepads = [NSMutableArray array];
  for (GCController* gc in live_controllers)
  {
    if (gc.extendedGamepad != nil || gc.microGamepad != nil)
      [live_gamepads addObject:gc];
  }

  bool changed = false;
  // 1. Remove any stale MFiController whose GCController* is no longer present in iOS.
  for (const auto& device : g_controller_interface.GetAllDevices())
  {
    const auto* mfi = dynamic_cast<const ciface::iOS::MFiController*>(device.get());
    if (!mfi) continue;
    GCController* gc = mfi->GetGCController();
    bool still_live = false;
    for (GCController* live in live_gamepads)
    {
      if (live == gc)
      {
        still_live = true;
        break;
      }
    }
    if (!still_live)
    {
      g_controller_interface.RemoveDevice([gc](const auto* dev) {
        const auto* candidate = dynamic_cast<const ciface::iOS::MFiController*>(dev);
        return candidate && candidate->IsSameController(gc);
      });
      changed = true;
    }
  }

  // 2. Add any live gamepad missing from ControllerInterface (supports 1..4 & identical pads).
  const auto registered = g_controller_interface.GetAllDevices();
  for (GCController* live in live_gamepads)
  {
    bool already_registered = false;
    for (const auto& device : registered)
    {
      const auto* mfi = dynamic_cast<const ciface::iOS::MFiController*>(device.get());
      if (mfi && mfi->IsSameController(live))
      {
        already_registered = true;
        break;
      }
    }
    if (!already_registered)
    {
      g_controller_interface.AddDevice(std::make_shared<ciface::iOS::MFiController>(live));
      changed = true;
    }
  }
  return changed;
}

bool DOLContainsTouchControl(const std::string& expression, const std::string& control)
{
  for (size_t offset = 0; offset < expression.size();)
  {
    if (expression.compare(offset, 2, "/*") == 0)
    {
      const auto end = expression.find("*/", offset + 2);
      if (end == std::string::npos) return false;
      offset = end + 2;
    }
    else if (expression[offset] == '\'' || expression[offset] == '`')
    {
      const char delimiter = expression[offset];
      const auto end = expression.find(delimiter, offset + 1);
      if (end == std::string::npos) return false;
      if (delimiter == '`' && expression.compare(offset, end - offset + 1, control) == 0) return true;
      offset = end + 1;
    }
    else
    {
      ++offset;
    }
  }
  return false;
}

bool DOLAugmentWiiTouchIR(Common::IniFile::Section& section)
{
  static constexpr struct
  {
    const char* key;
    int axis;
  } kAxes[4] = {
      {"IR/Up", 112},
      {"IR/Down", 113},
      {"IR/Left", 114},
      {"IR/Right", 115},
  };
  bool changed = false;
  for (const auto& entry : kAxes)
  {
    std::string current;
    section.Get(entry.key, &current, "");
    const std::string touch = "`iOS/4/Touchscreen:Axis " + std::to_string(entry.axis) + "`";
    if (DOLContainsTouchControl(current, touch)) continue;
    const std::string augmented = current.find_first_not_of(" \t\r\n") == std::string::npos
        ? touch
        : "(" + current + ") | " + touch;
    section.Set(entry.key, augmented);
    changed = true;
  }
  double pitch = 0.0;
  if (!section.Get("IR/Total Pitch", &pitch, 0.0) || pitch <= 15.0)
  {
    section.Set("IR/Total Pitch", 20);
    changed = true;
  }
  double yaw = 0.0;
  if (!section.Get("IR/Total Yaw", &yaw, 0.0) || yaw <= 15.0)
  {
    section.Set("IR/Total Yaw", 25);
    changed = true;
  }
  return changed;
}

bool DOLHealEmptyGCTriggers(Common::IniFile::Section& section, bool only_if_both_blank)
{
  auto is_blank = [&](const char* key) {
    std::string current;
    return !section.Get(key, &current, "") ||
           current.find_first_not_of(" \t\r\n") == std::string::npos;
  };
  if (only_if_both_blank && (!is_blank("Triggers/L") || !is_blank("Triggers/R")))
    return false;
  bool changed = false;
  auto ensure_gc_trigger = [&](const char* key, const char* expr) {
    if (is_blank(key))
    {
      section.Set(key, expr);
      changed = true;
    }
  };
  // Stock DolphiniOS GCPad Physical Controller.ini leaves digital Triggers/L and Triggers/R
  // blank with Threshold=90, making LT/RT digital clicks (e.g. drift/item in Mario Kart Wii)
  // unreachable. Populate crisp digital thresholds without overwriting non-empty user bindings.
  ensure_gc_trigger("Triggers/L", "`L Trigger` > 0.25");
  ensure_gc_trigger("Triggers/R", "`R Trigger` > 0.25");
  ensure_gc_trigger("Triggers/L-Analog", "`L Trigger`");
  ensure_gc_trigger("Triggers/R-Analog", "`R Trigger`");
  return changed;
}

bool DOLDisableInputSlot(bool wii, int slot, bool clear_remembered, bool manual)
{
  if (slot <= 0 || slot > 3) return false;
  auto* config = DOLInputConfig(wii);
  if (!config || slot >= config->GetControllerCount()) return false;
  auto* controller = config->GetController(slot);
  if (!controller) return false;
  StoreInputProfile(wii, slot);
  controller->SetDefaultDevice("");
  controller->UpdateReferences(g_controller_interface);
  g_input_modes[wii][slot].clear();
  if (manual) g_manual_slot_override[wii][slot] = DOLManualSlotOverride::ForceDisabled;
  if (clear_remembered) g_remembered_physical_devices[wii][slot].clear();
  const bool port_changed =
      wii ? DOLSetWiiPortEnabled(slot, false) : DOLSetGameCubePortEnabled(slot, false);
  config->SaveConfig();
  if (port_changed) Config::Save();
  if (clear_remembered) DOLSaveRememberedSlots();
  DOLUpdatePortTelemetryMasks();
  return true;
}

bool SelectInputProfile(bool wii, int slot, const std::string& device_name, bool manual = false)
{
  if (slot < 0 || slot > 3) return false;
  DOLLoadRememberedSlotsIfNeeded();
  auto* config = DOLInputConfig(wii);
  if (!config || slot >= config->GetControllerCount()) return false;
  auto* controller = config->GetController(slot);
  if (!controller) return false;

  // Explicit port disable for Players 2..4 ("None" or "").
  if (device_name.empty() || device_name == "None")
  {
    if (slot == 0) return false;
    const bool ok = DOLDisableInputSlot(wii, slot, /*clear_remembered=*/manual, manual);
    if (ok)
    {
      DOLSyncGCControllerPlayerIndices(g_validated_system == "wii");
      Log("input.port_disabled",
          std::string(wii ? "wii" : "gc") + " slot=" + std::to_string(slot + 1) +
              (manual ? " reason=manual" : " reason=disconnected"));
    }
    return ok;
  }

  // Never allow P1's touchscreen on Players 2..4.
  if (slot > 0 && DOLIsTouchscreenQualifier(device_name))
    return false;

  ciface::Core::DeviceQualifier qualifier;
  qualifier.FromString(device_name);
  const auto device = g_controller_interface.FindDevice(qualifier);
  if (!device || (device->GetSource() != "MFi" && device->GetName() != "Touchscreen"))
    return false;

  // Prevent accidental double-assignments of the same physical controller across slots.
  // If another slot currently owns `device_name`, swap cleanly with this slot's prior
  // connected MFi device (or vacate the conflicting slot to a free device / fallback).
  const std::string previous_slot_device = controller->GetDefaultDevice().ToString();
  if (device->GetSource() == "MFi")
  {
    for (int other = 0; other < 4 && other < config->GetControllerCount(); ++other)
    {
      if (other == slot) continue;
      auto* other_ctrl = config->GetController(other);
      if (!other_ctrl) continue;
      if (other_ctrl->GetDefaultDevice().ToString() != device_name) continue;
      Log("input.assignment_conflict",
          std::string("system=") + (wii ? "wii" : "gc") +
              " device=" + device_name +
              " fromSlot=" + std::to_string(other + 1) +
              " toSlot=" + std::to_string(slot + 1));
      std::string replacement;
      if (DOLIsPhysicalQualifier(previous_slot_device) && previous_slot_device != device_name)
      {
        ciface::Core::DeviceQualifier prev_q;
        prev_q.FromString(previous_slot_device);
        if (g_controller_interface.FindDevice(prev_q))
          replacement = previous_slot_device;
      }
      if (!replacement.empty())
      {
        // Reassign the conflicting slot to our previous physical controller (clean 1-tap swap).
        other_ctrl->SetDefaultDevice(replacement);
        other_ctrl->UpdateReferences(g_controller_interface);
        g_remembered_physical_devices[wii][other] = replacement;
        if (g_input_modes[wii][other].empty()) g_input_modes[wii][other] = "Physical";
        StoreInputProfile(wii, other);
      }
      else if (other == 0)
      {
        // Player 1 falls back to Touchscreen when its sole controller is moved to another player.
        const std::string touch = wii ? "iOS/4/Touchscreen" : "iOS/0/Touchscreen";
        SelectInputProfile(wii, 0, touch, /*manual=*/false);
      }
      else
      {
        DOLDisableInputSlot(wii, other, /*clear_remembered=*/manual, /*manual=*/false);
      }
    }
  }

  const std::string mode = device->GetSource() == "MFi" ? "Physical" : "Touch";
  auto& previous_mode = g_input_modes[wii][slot];
  if (manual)
  {
    g_manual_slot_override[wii][slot] =
        (slot == 0 && mode == "Touch") ? DOLManualSlotOverride::ForceTouchscreen
                                       : DOLManualSlotOverride::None;
  }
  if (device->GetSource() == "MFi")
    g_remembered_physical_devices[wii][slot] = device_name;

  const bool port_changed =
      wii ? DOLSetWiiPortEnabled(slot, true) : DOLSetGameCubePortEnabled(slot, true);

  if (previous_mode == mode)
  {
    // Changing/reconnecting a physical controller preserves the user's mapping
    // AND guarantees the GC/Wii port is actually active.
    controller->SetDefaultDevice(device_name);
    controller->UpdateReferences(g_controller_interface);
    config->SaveConfig();
    if (port_changed) Config::Save();
    StoreInputProfile(wii, slot);
    DOLSaveRememberedSlots();
    DOLUpdatePortTelemetryMasks();
    if (manual) DOLSyncGCControllerPlayerIndices(g_validated_system == "wii");
    return true;
  }

  if (!previous_mode.empty()) StoreInputProfile(wii, slot);
  Common::IniFile profiles;
  profiles.Load(SessionPreferencesPath());
  const auto section_name = InputSection(wii, slot, mode);
  const auto* saved = profiles.GetSection(section_name);
  if (saved && mode == "Touch" && DOLIsPoisonedTouchSection(*saved, wii))
  {
    Log("input.touch_profile_healed",
        std::string("system=") + (wii ? "wii" : "gc") +
            " slot=" + std::to_string(slot + 1) +
            " reason=poisoned_saved_touch_profile");
    saved = nullptr;
  }
  Common::IniFile defaults;
  const std::string path = g_system_directory + "/Profiles/" + (wii ? "Wiimote/" : "GCPad/") +
      (mode == "Physical" ? "Physical Controller.ini" : "Touchscreen.ini");
  if (!saved && !defaults.Load(path))
  {
    Log("input.profile_load_failed",
        std::string("system=") + (wii ? "wii" : "gc") +
            " slot=" + std::to_string(slot + 1) +
            " mode=" + mode + " path=" + path);
    return false;
  }
  Common::IniFile::Section selected = saved ? *saved : *defaults.GetOrCreateSection("Profile");
  if (!wii && mode == "Physical")
    DOLHealEmptyGCTriggers(selected, /*only_if_both_blank=*/saved != nullptr);
  if (!saved && wii && mode == "Physical")
  {
    const bool has_gyro = std::any_of(device->Inputs().begin(), device->Inputs().end(),
        [](const auto* input) { return input->GetName() == "Gyro Pitch Up"; });
    if (!has_gyro)
    {
      selected.Set("IMUIR/Enabled", false);
      selected.Set("IR/Up", "`R Stick Y+`");
      selected.Set("IR/Down", "`R Stick Y-`");
      selected.Set("IR/Left", "`R Stick X-`");
      selected.Set("IR/Right", "`R Stick X+`");
    }
    for (const char* axis : {"X", "Y", "Z"})
      selected.Set(std::string("Shake/") + axis, "`R Shoulder`");
    // The stock physical profile only maps the Nunchuk. Make the Classic
    // extension usable as soon as it is selected, while preserving saved edits.
    for (const auto& [button, input] : std::map<std::string, std::string>{
        {"A", "Button A"}, {"B", "Button B"}, {"X", "Button X"}, {"Y", "Button Y"},
        {"+", "Menu"}, {"-", "Options"}, {"Home", "Home"}, {"ZL", "L Shoulder"}, {"ZR", "R Shoulder"}})
      selected.Set("Classic/Buttons/" + button, "`" + input + "`");
    for (const auto& [direction, axis] : std::map<std::string, std::string>{
        {"Up", "Y+"}, {"Down", "Y-"}, {"Left", "X-"}, {"Right", "X+"}})
    {
      selected.Set("Classic/Left Stick/" + direction, "`L Stick " + axis + "`");
      selected.Set("Classic/Right Stick/" + direction, "`R Stick " + axis + "`");
      selected.Set("Classic/D-Pad/" + direction, "`D-Pad " + direction + "`");
    }
    for (const char* side : {"L", "R"})
    {
      selected.Set(std::string("Classic/Triggers/") + side,
                   "`" + std::string(side) + " Trigger` > 0.25");
      selected.Set(std::string("Classic/Triggers/") + side + "-Analog",
                   "`" + std::string(side) + " Trigger`");
    }
  }
  if (wii && slot == 0 && mode == "Physical")
    DOLAugmentWiiTouchIR(selected);
  controller->LoadConfig(&selected);
  controller->SetDefaultDevice(device_name);
  controller->UpdateReferences(g_controller_interface);
  previous_mode = mode;
  config->SaveConfig();
  if (port_changed) Config::Save();
  StoreInputProfile(wii, slot);
  DOLSaveRememberedSlots();
  DOLUpdatePortTelemetryMasks();
  if (manual) DOLSyncGCControllerPlayerIndices(g_validated_system == "wii");
  Log("input.profile_selected",
      std::string("system=") + (wii ? "wii" : "gc") +
          " slot=" + std::to_string(slot + 1) +
          " device=" + device_name +
          " portActive=1");
  return true;
}

void ConfigurePhysicalControllers()
{
  // Differential sync recovers 1st, 2nd, 3rd or 4th controllers connected on iOS if
  // ControllerInterface missed a notification, without tearing down active controllers/haptics.
  if (DOLSyncMFiDevicesFromiOS())
    g_devices_changed = true;
  if (!g_devices_changed.exchange(false)) return;

  // Source changes can take Dolphin's CPU lock. Acquire it before the input
  // lock, otherwise a CPU waiting to read a pad can deadlock a hotplug update.
  const Core::CPUThreadGuard cpu_guard(Core::System::GetInstance());
  auto lock = ControllerEmu::EmulatedController::GetStateLock();
  DOLLoadRememberedSlotsIfNeeded();

  std::vector<std::string> physical;
  std::set<std::string> physical_set;
  for (const auto& device : g_controller_interface.GetAllDevices())
  {
    if (device->GetSource() != "MFi") continue;
    ciface::Core::DeviceQualifier qualifier;
    qualifier.FromDevice(device.get());
    const std::string qstr = qualifier.ToString();
    physical.push_back(qstr);
    physical_set.insert(qstr);
  }
  g_telemetry_physical_count.store(static_cast<uint32_t>(physical.size()),
                                   std::memory_order_relaxed);

  // Event-driven connect / disconnect telemetry deltas.
  {
    std::set<std::string> prev_set(g_last_physical_devices.begin(), g_last_physical_devices.end());
    for (const auto& dev : physical)
    {
      if (prev_set.count(dev) == 0)
        Log("input.controller_connected",
            "device=" + dev + " totalPhysical=" + std::to_string(physical.size()));
    }
    for (const auto& dev : g_last_physical_devices)
    {
      if (physical_set.count(dev) == 0)
        Log("input.controller_disconnected",
            "device=" + dev + " totalPhysical=" + std::to_string(physical.size()));
    }
    g_last_physical_devices = physical;
  }

  bool any_port_changed = false;
  const bool running_now = g_running.load();

  for (bool wii : {false, true})
  {
    auto* config = DOLInputConfig(wii);
    if (!config || config->GetControllerCount() == 0) continue;
    const int count = std::min(4, config->GetControllerCount());

    std::array<std::string, 4> current_dev;
    std::array<bool, 4> current_connected = {};
    for (int slot = 0; slot < count; ++slot)
    {
      auto* controller = config->GetController(slot);
      if (!controller) continue;
      const auto def = controller->GetDefaultDevice();
      current_dev[slot] = def.ToString();
      if (g_input_modes[wii][slot].empty())
      {
        const bool valid_touch =
            def.name == "Touchscreen" && !DOLIsPoisonedTouchController(controller, wii);
        if (!IsDesktopDefault(controller, wii) &&
            (def.source == "MFi" || valid_touch))
        {
          g_input_modes[wii][slot] = def.source == "MFi" ? "Physical" : "Touch";
          StoreInputProfile(wii, slot);
          if (def.source == "MFi" && g_remembered_physical_devices[wii][slot].empty())
            g_remembered_physical_devices[wii][slot] = current_dev[slot];
        }
      }
      current_connected[slot] =
          (def.source == "MFi" && physical_set.count(current_dev[slot]) > 0);
    }

    std::array<std::string, 4> target;
    std::array<bool, 4> locked = {};
    std::set<std::string> used;

    // Phase 1: Preserve valid manual overrides and currently connected distinct assignments.
    for (int slot = 0; slot < count; ++slot)
    {
      if (slot == 0 &&
          g_manual_slot_override[wii][0] == DOLManualSlotOverride::ForceTouchscreen &&
          DOLIsTouchscreenQualifier(current_dev[0]))
      {
        target[0] = current_dev[0];
        locked[0] = true;
        continue;
      }
      if (slot > 0 &&
          g_manual_slot_override[wii][slot] == DOLManualSlotOverride::ForceDisabled)
      {
        locked[slot] = true;
        continue;
      }
      if (!current_connected[slot]) continue;

      if (used.count(current_dev[slot]) > 0)
      {
        Log("input.assignment_conflict",
            std::string("system=") + (wii ? "wii" : "gc") +
                " duplicateDevice=" + current_dev[slot] +
                " slot=" + std::to_string(slot + 1));
        continue;
      }
      // On cold boot with a single physical controller, do not strand it in P2..P4 while P1 is
      // on Touch unless the user explicitly forced Touch on P1.
      if (!running_now && slot > 0 && !locked[0] && !current_connected[0] && physical.size() == 1)
        continue;

      target[slot] = current_dev[slot];
      used.insert(target[slot]);
      locked[slot] = true;
    }

    // Phase 2: Restore remembered physical controllers on reconnect (keeps J1..J4 stable).
    for (int slot = 0; slot < count; ++slot)
    {
      if (locked[slot]) continue;
      const auto& remembered = g_remembered_physical_devices[wii][slot];
      if (remembered.empty() || physical_set.count(remembered) == 0 || used.count(remembered) > 0)
        continue;
      if (!running_now && slot > 0 && !locked[0] && physical.size() == 1)
        continue;
      target[slot] = remembered;
      used.insert(remembered);
      locked[slot] = true;
    }

    // Phase 3: Plug & Play auto-assign any remaining connected physical controllers to lowest free slots.
    for (const auto& dev : physical)
    {
      if (used.count(dev) > 0) continue;
      for (int slot = 0; slot < count; ++slot)
      {
        if (locked[slot]) continue;
        target[slot] = dev;
        used.insert(dev);
        locked[slot] = true;
        break;
      }
    }

    // Phase 4: Apply target assignments, heal profiles, and synchronize real GC/Wii ports.
    for (int slot = 0; slot < count; ++slot)
    {
      auto* controller = config->GetController(slot);
      if (!controller) continue;
      if (target[slot].empty())
      {
        if (slot == 0)
        {
          const std::string touch = wii ? "iOS/4/Touchscreen" : "iOS/0/Touchscreen";
          if (g_input_modes[wii][0].empty() || current_dev[0] != touch)
            SelectInputProfile(wii, 0, touch, /*manual=*/false);
          else
            any_port_changed |=
                wii ? DOLSetWiiPortEnabled(0, true) : DOLSetGameCubePortEnabled(0, true);
        }
        else
        {
          const bool port_active =
              wii ? DOLIsWiiPortActive(slot) : DOLIsGameCubePortActive(slot);
          if (port_active || !current_dev[slot].empty())
          {
            DOLDisableInputSlot(wii, slot, /*clear_remembered=*/false, /*manual=*/false);
            any_port_changed = true;
          }
        }
        continue;
      }

      if (DOLIsPhysicalQualifier(target[slot]))
        g_remembered_physical_devices[wii][slot] = target[slot];

      const std::string& mode = g_input_modes[wii][slot];
      if (mode.empty() || current_dev[slot] != target[slot])
      {
        SelectInputProfile(wii, slot, target[slot], /*manual=*/false);
      }
      else
      {
        any_port_changed |=
            wii ? DOLSetWiiPortEnabled(slot, true) : DOLSetGameCubePortEnabled(slot, true);
        if (wii && slot == 0 && mode == "Physical")
        {
          Common::IniFile::Section current_section;
          controller->SaveConfig(&current_section);
          if (DOLAugmentWiiTouchIR(current_section))
          {
            controller->LoadConfig(&current_section);
            controller->SetDefaultDevice(target[slot]);
            controller->UpdateReferences(g_controller_interface);
            config->SaveConfig();
            StoreInputProfile(true, 0);
          }
        }
        else if (!wii && mode == "Physical")
        {
          Common::IniFile::Section current_section;
          controller->SaveConfig(&current_section);
          if (DOLHealEmptyGCTriggers(current_section, /*only_if_both_blank=*/true))
          {
            controller->LoadConfig(&current_section);
            controller->SetDefaultDevice(target[slot]);
            controller->UpdateReferences(g_controller_interface);
            config->SaveConfig();
            StoreInputProfile(false, slot);
          }
        }
      }
    }
  }

  if (any_port_changed) Config::Save();
  DOLSaveRememberedSlots();
  DOLUpdatePortTelemetryMasks();
  DOLSyncGCControllerPlayerIndices(g_validated_system == "wii");

  auto format_slots = [](bool wii) {
    auto* cfg = DOLInputConfig(wii);
    std::string out;
    for (int s = 0; s < 4; ++s)
    {
      if (s > 0) out += ",";
      const bool active = wii ? DOLIsWiiPortActive(s) : DOLIsGameCubePortActive(s);
      std::string dev = "none";
      if (cfg && s < cfg->GetControllerCount() && cfg->GetController(s))
      {
        const std::string d = cfg->GetController(s)->GetDefaultDevice().ToString();
        if (!d.empty()) dev = d;
      }
      out += "P" + std::to_string(s + 1) + "=" + dev + "(" + (active ? "on" : "off") + ")";
    }
    return out;
  };
  const std::string summary =
      "physical=" + std::to_string(physical.size()) +
      " gc=[" + format_slots(false) + "]" +
      " wii=[" + format_slots(true) + "]";
  if (summary != g_last_logged_slot_summary)
  {
    g_last_logged_slot_summary = summary;
    Log("input.devices_changed", summary);
  }
}
