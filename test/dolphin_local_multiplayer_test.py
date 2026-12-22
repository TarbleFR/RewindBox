#!/usr/bin/env python3
"""Static contract, patch idempotence, and behavioral state-machine tests for
DolphiniOS 1-4 player local multiplayer (GameCube & Wii), visual configurator
isolation, external display handling, and LiveDebug input telemetry.

Distinction of validation scope:
- This test verifies source contracts, upstream patch idempotence, lock ordering,
  and deterministic slot-assignment state-machine scenarios locally on host.
- Actual ARM64 compilation of DolphinCore.framework runs on macOS CI.
- Physical Bluetooth multi-controller gameplay, analog triggers, rumble, and
  external display output require validation on a physical iPhone.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BRIDGE_CORE = ROOT / 'packages/dolphin_internal_bridge/core'
BRIDGE_IOS = ROOT / 'packages/dolphin_internal_bridge/ios/Classes'
TOUCH_DIR = BRIDGE_IOS / 'TouchController'
PATCH_SCRIPT = ROOT / 'build-utils/patch_dolphin_internal_core_v2.py'


def load_patch_module():
    spec = importlib.util.spec_from_file_location('patch_dolphin_mp_test', PATCH_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SimulatedMultiplayerManager:
    """Faithful Python mirror of NeoStationSession.inc's 1-4 slot reconciliation."""

    def __init__(self) -> None:
        self.running = False
        self.netplay_running = False
        # Per-system (0=GC, 1=Wii) state for slots 0..3
        self.current_dev = [['', '', '', ''], ['', '', '', '']]
        self.input_mode = [['', '', '', ''], ['', '', '', '']]
        self.remembered = [['', '', '', ''], ['', '', '', '']]
        self.manual_override = [['none'] * 4, ['none'] * 4]
        self.ports_active = [[True, False, False, False], [True, False, False, False]]
        self.saved_profiles: dict[tuple[int, int, str], dict[str, str]] = {}
        self.active_bindings: list[list[dict[str, str]]] = [
            [{} for _ in range(4)],
            [{} for _ in range(4)],
        ]
        self.physical: list[str] = []
        self.last_physical: list[str] = []
        self.events: list[tuple[str, str]] = []

        # Check if bindings are desktop defaults (unusable on iOS) or poisoned Touch.
        self.desktop_default = [[False] * 4, [False] * 4]

    @staticmethod
    def _is_mfi(dev: str) -> bool:
        return dev.startswith('MFi/')

    @staticmethod
    def _touch(wii: int) -> str:
        return 'iOS/4/Touchscreen' if wii else 'iOS/0/Touchscreen'

    @staticmethod
    def _has_touch_expr(expr: str) -> bool:
        return bool(re.search(r'(?:^|[`:])(?:Button|Axis) [0-9]', expr))

    @classmethod
    def _is_poisoned_touch_bindings(cls, bindings: dict[str, str], wii: int) -> bool:
        for key, expr in bindings.items():
            if wii and (key.startswith('IR/') or key.startswith('Shake/')):
                continue
            if cls._has_touch_expr(expr):
                return False
        return True

    def _set_port(self, wii: int, slot: int, enabled: bool) -> None:
        if self.netplay_running:
            return
        self.ports_active[wii][slot] = enabled

    def _store_profile(self, wii: int, slot: int) -> None:
        mode = self.input_mode[wii][slot]
        if not mode:
            if self.desktop_default[wii][slot]:
                return
            dev = self.current_dev[wii][slot]
            if self._is_mfi(dev):
                mode = 'Physical'
            elif dev in ('iOS/0/Touchscreen', 'iOS/4/Touchscreen') and not self._is_poisoned_touch_bindings(self.active_bindings[wii][slot], wii):
                mode = 'Touch'
            else:
                return
            self.input_mode[wii][slot] = mode
        elif mode == 'Touch' and (self.desktop_default[wii][slot] or self._is_poisoned_touch_bindings(self.active_bindings[wii][slot], wii)):
            return
        self.saved_profiles[(wii, slot, mode)] = dict(self.active_bindings[wii][slot])

    def edit_binding(self, wii: int, slot: int, control: str, expr: str) -> None:
        self.active_bindings[wii][slot][control] = expr
        self._store_profile(wii, slot)

    def _disable_slot(self, wii: int, slot: int, clear_remembered: bool, manual: bool) -> bool:
        if slot <= 0 or slot > 3:
            return False
        self._store_profile(wii, slot)
        self.current_dev[wii][slot] = ''
        self.input_mode[wii][slot] = ''
        if manual:
            self.manual_override[wii][slot] = 'disabled'
        if clear_remembered:
            self.remembered[wii][slot] = ''
        self._set_port(wii, slot, False)
        return True

    def select_input_profile(self, wii: int, slot: int, device_name: str, manual: bool = False) -> bool:
        if device_name in ('', 'None'):
            if slot == 0:
                return False
            ok = self._disable_slot(wii, slot, clear_remembered=manual, manual=manual)
            if ok:
                self.events.append(('input.port_disabled', f'{wii}:{slot}'))
            return ok
        if slot > 0 and device_name in ('iOS/0/Touchscreen', 'iOS/4/Touchscreen'):
            return False
        is_mfi = self._is_mfi(device_name)
        if is_mfi and device_name not in self.physical:
            return False

        prev_dev = self.current_dev[wii][slot]
        if is_mfi:
            for other in range(4):
                if other == slot or self.current_dev[wii][other] != device_name:
                    continue
                self.events.append(('input.assignment_conflict', f'{wii}:{other}->{slot}:{device_name}'))
                if self._is_mfi(prev_dev) and prev_dev != device_name and prev_dev in self.physical:
                    self.current_dev[wii][other] = prev_dev
                    self.remembered[wii][other] = prev_dev
                    if not self.input_mode[wii][other]:
                        self.input_mode[wii][other] = 'Physical'
                    self._store_profile(wii, other)
                elif other == 0:
                    self.select_input_profile(wii, 0, self._touch(wii), manual=False)
                else:
                    self._disable_slot(wii, other, clear_remembered=manual, manual=False)

        mode = 'Physical' if is_mfi else 'Touch'
        if manual:
            self.manual_override[wii][slot] = 'touch' if (slot == 0 and mode == 'Touch') else 'none'
        if is_mfi:
            self.remembered[wii][slot] = device_name
        self._set_port(wii, slot, True)
        if self.input_mode[wii][slot] == mode:
            self.current_dev[wii][slot] = device_name
            self._store_profile(wii, slot)
            return True
        if self.input_mode[wii][slot]:
            self._store_profile(wii, slot)
        saved = self.saved_profiles.get((wii, slot, mode))
        if saved is not None and mode == 'Touch' and self._is_poisoned_touch_bindings(saved, wii):
            self.events.append(('input.touch_profile_healed', f'{wii}:{slot}'))
            saved = None
        if saved is not None:
            self.active_bindings[wii][slot] = dict(saved)
        elif mode == 'Touch':
            if wii:
                self.active_bindings[wii][slot] = {
                    'Buttons/A': '`Button 100`', 'Buttons/B': '`Button 101`',
                    'Nunchuk/Stick/Up': '`Axis 203`', 'IR/Up': '`Axis 112`',
                }
            else:
                self.active_bindings[wii][slot] = {
                    'Buttons/A': '`Button 0`', 'Buttons/B': '`Button 1`',
                    'Main Stick/Up': '`Axis 11`', 'Triggers/L': '`Axis 20`', 'Triggers/R': '`Axis 21`',
                }
        else:
            default_bindings = {'Triggers/L': '`L Trigger` > 0.25', 'Triggers/R': '`R Trigger` > 0.25',
                                'Triggers/L-Analog': '`L Trigger`', 'Triggers/R-Analog': '`R Trigger`'}
            if wii and slot == 0 and mode == 'Physical':
                default_bindings['IR/Up'] = '(`R Stick Y+`) | `iOS/4/Touchscreen:Axis 112`'
            self.active_bindings[wii][slot] = default_bindings
        self.desktop_default[wii][slot] = False
        self.current_dev[wii][slot] = device_name
        self.input_mode[wii][slot] = mode
        self._store_profile(wii, slot)
        self.events.append(('input.profile_selected', f'{wii}:{slot}:{device_name}'))
        return True

    def configure_physical_controllers(self) -> None:
        physical_set = set(self.physical)
        prev_set = set(self.last_physical)
        for d in self.physical:
            if d not in prev_set:
                self.events.append(('input.controller_connected', d))
        for d in self.last_physical:
            if d not in physical_set:
                self.events.append(('input.controller_disconnected', d))
        self.last_physical = list(self.physical)

        for wii in (0, 1):
            for s in range(4):
                if not self.input_mode[wii][s]:
                    dev = self.current_dev[wii][s]
                    valid_touch = dev in ('iOS/0/Touchscreen', 'iOS/4/Touchscreen') and not self._is_poisoned_touch_bindings(self.active_bindings[wii][s], wii)
                    if not self.desktop_default[wii][s] and (self._is_mfi(dev) or valid_touch):
                        self.input_mode[wii][s] = 'Physical' if self._is_mfi(dev) else 'Touch'
                        self._store_profile(wii, s)
            cur_conn = [self._is_mfi(self.current_dev[wii][s]) and self.current_dev[wii][s] in physical_set
                        for s in range(4)]
            target = ['', '', '', '']
            locked = [False, False, False, False]
            used: set[str] = set()

            for s in range(4):
                if s == 0 and self.manual_override[wii][0] == 'touch' and self.current_dev[wii][0] == self._touch(wii):
                    target[0] = self.current_dev[wii][0]
                    locked[0] = True
                    continue
                if s > 0 and self.manual_override[wii][s] == 'disabled':
                    locked[s] = True
                    continue
                if not cur_conn[s]:
                    continue
                if self.current_dev[wii][s] in used:
                    self.events.append(('input.assignment_conflict', f'{wii}:dup:{s}'))
                    continue
                if not self.running and s > 0 and not locked[0] and not cur_conn[0] and len(self.physical) == 1:
                    continue
                target[s] = self.current_dev[wii][s]
                used.add(target[s])
                locked[s] = True

            for s in range(4):
                if locked[s]:
                    continue
                rem = self.remembered[wii][s]
                if not rem or rem not in physical_set or rem in used:
                    continue
                if not self.running and s > 0 and not locked[0] and len(self.physical) == 1:
                    continue
                target[s] = rem
                used.add(rem)
                locked[s] = True

            for d in self.physical:
                if d in used:
                    continue
                for s in range(4):
                    if locked[s]:
                        continue
                    target[s] = d
                    used.add(d)
                    locked[s] = True
                    break

            for s in range(4):
                if not target[s]:
                    if s == 0:
                        touch = self._touch(wii)
                        if not self.input_mode[wii][0] or self.current_dev[wii][0] != touch:
                            self.select_input_profile(wii, 0, touch, manual=False)
                        else:
                            self._set_port(wii, 0, True)
                    else:
                        if self.ports_active[wii][s] or self.current_dev[wii][s]:
                            self._disable_slot(wii, s, clear_remembered=False, manual=False)
                    continue
                if self._is_mfi(target[s]):
                    self.remembered[wii][s] = target[s]
                if not self.input_mode[wii][s] or self.current_dev[wii][s] != target[s]:
                    self.select_input_profile(wii, s, target[s], manual=False)
                else:
                    self._set_port(wii, s, True)


def strip_cpp_comments(text: str) -> str:
    return re.sub(r'//[^\n]*|/\*.*?\*/', '', text, flags=re.S)


class DolphinLocalMultiplayerContractTests(unittest.TestCase):
    def test_line_endings_are_clean_lf(self):
        touched = [
            PATCH_SCRIPT,
            BRIDGE_CORE / 'NeoStationSession.inc',
            BRIDGE_CORE / 'NeoStationPerformance.inc',
            BRIDGE_IOS / 'DolphinSessionMenu.h',
            BRIDGE_IOS / 'DolphinSessionMenu.mm',
            BRIDGE_IOS / 'DolphinInternalBridgePlugin.mm',
            TOUCH_DIR / 'DolphinControllerProfiles.h',
            TOUCH_DIR / 'DolphinControllerProfiles.mm',
        ]
        for path in touched:
            raw = path.read_bytes()
            self.assertNotIn(b'\r\n', raw, f'CRLF found in {path}')

    def test_core_session_multiplayer_and_locking_contracts(self):
        session = (BRIDGE_CORE / 'NeoStationSession.inc').read_text(encoding='utf-8')
        # Real GC and Wii port activation + NetPlay guard.
        self.assertIn('Config::GetInfoForSIDevice(slot)', session)
        self.assertIn('SerialInterface::SIDEVICE_GC_CONTROLLER', session)
        self.assertIn('SerialInterface::SIDEVICE_NONE', session)
        self.assertIn('Config::GetInfoForWiimoteSource(slot)', session)
        self.assertIn('WiimoteSource::Emulated', session)
        self.assertIn('WiimoteSource::None', session)
        self.assertIn('NetPlay::IsNetPlayRunning()', session)
        # Differential MFi sync without tearing down active controllers via RefreshDevices().
        self.assertIn('DOLSyncMFiDevicesFromiOS()', session)
        self.assertNotIn('RefreshDevices()', strip_cpp_comments(session))
        # Strict lock ordering in ConfigurePhysicalControllers: CPUThreadGuard before GetStateLock.
        cfg = session.split('void ConfigurePhysicalControllers()', 1)[1]
        self.assertLess(cfg.index('DOLSyncMFiDevicesFromiOS()'), cfg.index('Core::CPUThreadGuard'))
        self.assertLess(cfg.index('Core::CPUThreadGuard'), cfg.index('EmulatedController::GetStateLock()'))
        # Manual override enum distinguishes ForceDisabled from disconnect so reconnect restores P2.
        self.assertIn('enum class DOLManualSlotOverride', session)
        self.assertIn('ForceTouchscreen', session)
        self.assertIn('ForceDisabled', session)
        # Touch IR stays strictly Player 1 only.
        self.assertIn('if (wii && slot == 0 && mode == "Physical")', session)
        self.assertNotIn('if (wii && mode == "Physical")\n    DOLAugmentWiiTouchIR', session)
        # Event-driven LiveDebug logs.
        for stage in (
            'input.controller_connected',
            'input.controller_disconnected',
            'input.assignment_conflict',
            'input.devices_changed',
            'input.port_disabled',
            'input.touch_profile_healed',
            'input.profile_load_failed',
        ):
            self.assertIn(f'"{stage}"', session)
        # Touch profile protection: never store desktop/poisoned Touch profiles before loading defaults.
        self.assertIn('DOLHasTouchscreenExpression(', session)
        self.assertIn('DOLIsPoisonedTouchSection(', session)
        self.assertIn('DOLIsPoisonedTouchController(', session)
        self.assertIn('if (!previous_mode.empty()) StoreInputProfile(wii, slot);', session)

    def test_performance_input_telemetry_is_lock_free_and_aggregated(self):
        perf = (BRIDGE_CORE / 'NeoStationPerformance.inc').read_text(encoding='utf-8')
        for sym in (
            'g_gc_input_total_polls',
            'g_gc_input_active_polls',
            'g_wii_input_total_polls',
            'g_wii_input_active_polls',
            'neostation_dolphin_record_gc_input',
            'neostation_dolphin_record_wii_input',
            '@"physicalControllers"',
            '@"gcPortsMask"',
            '@"wiiPortsMask"',
            '@"gcInputPolls"',
            '@"gcInputActive"',
            '@"wiiInputPolls"',
            '@"wiiInputActive"',
        ):
            self.assertIn(sym, perf)
        self.assertIn('std::memory_order_relaxed', perf)
        # Must stay lock-free (no mutex / CPUThreadGuard in performance snapshot).
        self.assertNotIn('CPUThreadGuard', strip_cpp_comments(perf))

    def test_visual_configurator_and_controls_menu_contracts(self):
        menu = (BRIDGE_IOS / 'DolphinSessionMenu.mm').read_text(encoding='utf-8')
        # Strict single-controller isolation in DOLVisualControllerMapperController.
        self.assertIn('- (GCController* _Nullable)assignedGCControllerForSelectedSlot', menu)
        pressed_fn = menu.split('- (NSSet<NSString*>*)currentPressedPhysicalInputs {', 1)[1].split('\n}', 1)[0]
        self.assertIn('[self assignedGCControllerForSelectedSlot]', pressed_fn)
        self.assertNotIn('for (GCController* gc in [GCController controllers])', pressed_fn)
        # Never fall back to firstMfi (MFi/0/...) in either Xbox or Console mapper!
        prefix_fn = strip_cpp_comments(
            menu.split('- (NSString*)xboxDevicePrefixForExpressions {', 1)[1].split('\n}', 1)[0])
        self.assertNotIn('MFi/', prefix_fn)
        fmt_fn = strip_cpp_comments(
            menu.split('- (NSString*)formatExpressionForInputName:', 1)[1].split('\n}', 1)[0])
        self.assertNotIn('firstMfi', fmt_fn)
        # Slot persistence fix (prevents resetting back to Player 1).
        self.assertIn('self.onSlotChanged', menu)
        self.assertIn('self.returnPage.returnPage.slot', menu)
        # Port disable choice for P2-P4 and P1-only touchscreen restriction.
        self.assertIn('@"portNoneChoice"', menu)
        self.assertIn('!(self.slot == 0 && isTouch)', menu)
        # All 12 locales carry the new keys.
        table = menu.split('DOLVisualMapperText(', 1)[1].split('static NSString* DOLFriendlyDeviceName', 1)[0]
        for key in ('portOff', 'portNoneChoice', 'assignDeviceFirst', 'chooseController', 'touchscreenShort'):
            self.assertEqual(table.count(f'@"{key}":'), 12, f'Key {key} missing in some locales')

    def test_touch_vibrations_disabled_by_default_and_menu_toggle_wired(self):
        key = 'NeoStation.Dolphin.TouchHapticsEnabled'
        skin_mm = (BRIDGE_IOS / 'DOLSkinOverlay.mm').read_text(encoding='utf-8')
        self.assertIn(key, skin_mm)
        self.assertIn('if (DOLTouchHapticsEnabled()) [_haptics prepare];', skin_mm)
        self.assertIn('if (feedback && DOLTouchHapticsEnabled()) [_haptics impactOccurred];', skin_mm)
        for swift_name in ('TCButton.swift', 'TCDirectionalPad.swift', 'DolphinShakeButton.swift'):
            src = (TOUCH_DIR / swift_name).read_text(encoding='utf-8')
            self.assertIn(key, src, f'{swift_name} must gate haptics behind {key}')
            # Never fire impactOccurred() unconditionally.
            for line in src.splitlines():
                if 'impactOccurred()' in line:
                    self.assertNotIn('if onBegan?() == true { haptic.impactOccurred() }', line)
        menu_h = (BRIDGE_IOS / 'DolphinSessionMenu.h').read_text(encoding='utf-8')
        self.assertIn('readTouchHapticsEnabled', menu_h)
        self.assertIn('setTouchHapticsEnabled', menu_h)
        menu_mm = (BRIDGE_IOS / 'DolphinSessionMenu.mm').read_text(encoding='utf-8')
        self.assertIn('@"dolphin.menu.touchHaptics"', menu_mm)
        cat_table = menu_mm.split('DOLUnifiedCatalogMenuText(', 1)[1].split('static NSString* DOLInternalSettingsText', 1)[0]
        self.assertEqual(cat_table.count('@"touchHapticsRow":'), 12)
        self.assertEqual(cat_table.count('@"touchHapticsDetail":'), 12)
        plugin_mm = (BRIDGE_IOS / 'DolphinInternalBridgePlugin.mm').read_text(encoding='utf-8')
        self.assertIn(key, plugin_mm)
        self.assertIn('menu.readTouchHapticsEnabled', plugin_mm)
        self.assertIn('menu.setTouchHapticsEnabled', plugin_mm)
        # Ensure LF line endings on all newly touched touch-haptics files.
        for p in (
            BRIDGE_IOS / 'DOLSkinOverlay.mm',
            TOUCH_DIR / 'TCButton.swift',
            TOUCH_DIR / 'TCDirectionalPad.swift',
            TOUCH_DIR / 'DolphinShakeButton.swift',
        ):
            self.assertNotIn(b'\r\n', p.read_bytes(), f'CRLF found in {p}')

    def test_plugin_hotplug_external_display_and_telemetry_wiring(self):
        plugin = (BRIDGE_IOS / 'DolphinInternalBridgePlugin.mm').read_text(encoding='utf-8')
        # refreshTouchVisibility must markControllersChanged BEFORE checking acceptsTouchInput.
        refresh_fn = plugin.split('- (void)refreshTouchVisibility {', 1)[1].split('\n}', 1)[0]
        self.assertLess(refresh_fn.index('[self markControllersChanged];'),
                        refresh_fn.index('if (!self.acceptsTouchInput) return;'))
        # Missing 2nd/3rd/4th controller recovery compares live gamepad count vs snapshot MFi count.
        self.assertIn('if (liveGamepadCount != snapshotMfiCount)', plugin)
        # External display state changes reconcile controllers and log physical controller count.
        ext_block = plugin.split('external.stateChanged = ^(BOOL active) {', 1)[1].split('};', 1)[0]
        self.assertIn('[strong markControllersChanged];', ext_block)
        self.assertIn('@"physicalControllers"', ext_block)
        # Last controls slot persisted per session (fixes menu reopening reset to Player 1).
        self.assertIn('menu.slot = owner.lastControlsSlot;', plugin)
        self.assertIn('menu.onSlotChanged =', plugin)
        # Multi-slot diagnostics logged at launch & on controller changes.
        self.assertIn('DOLReadMultiSlotControllerDiagnosticsOnRuntime()', plugin)
        self.assertIn('@"input.multiplayer_state"', plugin)
        self.assertIn('@"input_multiplayer_state"', plugin)

    def test_controller_profiles_never_steal_other_player_and_preserve_custom_slots(self):
        header = (TOUCH_DIR / 'DolphinControllerProfiles.h').read_text(encoding='utf-8')
        mm = (TOUCH_DIR / 'DolphinControllerProfiles.mm').read_text(encoding='utf-8')
        self.assertIn('excludedDevices', header)
        self.assertIn('DOLSlotHasPhysicalControllerInSnapshot', header)
        self.assertIn('DOLRecordExplicitControllerProfileChoiceForSlot', header)
        self.assertIn('DOLReadMultiSlotControllerDiagnosticsOnRuntime', header)
        self.assertIn('PreferredPhysicalDevice(previousDevice, deviceNames, excludedDevices)', mm)
        self.assertIn('#slot%d', mm)
        # Runtime-queue purity preserved (no UIKit / main queue / dispatch_sync).
        code = re.sub(r'//[^\n]*|/\*.*?\*/', '', mm, flags=re.S)
        for forbidden in (r'\bdispatch_sync\b', r'\bdispatch_get_main_queue\b', r'<UIKit/', r'\bUI[A-Z][A-Za-z]+\b'):
            self.assertIsNone(re.search(forbidden, code), f'Forbidden {forbidden} in DolphinControllerProfiles.mm')

    def test_core_patch_script_multiplayer_idempotence_and_gpu_fix_preserved(self):
        mod = load_patch_module()
        # Verify our reserved Metal/GPU StateTracker fix is untouched.
        patch_text = PATCH_SCRIPT.read_text(encoding='utf-8')
        self.assertIn('m_efb_slot_max_r_prev', patch_text)
        # Verify BRIDGE_SOURCE includes the updated NeoStationSession.inc and NeoStationPerformance.inc.
        self.assertIn('#include "Core/HW/SI/SI_Device.h"', mod.BRIDGE_SOURCE)
        self.assertIn('#include "InputCommon/ControllerInterface/iOS/MFiController.h"', mod.BRIDGE_SOURCE)
        self.assertIn('DOLResetInputTelemetryCounters();', mod.BRIDGE_SOURCE)
        self.assertIn('DOLSetGameCubePortEnabled', mod.BRIDGE_SOURCE)
        self.assertIn('neostation_dolphin_record_gc_input', mod.BRIDGE_SOURCE)
        self.assertIn('neostation_dolphin_record_wii_input', mod.BRIDGE_SOURCE)
        self.assertIn('@"controllerToken"', mod.BRIDGE_SOURCE)
        self.assertIn('@"slotDevices"', mod.BRIDGE_SOURCE)
        self.assertIn('@"slotPortsActive"', mod.BRIDGE_SOURCE)

        # Run patch_local_multiplayer_inputs twice against realistic upstream stubs (2-pass idempotence).
        with tempfile.TemporaryDirectory(prefix='dolphin-mp-patch-') as tmp:
            root = Path(tmp)
            files = {
                'Source/Core/InputCommon/ControllerInterface/iOS/MFiController.h': (
                    'class MFiController : public Core::Device {\n'
                    'public:\n'
                    '  bool IsSameController(GCController* controller) const;\n'
                    'private:\n'
                    '  GCController* m_controller;\n'
                    '};\n'
                ),
                'Source/Core/InputCommon/ControllerInterface/iOS/MFiControllerScanner.mm': (
                    '- (void)controllerConnected:(NSNotification*)notification\n'
                    '{\n'
                    '  GCController* controller = (GCController*)notification.object;\n'
                    '  g_controller_interface.AddDevice(std::make_shared<ciface::iOS::MFiController>(controller));\n'
                    '}\n'
                ),
                'Source/Core/InputCommon/ControllerInterface/iOS/iOS.mm': (
                    'void InputBackend::PopulateDevices()\n'
                    '{\n'
                    '  for (GCController* controller in [GCController controllers])\n'
                    '    g_controller_interface.AddDevice(std::make_shared<MFiController>(controller));\n'
                    '}\n'
                ),
                'Source/Core/Core/HW/GCPadEmu.cpp': (
                    '#include "InputCommon/GCPadStatus.h"\n\n'
                    'GCPadStatus GCPad::GetInput() const\n{\n'
                    '  pad.triggerLeft = MapFloat<u8>(triggers[0], 0);\n'
                    '  pad.triggerRight = MapFloat<u8>(triggers[1], 0);\n\n'
                    '  return pad;\n}\n'
                ),
                'Source/Core/Core/HW/WiimoteEmu/WiimoteEmu.cpp': (
                    '#include "Core/HW/WiimoteEmu/DesiredWiimoteState.h"\n\n'
                    'void Wiimote::Update(const WiimoteEmu::DesiredWiimoteState& target_state)\n'
                    '{\n'
                    '  // Update buttons in the status struct which is sent in 99% of input reports.\n'
                    '  UpdateButtonsStatus(target_state);\n'
                    '}\n'
                ),
            }
            for rel, content in files.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding='utf-8')

            mod.patch_local_multiplayer_inputs(root)
            pass1 = {rel: (root / rel).read_text(encoding='utf-8') for rel in files}
            # Second pass must be a strict no-op (100% idempotent).
            mod.patch_local_multiplayer_inputs(root)
            pass2 = {rel: (root / rel).read_text(encoding='utf-8') for rel in files}
            self.assertEqual(pass1, pass2)
            self.assertIn('GetGCController()', pass1['Source/Core/InputCommon/ControllerInterface/iOS/MFiController.h'])
            self.assertIn('IsSameController(controller)', pass1['Source/Core/InputCommon/ControllerInterface/iOS/MFiControllerScanner.mm'])
            self.assertIn('extendedGamepad == nil && controller.microGamepad == nil', pass1['Source/Core/InputCommon/ControllerInterface/iOS/iOS.mm'])
            self.assertIn('neostation_dolphin_record_gc_input', pass1['Source/Core/Core/HW/GCPadEmu.cpp'])
            self.assertIn('neostation_dolphin_record_wii_input', pass1['Source/Core/Core/HW/WiimoteEmu/WiimoteEmu.cpp'])

    def test_touchscreen_haptics_default_core_patch_idempotence(self):
        mod = load_patch_module()
        with tempfile.TemporaryDirectory(prefix='dolphin-touch-haptics-patch-') as tmp:
            root = Path(tmp)
            files = {
                'Source/Core/InputCommon/ControllerInterface/iOS/Motor.h': (
                    'class Motor : public Core::Device::Output\n{\npublic:\n'
                    '  Motor(CHHapticEngine* engine, const std::string name);\n'
                    'private:\n'
                    '  const std::string m_name;\n'
                    '  ControlState m_last_state = 0.0;\n'
                    '};\n'
                ),
                'Source/Core/InputCommon/ControllerInterface/iOS/Motor.mm': (
                    'Motor::Motor(CHHapticEngine* engine, const std::string name) : m_haptic_engine(engine), m_name(std::move(name))\n{\n}\n\n'
                    'void Motor::SetState(ControlState state)\n'
                    '{\n'
                    '  std::lock_guard<std::mutex> guard(m_lock);\n\n'
                    '  if (!m_player_created || state == m_last_state)\n'
                    '    return;\n'
                    '}\n'
                ),
                'Source/Core/InputCommon/ControllerInterface/iOS/Touchscreen.mm': (
                    'Touchscreen::Touchscreen(int controller_id, bool wiimote)\n{\n'
                    '    AddOutput(new Motor(engine, ss.str()));\n'
                    '}\n'
                ),
            }
            for rel, content in files.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding='utf-8')
            mod.patch_touchscreen_haptics_default(root)
            pass1 = {rel: (root / rel).read_text(encoding='utf-8') for rel in files}
            mod.patch_touchscreen_haptics_default(root)
            pass2 = {rel: (root / rel).read_text(encoding='utf-8') for rel in files}
            self.assertEqual(pass1, pass2)
            self.assertIn('bool is_touchscreen = false', pass1['Source/Core/InputCommon/ControllerInterface/iOS/Motor.h'])
            self.assertIn('NeoStation.Dolphin.TouchHapticsEnabled', pass1['Source/Core/InputCommon/ControllerInterface/iOS/Motor.mm'])
            self.assertIn('AddOutput(new Motor(engine, ss.str(), true));', pass1['Source/Core/InputCommon/ControllerInterface/iOS/Touchscreen.mm'])


class DolphinLocalMultiplayerBehaviorTests(unittest.TestCase):
    def test_one_two_three_four_controllers_plug_and_play(self):
        mgr = SimulatedMultiplayerManager()
        for count in (1, 2, 3, 4):
            mgr.physical = [f'MFi/{i}/DualSense Wireless Controller' for i in range(count)]
            mgr.configure_physical_controllers()
            for wii in (0, 1):
                for s in range(4):
                    if s < count:
                        self.assertEqual(mgr.current_dev[wii][s], f'MFi/{s}/DualSense Wireless Controller')
                        self.assertTrue(mgr.ports_active[wii][s])
                    else:
                        self.assertEqual(mgr.current_dev[wii][s], '')
                        self.assertFalse(mgr.ports_active[wii][s])
                # Strict uniqueness: zero accidental double-assignments.
                assigned = [d for d in mgr.current_dev[wii] if d.startswith('MFi/')]
                self.assertEqual(len(assigned), len(set(assigned)))

    def test_two_identical_controllers_double_dash_and_melee(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Xbox Wireless Controller', 'MFi/1/Xbox Wireless Controller']
        mgr.configure_physical_controllers()
        mgr.running = True
        # Both GC ports enabled simultaneously with distinct identical controllers.
        self.assertEqual(mgr.current_dev[0][:2], ['MFi/0/Xbox Wireless Controller', 'MFi/1/Xbox Wireless Controller'])
        self.assertEqual(mgr.ports_active[0], [True, True, False, False])
        # Melee analog + digital triggers populated on both P1 and P2.
        for slot in (0, 1):
            self.assertEqual(mgr.active_bindings[0][slot]['Triggers/L-Analog'], '`L Trigger`')
            self.assertEqual(mgr.active_bindings[0][slot]['Triggers/R-Analog'], '`R Trigger`')
            self.assertEqual(mgr.active_bindings[0][slot]['Triggers/R'], '`R Trigger` > 0.25')

    def test_hotplug_before_and_after_game_launch(self):
        mgr = SimulatedMultiplayerManager()
        # Launch with 1 controller (e.g. Mario Kart: Double Dash!!).
        mgr.physical = ['MFi/0/ControllerA']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.ports_active[0], [True, False, False, False])
        mgr.running = True
        # Second controller connects mid-game -> Port 2 activates live without restart!
        mgr.physical = ['MFi/0/ControllerA', 'MFi/0/ControllerB']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][:2], ['MFi/0/ControllerA', 'MFi/0/ControllerB'])
        self.assertEqual(mgr.ports_active[0], [True, True, False, False])
        self.assertIn(('input.controller_connected', 'MFi/0/ControllerB'), mgr.events)

    def test_player2_disconnect_and_reconnect_preserves_custom_profile(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Xbox Wireless Controller', 'MFi/1/Xbox Wireless Controller']
        mgr.configure_physical_controllers()
        mgr.running = True
        # Customize P2 binding and manually confirm its controller.
        mgr.select_input_profile(0, 1, 'MFi/1/Xbox Wireless Controller', manual=True)
        mgr.edit_binding(0, 1, 'Buttons/A', '`Button X`')
        # P2 disconnects Bluetooth mid-game.
        mgr.physical = ['MFi/0/Xbox Wireless Controller']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][0], 'MFi/0/Xbox Wireless Controller')
        self.assertTrue(mgr.ports_active[0][0])
        self.assertEqual(mgr.current_dev[0][1], '')
        self.assertFalse(mgr.ports_active[0][1])
        self.assertIn(('input.controller_disconnected', 'MFi/1/Xbox Wireless Controller'), mgr.events)
        # P2 reconnects Bluetooth -> must restore Slot 2 AND its custom binding (verifies Audit Defect #6 fix!).
        mgr.physical = ['MFi/0/Xbox Wireless Controller', 'MFi/1/Xbox Wireless Controller']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][1], 'MFi/1/Xbox Wireless Controller')
        self.assertTrue(mgr.ports_active[0][1])
        self.assertEqual(mgr.active_bindings[0][1]['Buttons/A'], '`Button X`')

    def test_player1_disconnect_mid_game_does_not_steal_player2(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/DualSense', 'MFi/0/Xbox']
        mgr.configure_physical_controllers()
        mgr.running = True
        # P1 disconnects while P2 is racing.
        mgr.physical = ['MFi/0/Xbox']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][0], 'iOS/0/Touchscreen')
        self.assertEqual(mgr.current_dev[0][1], 'MFi/0/Xbox')
        self.assertEqual(mgr.ports_active[0], [True, True, False, False])
        # P1 reconnects -> returns straight to Slot 1 without disturbing P2.
        mgr.physical = ['MFi/0/Xbox', 'MFi/0/DualSense']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][:2], ['MFi/0/DualSense', 'MFi/0/Xbox'])

    def test_manual_swap_and_conflict_resolution_prevent_double_assignment(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Pad', 'MFi/1/Pad']
        mgr.configure_physical_controllers()
        mgr.running = True
        # User assigns Pad #1 to Player 2 -> clean 1-tap swap with Player 1, conflict logged.
        self.assertTrue(mgr.select_input_profile(0, 1, 'MFi/0/Pad', manual=True))
        self.assertEqual(mgr.current_dev[0][:2], ['MFi/1/Pad', 'MFi/0/Pad'])
        self.assertTrue(any(ev[0] == 'input.assignment_conflict' for ev in mgr.events))
        # Reconciling again must preserve the manual swap!
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][:2], ['MFi/1/Pad', 'MFi/0/Pad'])

    def test_manual_touchscreen_p1_and_disable_p2_are_respected(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Pad', 'MFi/1/Pad']
        mgr.configure_physical_controllers()
        mgr.running = True
        # User explicitly disables P2 and switches P1 to Touch.
        self.assertTrue(mgr.select_input_profile(0, 1, '', manual=True))
        self.assertTrue(mgr.select_input_profile(0, 0, 'iOS/0/Touchscreen', manual=True))
        self.assertFalse(mgr.ports_active[0][1])
        # Refresh must NOT snap P1 back to MFi/0/Pad or re-enable P2.
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][0], 'iOS/0/Touchscreen')
        self.assertEqual(mgr.current_dev[0][1], '')
        self.assertFalse(mgr.ports_active[0][1])
        # Cannot assign P1 touchscreen to P2 or disable P1.
        self.assertFalse(mgr.select_input_profile(0, 1, 'iOS/0/Touchscreen', manual=True))
        self.assertFalse(mgr.select_input_profile(0, 0, '', manual=True))

    def test_game_switch_without_closing_app_and_wii_touch_ir_isolation(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Xbox', 'MFi/1/Xbox']
        # Session 1: Mario Kart: Double Dash!! (GC)
        mgr.configure_physical_controllers()
        mgr.running = True
        # Stop Session 1 and launch Session 2: Mario Kart Wii (Wii) without closing app.
        mgr.running = False
        mgr.configure_physical_controllers()
        mgr.running = True
        self.assertEqual(mgr.current_dev[1][:2], ['MFi/0/Xbox', 'MFi/1/Xbox'])
        self.assertEqual(mgr.ports_active[1], [True, True, False, False])
        # P1 gets Touch IR augmentation; P2 does NOT get P1's touchscreen IR!
        self.assertIn('iOS/4/Touchscreen', mgr.active_bindings[1][0].get('IR/Up', ''))
        self.assertNotIn('iOS/4/Touchscreen', mgr.active_bindings[1][1].get('IR/Up', ''))
        # Session 3: Super Smash Bros. Melee (GC) with only 1 controller connected on cold launch.
        mgr.running = False
        mgr.physical = ['MFi/1/Xbox']
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][0], 'MFi/1/Xbox')
        self.assertEqual(mgr.ports_active[0], [True, False, False, False])

    def test_fresh_install_touchscreen_loads_valid_gc_and_wii_bindings(self):
        # Reproduce exact DolphiniOS cold boot with 0 physical controllers:
        # Pad::Initialize & Wiimote::Initialize set default device to iOS/0/Touchscreen
        # with desktop keyboard/mouse bindings. Must NOT poison [GC1.Touch]/[Wii1.Touch].
        mgr = SimulatedMultiplayerManager()
        mgr.current_dev[0][0] = 'iOS/0/Touchscreen'
        mgr.desktop_default[0][0] = True
        mgr.active_bindings[0][0] = {'Buttons/A': '`X`', 'Buttons/B': '`Z`', 'Buttons/Start': '`Return`'}
        mgr.current_dev[1][0] = 'iOS/0/Touchscreen'
        mgr.desktop_default[1][0] = True
        mgr.active_bindings[1][0] = {'Buttons/A': '`Left Click`', 'Buttons/B': '`Right Click`'}
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.current_dev[0][0], 'iOS/0/Touchscreen')
        self.assertEqual(mgr.active_bindings[0][0].get('Buttons/A'), '`Button 0`')
        self.assertEqual(mgr.active_bindings[0][0].get('Main Stick/Up'), '`Axis 11`')
        self.assertEqual(mgr.saved_profiles[(0, 0, 'Touch')].get('Buttons/A'), '`Button 0`')
        self.assertEqual(mgr.current_dev[1][0], 'iOS/4/Touchscreen')
        self.assertEqual(mgr.active_bindings[1][0].get('Buttons/A'), '`Button 100`')
        self.assertEqual(mgr.active_bindings[1][0].get('Nunchuk/Stick/Up'), '`Axis 203`')
        self.assertEqual(mgr.saved_profiles[(1, 0, 'Touch')].get('Buttons/A'), '`Button 100`')

    def test_upgrade_self_heals_poisoned_gc_and_wii_touch_profiles_while_preserving_custom_touch(self):
        # Reproduce IPA 962 affected user: poisoned GCPadNew.ini, WiimoteNew.ini, and NeoStationSession.ini.
        mgr = SimulatedMultiplayerManager()
        mgr.current_dev[0][0] = 'iOS/0/Touchscreen'
        mgr.active_bindings[0][0] = {'Buttons/A': '`X`', 'Buttons/B': '`Z`'}
        mgr.saved_profiles[(0, 0, 'Touch')] = {'Buttons/A': '`X`', 'Buttons/B': '`Z`'}
        mgr.current_dev[1][0] = 'iOS/4/Touchscreen'
        mgr.active_bindings[1][0] = {'Buttons/A': '`Left Click`', 'IR/Up': '`iOS/4/Touchscreen:Axis 112`'}
        mgr.saved_profiles[(1, 0, 'Touch')] = {'Buttons/A': '`Left Click`', 'IR/Up': '`iOS/4/Touchscreen:Axis 112`'}
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.active_bindings[0][0].get('Buttons/A'), '`Button 0`')
        self.assertEqual(mgr.active_bindings[1][0].get('Buttons/A'), '`Button 100`')
        self.assertIn(('input.touch_profile_healed', '0:0'), mgr.events)
        self.assertIn(('input.touch_profile_healed', '1:0'), mgr.events)
        # Valid user customization on Touch (e.g. swapping A and B) must be preserved across relaunches.
        mgr.edit_binding(0, 0, 'Buttons/A', '`Button 1`')
        mgr.input_mode[0][0] = ''
        mgr.configure_physical_controllers()
        self.assertEqual(mgr.active_bindings[0][0].get('Buttons/A'), '`Button 1`')

    def test_netplay_guard_freezes_port_mutations(self):
        mgr = SimulatedMultiplayerManager()
        mgr.physical = ['MFi/0/Pad']
        mgr.configure_physical_controllers()
        mgr.running = True
        mgr.netplay_running = True
        mgr.physical = ['MFi/0/Pad', 'MFi/1/Pad']
        mgr.configure_physical_controllers()
        # During NetPlay, local hotplug must not override NetPlay's SI/Wiimote port map.
        self.assertEqual(mgr.ports_active[0], [True, False, False, False])
        self.assertEqual(mgr.ports_active[1], [True, False, False, False])


if __name__ == '__main__':
    unittest.main()
