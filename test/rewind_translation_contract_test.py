#!/usr/bin/env python3
"""Contract tests for RewindTranslation (universal real-time Apple Vision + Translation module).

Verifies:
- Dynamic framework podspec (no static_framework = true) using public Apple APIs only.
- All 7 emulation engine bridge podspecs declare `s.dependency 'rewind_translation'`.
- All 7 emulation bridges integrate RewindTranslation session lifecycle & in-game menu entry.
- All 12 RewindBox UI locales are present and complete in RBTranslationLocale.swift.
- Strict privacy in RBTranslationMetricsJournal.swift (numeric telemetry only, no dialogue logging).
- No external translation HTTP APIs or private Apple APIs referenced anywhere in packages/rewind_translation.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PKG = ROOT / 'packages/rewind_translation'
CLASSES = PKG / 'ios/Classes'

ALL_ENGINE_PODS = (
    'libretro_internal_bridge',
    'melonx_internal_bridge',
    's2arm_engine_bridge',
    'dolphin_internal_bridge',
    'rpcs3_internal_bridge',
    'armsx2_internal_bridge',
    'xenia_internal_bridge',
    'beetle_metal_internal_bridge',
    'desmume_metal_internal_bridge',
    'mupen_metal_internal_bridge',
)

EXPECTED_LOCALES = ('en', 'fr', 'de', 'es', 'it', 'pt', 'ru', 'id', 'ja', 'ko', 'zh', 'zh_Hant')


class RewindTranslationContractTest(unittest.TestCase):
    def test_workspace_and_dynamic_podspec(self):
        pubspec = (ROOT / 'pubspec.yaml').read_text(encoding='utf-8')
        self.assertIn('- packages/rewind_translation', pubspec)
        self.assertIn('rewind_translation:', pubspec)

        podspec = (PKG / 'ios/rewind_translation.podspec').read_text(encoding='utf-8')
        self.assertIsNone(re.search(r'^\s*s\.static_framework\s*=\s*true', podspec, re.M))
        self.assertIn("s.public_header_files = 'Classes/Public/RewindTranslation.h'", podspec)
        self.assertIn("'Vision'", podspec)
        self.assertIn("'Translation'", podspec)
        self.assertIn("'Metal'", podspec)
        self.assertIn("s.swift_version = '6.0'", podspec)
        self.assertIn("s.platform      = :ios, '18.0'", podspec)

    def test_all_seven_engine_pods_depend_on_rewind_translation(self):
        for pod in ALL_ENGINE_PODS:
            path = ROOT / 'packages' / pod / 'ios' / f'{pod}.podspec'
            self.assertTrue(path.is_file(), f'Missing podspec for {pod}')
            text = path.read_text(encoding='utf-8')
            self.assertIn("s.dependency 'rewind_translation'", text, pod)

    def test_all_seven_engine_bridges_wire_session_and_menu(self):
        checks = {
            'packages/libretro_internal_bridge/ios/Classes/LibretroSession.m': (
                'RBTranslationSessionHandle',
                'RBTranslationMenuTitle',
                'rawFrameTap',
                'onCloseAndResume',
            ),
            'packages/melonx_internal_bridge/ios/Classes/MeloNXMetalSessionViewController.swift': (
                'RBTranslationSwiftSession',
                'RBTranslationBridgeFacade.menuTitle',
                'translationFrameTap',
                'onCloseAndResume',
            ),
            'packages/s2arm_engine_bridge/ios/Classes/S2ArmSessionMenu.m': (
                'RBTranslationSessionHandle',
                'RBTranslationMenuTitle',
                'showTranslationSettings',
                'onCloseAndResume',
            ),
            'packages/dolphin_internal_bridge/ios/Classes/DolphinInternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'makeTranslationSettings',
                'onCloseAndResume',
            ),
            'packages/dolphin_internal_bridge/ios/Classes/DolphinSessionMenu.mm': (
                'RBTranslationMenuTitle',
                'dolphin.menu.autoTranslation',
            ),
            'packages/rpcs3_internal_bridge/ios/Classes/Rpcs3InternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'makeTranslationSettings',
                'onCloseAndResume',
            ),
            'packages/rpcs3_internal_bridge/ios/Classes/Rpcs3SessionMenu.mm': (
                'RBTranslationMenuTitle',
                'rpcs3.menu.autoTranslation',
            ),
            'packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'makeTranslationSettings',
                'onCloseAndResume',
            ),
            'packages/armsx2_internal_bridge/ios/Classes/Armsx2SessionMenu.mm': (
                'RBTranslationMenuTitle',
                'armsx2.menu.autoTranslation',
            ),
            'packages/xenia_internal_bridge/ios/Classes/XeniaInternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'sessionMenuMakeTranslationSettings',
                'onCloseAndResume',
            ),
            'packages/xenia_internal_bridge/ios/Classes/XeniaSessionMenu.mm': (
                'RBTranslationMenuTitle',
                'xenia.menu.autoTranslation',
            ),
            'packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalInternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'RBTranslationMenuTitle',
                'RBTranslationMenuSummary',
                'onCloseAndResume',
            ),
            'packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalInternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'RBTranslationMenuTitle',
                'RBTranslationMenuSummary',
                'onCloseAndResume',
            ),
            'packages/mupen_metal_internal_bridge/ios/Classes/MupenMetalInternalBridgePlugin.mm': (
                'RBTranslationSessionHandle',
                'RBTranslationMenuTitle',
                'RBTranslationMenuSummary',
                'onCloseAndResume',
            ),
        }
        for rel, tokens in checks.items():
            text = (ROOT / rel).read_text(encoding='utf-8')
            for token in tokens:
                self.assertIn(token, text, f'{rel} missing {token}')

    def test_required_apple_public_apis_used_and_no_external_services(self):
        vision = (CLASSES / 'Core/RBTranslationVisionEngine.swift').read_text(encoding='utf-8')
        for symbol in ('VNRecognizeTextRequest', 'VNImageRequestHandler', 'VNRecognizedText', 'supportedRecognitionLanguages'):
            self.assertIn(symbol, vision)

        apple = (CLASSES / 'Core/RBTranslationAppleEngine.swift').read_text(encoding='utf-8')
        for symbol in (
            'TranslationSession',
            'TranslationSession.Request',
            'translations(from:',
            'prepareTranslation()',
            'LanguageAvailability',
            '.translationTask(',
            'clientIdentifier',
            'modelNotInstalled',
            'allowsInteractivePresentation',
        ):
            self.assertIn(symbol, apple)

        # No external translation URLs, URLSession calls, or private API selectors.
        for path in CLASSES.rglob('*'):
            if not path.is_file():
                continue
            text = path.read_text(encoding='utf-8')
            for forbidden in ('URLSession', 'googleapis.com', 'deepl.com', 'openai.com', 'NSClassFromString("_', 'dlopen'):
                self.assertNotIn(forbidden, text, f'Forbidden token {forbidden} in {path}')

    def test_all_twelve_locales_have_complete_key_sets(self):
        locale_src = (CLASSES / 'Core/RBTranslationLocale.swift').read_text(encoding='utf-8')
        en_match = re.search(r'"en": \[(.*?)\n        \],', locale_src, re.S)
        self.assertIsNotNone(en_match)
        en_keys = set(re.findall(r'"([a-z0-9_]+)":\s*"', en_match.group(1)))
        self.assertGreaterEqual(len(en_keys), 35)

        for code in EXPECTED_LOCALES:
            pattern = rf'"{re.escape(code)}": \[(.*?)\n        \],'
            match = re.search(pattern, locale_src, re.S)
            self.assertIsNotNone(match, f'Missing locale table for {code}')
            keys = set(re.findall(r'"([a-z0-9_]+)":\s*"', match.group(1)))
            self.assertEqual(keys, en_keys, f'Key mismatch for locale {code}')

    def test_privacy_safe_metrics_journal(self):
        journal = (CLASSES / 'Core/RBTranslationMetricsJournal.swift').read_text(encoding='utf-8')
        self.assertIn('rewind_translation_live.log', journal)
        for key in ('rej_hud=', 'rej_lowq=', 'merged=', 'menu_sep=', 'locked=', 'roi_passes=', 'retries=', 'stable_drift='):
            self.assertIn(key, journal)
        for forbidden in ('sourceText', 'translatedText', 'recognizedText', 'cgImage', 'pixelBuffer'):
            self.assertNotIn(forbidden, journal)

    def test_diagnostics_directory_routes_translation_journal(self):
        diag = (ROOT / 'lib/services/diagnostics_directory.dart').read_text(encoding='utf-8')
        self.assertIn("if (value.startsWith('rewind_translation')) return 'System/Translation';", diag)


if __name__ == '__main__':
    unittest.main()
