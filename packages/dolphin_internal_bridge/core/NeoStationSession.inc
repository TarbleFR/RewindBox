// NeoStation session preferences and upstream DolphiniOS input profiles.
// SPDX-License-Identifier: GPL-2.0-or-later
std::string g_input_modes[2][4];

void ResetInputProfiles()
{
  for (auto& system : g_input_modes)
    for (auto& mode : system) mode.clear();
}

std::string SessionPreferencesPath()
{
  return g_user_directory + "/Config/NeoStationSession.ini";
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
#undef APPLY_NEOSTATION_HACK
}

std::string InputSection(bool wii, int slot, const std::string& mode)
{
  return std::string(wii ? "Wii" : "GC") + std::to_string(slot + 1) + "." + mode;
}

void StoreInputProfile(bool wii, int slot)
{
  if (g_input_modes[wii][slot].empty()) return;
  auto* config = DOLInputConfig(wii);
  if (!config || slot >= config->GetControllerCount()) return;
  Common::IniFile profiles;
  profiles.Load(SessionPreferencesPath());
  config->GetController(slot)->SaveConfig(
      profiles.GetOrCreateSection(InputSection(wii, slot, g_input_modes[wii][slot])));
  profiles.Save(SessionPreferencesPath());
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
  ensure_gc_trigger("Triggers/L", "`L Trigger` > 0.35");
  ensure_gc_trigger("Triggers/R", "`R Trigger` > 0.35");
  ensure_gc_trigger("Triggers/L-Analog", "`L Trigger`");
  ensure_gc_trigger("Triggers/R-Analog", "`R Trigger`");
  return changed;
}

bool SelectInputProfile(bool wii, int slot, const std::string& device_name)
{
  auto* config = DOLInputConfig(wii);
  if (!config || slot < 0 || slot >= config->GetControllerCount()) return false;
  auto* controller = config->GetController(slot);
  if (!controller) return false;
  ciface::Core::DeviceQualifier qualifier;
  qualifier.FromString(device_name);
  const auto device = g_controller_interface.FindDevice(qualifier);
  if (!device || (device->GetSource() != "MFi" && device->GetName() != "Touchscreen"))
    return false;
  const std::string mode = device->GetSource() == "MFi" ? "Physical" : "Touch";
  auto& previous_mode = g_input_modes[wii][slot];
  if (previous_mode == mode)
  {
    // Changing/reconnecting a physical controller preserves the user's mapping.
    controller->SetDefaultDevice(device_name);
    controller->UpdateReferences(g_controller_interface);
    config->SaveConfig();
    StoreInputProfile(wii, slot);
    return true;
  }
  StoreInputProfile(wii, slot);
  Common::IniFile profiles;
  profiles.Load(SessionPreferencesPath());
  const auto section_name = InputSection(wii, slot, mode);
  const auto* saved = profiles.GetSection(section_name);
  Common::IniFile defaults;
  const std::string path = g_system_directory + "/Profiles/" + (wii ? "Wiimote/" : "GCPad/") +
      (mode == "Physical" ? "Physical Controller.ini" : "Touchscreen.ini");
  if (!saved && !defaults.Load(path)) return false;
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
                   "`" + std::string(side) + " Trigger` > 0.35");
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
  if (wii) Config::SetBaseOrCurrent(Config::GetInfoForWiimoteSource(slot), WiimoteSource::Emulated);
  config->SaveConfig();
  StoreInputProfile(wii, slot);
  Log("input.profile_selected", wii ? "Wii controller profile selected." : "GameCube controller profile selected.");
  return true;
}

void ConfigurePhysicalControllers()
{
  // Recover physical controllers connected on iOS if ControllerInterface missed a
  // connect notification (e.g. paired before scanner init or reconnected while backgrounded).
  bool has_mfi_device = false;
  for (const auto& device : g_controller_interface.GetAllDevices())
  {
    if (device->GetSource() == "MFi")
    {
      has_mfi_device = true;
      break;
    }
  }
  if (!has_mfi_device)
  {
    bool has_live_gc = false;
    for (GCController* gc in [GCController controllers])
    {
      if (gc.extendedGamepad != nil || gc.microGamepad != nil)
      {
        has_live_gc = true;
        break;
      }
    }
    if (has_live_gc)
    {
      g_controller_interface.RefreshDevices();
      g_devices_changed = true;
    }
  }
  if (!g_devices_changed.exchange(false)) return;
  // Source changes can take Dolphin's CPU lock. Acquire it before the input
  // lock, otherwise a CPU waiting to read a pad can deadlock a hotplug update.
  const Core::CPUThreadGuard cpu_guard(Core::System::GetInstance());
  auto lock = ControllerEmu::EmulatedController::GetStateLock();
  std::vector<std::string> physical;
  for (const auto& device : g_controller_interface.GetAllDevices())
  {
    if (device->GetSource() != "MFi") continue;
    ciface::Core::DeviceQualifier qualifier;
    qualifier.FromDevice(device.get());
    physical.push_back(qualifier.ToString());
  }
  // Player one follows the iOS controller connection, like DolphiniOS. Other
  // slots retain their explicit configuration and can be assigned in the menu.
  for (bool wii : {false, true})
  {
    auto* config = DOLInputConfig(wii);
    if (!config || config->GetControllerCount() == 0) continue;
    auto* controller = config->GetController(0);
    if (!controller) continue;
    auto& mode = g_input_modes[wii][0];
    if (mode.empty())
    {
      if (!IsDesktopDefault(controller, wii))
      {
        mode = controller->GetDefaultDevice().source == "MFi" ? "Physical" : "Touch";
        StoreInputProfile(wii, 0);
      }
    }
    std::string wanted = physical.empty() ? (wii ? "iOS/4/Touchscreen" : "iOS/0/Touchscreen") : physical.front();
    const auto current = controller->GetDefaultDevice();
    if (!physical.empty() && current.source == "MFi" && g_controller_interface.FindDevice(current))
      wanted = current.ToString();
    if (mode.empty() || current.ToString() != wanted)
      SelectInputProfile(wii, 0, wanted);
    else if (wii && mode == "Physical")
    {
      Common::IniFile::Section current_section;
      controller->SaveConfig(&current_section);
      if (DOLAugmentWiiTouchIR(current_section))
      {
        controller->LoadConfig(&current_section);
        controller->SetDefaultDevice(wanted);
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
        controller->SetDefaultDevice(wanted);
        controller->UpdateReferences(g_controller_interface);
        config->SaveConfig();
        StoreInputProfile(false, 0);
      }
    }
  }
  Log("input.devices_changed", "Physical controllers: " + std::to_string(physical.size()));
}
