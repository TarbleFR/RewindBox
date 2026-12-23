// SPDX-License-Identifier: GPL-3.0-or-later
// ABI 10: Complete ARMSX2 Metal / Vulkan / GS parameter exposure and renderer
// switcher. Metal (17) remains the strict default; Vulkan (14) dynamically loads
// RewindBox's bundled MoltenVK.framework via LIBVULKAN_PATH.

static NSString* armsx2_moltenvk_path() {
  NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
  if (!frameworks.length) return nil;
  return [frameworks stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
}

static bool armsx2_moltenvk_available() {
#ifdef ENABLE_VULKAN
  NSString* path = armsx2_moltenvk_path();
  return path.length > 0 && access(path.UTF8String, R_OK) == 0;
#else
  return false;
#endif
}

static void armsx2_configure_moltenvk_env() {
#ifdef ENABLE_VULKAN
  NSString* path = armsx2_moltenvk_path();
  if (path.length > 0 && access(path.UTF8String, R_OK) == 0) {
    setenv("LIBVULKAN_PATH", path.UTF8String, 0);
  }
#endif
}

static bool armsx2_metalfx_spatial_available() {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  if (!device) return false;
  bool supported = false;
  Class descriptorClass = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
  SEL sel = NSSelectorFromString(@"supportsDevice:");
  if (descriptorClass && [descriptorClass respondsToSelector:sel]) {
    supported = ((BOOL (*)(id, SEL, id))objc_msgSend)(descriptorClass, sel, device) != NO;
  }
  [device release];
  return supported;
}

static GSRendererType armsx2_resolve_configured_renderer(INISettingsInterface& si, bool* needs_write) {
  const int raw = si.GetIntValue("EmuCore/GS", "Renderer", kNeoARMSX2RendererMetal);
  if (raw == kNeoARMSX2RendererMetal) {
    if (needs_write) *needs_write = !si.ContainsValue("EmuCore/GS", "Renderer");
    return GSRendererType::Metal;
  }
  if (raw == kNeoARMSX2RendererVulkan) {
    if (armsx2_moltenvk_available()) {
      if (needs_write) *needs_write = false;
      return GSRendererType::VK;
    }
    if (needs_write) *needs_write = true;
    return GSRendererType::Metal;
  }
  if (raw == kNeoARMSX2RendererSoftware) {
    if (needs_write) *needs_write = false;
    return GSRendererType::SW;
  }
  if (needs_write) *needs_write = true;
  return GSRendererType::Metal;
}

static id armsx2_read_global_spec(const NeoARMSX2MetalSettingSpec& spec) {
  NSString* key = [NSString stringWithUTF8String:spec.key];
  switch (spec.type) {
    case NeoARMSX2SettingType::Bool:
      return @([ARMSX2Bridge getINIBool:@"EmuCore/GS" key:key defaultValue:(spec.default_int != 0)]);
    case NeoARMSX2SettingType::Int: {
      int value = [ARMSX2Bridge getINIInt:@"EmuCore/GS" key:key defaultValue:spec.default_int];
      if (std::string_view(spec.key) == "Renderer" && !NeoARMSX2ValidRendererValue(value))
        value = kNeoARMSX2RendererMetal;
      return @(value);
    }
    case NeoARMSX2SettingType::Float:
      return @([ARMSX2Bridge getINIFloat:@"EmuCore/GS" key:key defaultValue:spec.default_float]);
    case NeoARMSX2SettingType::String: {
      NSString* fallback = [NSString stringWithUTF8String:(spec.default_str ? spec.default_str : "")];
      NSString* value = [ARMSX2Bridge getINIString:@"EmuCore/GS" key:key defaultValue:fallback];
      return value ? value : fallback;
    }
  }
  return @(0);
}

static id armsx2_read_game_spec_if_present(const NeoARMSX2MetalSettingSpec& spec) {
  NSString* key = [NSString stringWithUTF8String:spec.key];
  if (![ARMSX2Bridge hasPerGameINIValue:@"EmuCore/GS" key:key forISO:nil]) return nil;
  switch (spec.type) {
    case NeoARMSX2SettingType::Bool:
      return @([ARMSX2Bridge getPerGameINIBool:@"EmuCore/GS" key:key defaultValue:(spec.default_int != 0) forISO:nil]);
    case NeoARMSX2SettingType::Int:
      return @([ARMSX2Bridge getPerGameINIInt:@"EmuCore/GS" key:key defaultValue:spec.default_int forISO:nil]);
    case NeoARMSX2SettingType::Float:
      return @([ARMSX2Bridge getPerGameINIFloat:@"EmuCore/GS" key:key defaultValue:spec.default_float forISO:nil]);
    case NeoARMSX2SettingType::String: {
      NSString* fallback = [NSString stringWithUTF8String:(spec.default_str ? spec.default_str : "")];
      NSString* value = [ARMSX2Bridge getPerGameINIString:@"EmuCore/GS" key:key defaultValue:fallback forISO:nil];
      return value ? value : fallback;
    }
  }
  return nil;
}

int get_graphics_settings_json(char* output, size_t capacity) {
  if (!output || capacity < 2 || !has_running_game()) return 0;
  NSData* encoded = nil;
  Host::RunOnCPUThread([&] {
    @autoreleasepool {
      const BOOL game_available = VMManager::HasValidVM() &&
          [ARMSX2Bridge perGameIdentityKeyForCurrentGame].length > 0;
      NSMutableDictionary* global_values = [NSMutableDictionary dictionary];
      NSMutableDictionary* game_values = [NSMutableDictionary dictionary];
      NSMutableDictionary* effective_values = [NSMutableDictionary dictionary];
      auto collect = [&](const NeoARMSX2MetalSettingSpec& spec) {
        NSString* key = [NSString stringWithUTF8String:spec.key];
        id g = armsx2_read_global_spec(spec);
        global_values[key] = g;
        id ov = game_available ? armsx2_read_game_spec_if_present(spec) : nil;
        if (ov) {
          game_values[key] = ov;
          effective_values[key] = ov;
        } else {
          effective_values[key] = g;
        }
      };
      for (const auto& spec : kNeoARMSX2MetalSettings) collect(spec);
      for (const auto& spec : kNeoARMSX2ExtraMetalSettings) collect(spec);

      const int configured_renderer = [global_values[@"Renderer"] intValue];
      const int active_renderer = static_cast<int>(EmuConfig.GS.Renderer);
      NSDictionary* payload = @{
        @"available": @(YES),
        @"gameAvailable": @(game_available),
        @"activeRenderer": @(active_renderer),
        @"configuredRenderer": @(configured_renderer),
        @"moltenVKAvailable": @(armsx2_moltenvk_available()),
        @"metalFXAvailable": @(armsx2_metalfx_spatial_available()),
        @"global": global_values,
        @"game": game_values,
        @"effective": effective_values,
      };
      // Core is compiled with MRC: retain NSData across the CPU thread's pool.
      encoded = [[NSJSONSerialization dataWithJSONObject:payload options:0 error:nil] retain];
    }
  }, true);
  if (!encoded) return 0;
  const BOOL fits = encoded.length + 1 <= capacity;
  if (fits) {
    memcpy(output, encoded.bytes, encoded.length);
    output[encoded.length] = 0;
  }
  [encoded release];
  return fits ? 1 : 0;
}

int set_graphics_setting(uint32_t scope, const char* key_c, const char* value_c, char* error, size_t capacity) {
  if (scope != NEO_ARMSX2_SETTING_SCOPE_GAME && scope != NEO_ARMSX2_SETTING_SCOPE_GLOBAL)
    return error_out("Unsupported ARMSX2 graphics setting scope.", error, capacity);
  if (!key_c || !key_c[0])
    return error_out("Missing ARMSX2 graphics setting key.", error, capacity);
  const NeoARMSX2MetalSettingSpec* spec = NeoARMSX2FindMetalSetting(key_c);
  if (!spec)
    return error_out("Unsupported ARMSX2 graphics setting key.", error, capacity);
  const bool clear_override = (scope == NEO_ARMSX2_SETTING_SCOPE_GAME) && (!value_c || value_c[0] == '\0');
  if (clear_override && spec->boot_only)
    return error_out("Boot-only graphics settings cannot be cleared per game.", error, capacity);
  int parsed_int = 0;
  float parsed_float = 0.0f;
  bool parsed_bool = false;
  std::string parsed_str;
  if (!clear_override) {
    if (!value_c || !NeoARMSX2ValidateMetalSettingValue(*spec, value_c, &parsed_int, &parsed_float, &parsed_bool, &parsed_str))
      return error_out("Invalid value for ARMSX2 graphics setting.", error, capacity);
    if (std::string_view(spec->key) == "Renderer" && parsed_int == kNeoARMSX2RendererVulkan && !armsx2_moltenvk_available())
      return error_out("Vulkan (MoltenVK) runtime is unavailable in this bundle.", error, capacity);
  }
  if (!has_running_game())
    return error_out("ARMSX2 graphics settings require a running game.", error, capacity);

  BOOL success = NO;
  Host::RunOnCPUThread([&] {
    @autoreleasepool {
      if (!VMManager::HasValidVM()) return;
      NSString* key = [NSString stringWithUTF8String:spec->key];
      if (scope == NEO_ARMSX2_SETTING_SCOPE_GLOBAL || spec->boot_only) {
        switch (spec->type) {
          case NeoARMSX2SettingType::Bool:
            [ARMSX2Bridge setINIBool:@"EmuCore/GS" key:key value:parsed_bool ? YES : NO];
            break;
          case NeoARMSX2SettingType::Int:
            [ARMSX2Bridge setINIInt:@"EmuCore/GS" key:key value:parsed_int];
            break;
          case NeoARMSX2SettingType::Float:
            [ARMSX2Bridge setINIFloat:@"EmuCore/GS" key:key value:parsed_float];
            break;
          case NeoARMSX2SettingType::String:
            [ARMSX2Bridge setINIString:@"EmuCore/GS" key:key value:[NSString stringWithUTF8String:parsed_str.c_str()]];
            break;
        }
        [ARMSX2Bridge flushINISettings];
        success = YES;
        return;
      }
      if (![ARMSX2Bridge perGameIdentityKeyForCurrentGame].length) return;
      if (clear_override) {
        [ARMSX2Bridge deletePerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
        success = ![ARMSX2Bridge hasPerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
        return;
      }
      switch (spec->type) {
        case NeoARMSX2SettingType::Bool:
          [ARMSX2Bridge setPerGameINIBool:@"EmuCore/GS" key:key value:parsed_bool ? YES : NO forISO:nil];
          break;
        case NeoARMSX2SettingType::Int:
          [ARMSX2Bridge setPerGameINIInt:@"EmuCore/GS" key:key value:parsed_int forISO:nil];
          break;
        case NeoARMSX2SettingType::Float:
          [ARMSX2Bridge setPerGameINIFloat:@"EmuCore/GS" key:key value:parsed_float forISO:nil];
          break;
        case NeoARMSX2SettingType::String:
          [ARMSX2Bridge setPerGameINIString:@"EmuCore/GS" key:key value:[NSString stringWithUTF8String:parsed_str.c_str()] forISO:nil];
          break;
      }
      success = [ARMSX2Bridge hasPerGameINIValue:@"EmuCore/GS" key:key forISO:nil];
    }
  }, true);
  if (!success)
    return error_out("ARMSX2 could not persist the graphics setting.", error, capacity);
  if (!spec->boot_only) {
    [ARMSX2Bridge applyGraphicsSettingsNow];
#ifdef NEO_ARMSX2_SOURCE_REVISION
    Host::RunOnCPUThread([] { armsx2_suppress_builtin_osd(); }, false);
#endif
  }
  return 1;
}
