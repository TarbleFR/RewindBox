#!/usr/bin/env python3
"""Every empty playlist stays directly inside the playlist route: it shows the
shared quiet empty state (SwitchPlaylistEmptyState, with no legacy NeoStation
recursive-scan card) and keeps the route's top-right import button available
for every embedded engine, including alias/cased folder names."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'lib/screens/game_screen/my_games_list.dart').read_text(encoding='utf-8')
body = source.split('Widget _buildEmptyState() {', 1)[1].split('\n  ///', 1)[0]
failures = []

if 'return SwitchPlaylistEmptyState(' not in body:
    failures.append('_buildEmptyState() does not return SwitchPlaylistEmptyState unconditionally')
for forbidden in ('AppLocale.recursiveScan', 'AppLocale.checkRomFiles', 'setRecursiveScan'):
    if forbidden in source:
        failures.append(f'legacy NeoStation empty-state reference still present: {forbidden}')

for getter, folder in (
    ('_isRpcs3Library', 'ps3'),
    ('_isArmsx2Library', 'ps2'),
    ('_isXeniaLibrary', 'xbox360'),
    ('_isS2ArmLibrary', 'switch2'),
    ('_isSwitchLibrary', 'switch'),
):
    if not re.search(rf"bool get {getter}\s*=>[^;]*'{folder}'", source):
        failures.append(f'{getter} no longer resolves the {folder} library')

if '_isDolphinLibrary' not in source or 'DolphinInternalV2Service.isDolphinSystem' not in source:
    failures.append('_isDolphinLibrary no longer resolves Dolphin libraries')

call = body.split('return SwitchPlaylistEmptyState(', 1)[1].split(');', 1)[0]
for expected in (
    'hint:',
    '_isXeniaLibrary',
    "XeniaLocale.text(context, 'emptyBody')",
    '_isS2ArmLibrary',
    "Switch2LibraryLocale.text(context, 'emptyHint')",
    '_isRpcs3Library',
    "Rpcs3UiLocale.text(context, 'emptyLibrary')",
):
    if expected not in call:
        failures.append(f'empty state hint missing: {expected}')

for builder in (
    '_buildDolphinImportAction()',
    '_buildArmsx2ImportAction()',
    '_buildXeniaImportAction()',
    '_buildS2ArmImportAction()',
    '_buildLibretroImportAction()',
    '_buildMelonxImportAction()',
    'Rpcs3InternalPlaylistActions(',
):
    if builder not in source:
        failures.append(builder + ' is no longer shown by the route')

if failures:
    sys.exit('FAILED: ' + '; '.join(failures))
print('embedded playlist empty state: OK')
