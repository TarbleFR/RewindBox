#!/usr/bin/env python3
"""Build assets/data/community_controller_skins.json from verified community skin sources.

Every entry is link-only (zero third-party artwork is hosted in RewindBox):
- Pinned GitHub repositories containing .manicskin / .deltaskin files;
- Pinned GitHub Releases of TheMameKing (CC BY 4.0) multi-skin Flex packs,
  referencing each individual .manicskin member via `archiveEntry` so the app
  inspects and downloads only the chosen member directly from the creator's
  GitHub Release via HTTP Range;
- Direct .deltaskin files listed by Skins4Delta (skins4delta.com) with creator
  attribution and preview thumbnails.

Every candidate archive is validated against RewindBox's exact console & layout
rules (LibretroSkin.m `consolesForGameTypeIdentifier:` + DolphinSkins.inspect),
and strictly deduplicated against the live Provenance Skin Catalog and the
Delta Skins site.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import html as html_lib
import io
import json
import os
import re
import struct
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUTPUT = ROOT / 'assets/data/community_controller_skins.json'
USER_AGENT = 'RewindBox-CommunitySkinsBuilder/1.0'

# Pinned GitHub skin repositories (tracked by tools/catalogues/watch.py).
PINNED_REPOS = {
    'manic-emu-skins': {
        'name': 'Manic EMU Official Skins',
        'repository': 'Manic-EMU/ManicEMUSkins',
        'commit': '63c04f92febba461d10ea16ef00b0f76199a5b20',
        'source': 'manic-emu',
        'author': 'Manic EMU',
        'license': 'CC BY 4.0',
        'url': 'https://github.com/Manic-EMU/ManicEMUSkins',
        'kind': 'tree',
    },
    'bward-manic-nds-3ds': {
        'name': 'bward-dev1 Manic NDS & 3DS Skins',
        'repository': 'bward-dev1/manic-nds-3ds-skins',
        'commit': 'cd2a64e255f288992fc1e64500df7120dc406e30',
        'source': 'manic-emu',
        'author': 'bward-dev1',
        'license': 'GPL-2.0',
        'url': 'https://github.com/bward-dev1/manic-nds-3ds-skins',
        'kind': 'tree',
    },
    'leeaoshuang-manic': {
        'name': 'LeeAoshuang Manic Skins',
        'repository': 'LeeAoshuang/ManicSkins',
        'commit': '687372aaef57e8c0a1ddd67ee688129da12dd5b8',
        'source': 'manic-emu',
        'author': 'LeeAoshuang',
        'license': None,
        'url': 'https://github.com/LeeAoshuang/ManicSkins',
        'kind': 'tree',
    },
    'aikeen8-3ds-manic': {
        'name': 'aikeen8 3DS Manic Skins',
        'repository': 'aikeen8/3ds-manic-skins-collection',
        'commit': 'dd50653c1a44455805eed237ee9da714739adfea',
        'source': 'manic-emu',
        'author': 'aikeen8',
        'license': None,
        'url': 'https://github.com/aikeen8/3ds-manic-skins-collection',
        'kind': 'tree',
    },
    'themameking-console-flex': {
        'name': 'TheMameKing Console Flex Skins',
        'repository': 'TheMameKing/manic-emu-console-skins',
        'commit': '5d66ba93df27668f553c0a6e24f8caed68cf22d0',
        'source': 'manic-emu',
        'author': 'TheMameKing',
        'license': 'CC BY 4.0',
        'url': 'https://github.com/TheMameKing/manic-emu-console-skins',
        'kind': 'release_zips',
        # Release tags NOT mirrored by Provenance-Emu/skins (verified against live sources.json).
        'release_tags': [
            'FDS-Flex',
            'PS2-Flex',
            'PSP-Flex',
            'PS1-Flex',
            'N64-Flex',
            'GameCube-Flex',
            'WonderSwan-Flex',
            'PCE-Flex',
            '3DS-Flex',
            'Virtual-Boy-Flex',
            'Master-System-Flex',
            'Game-Gear-Flex',
            'SG-1000-Flex',
            'SegaCD-Flex',
            '32x-Flex',
            'DS-Flex',
            'SNES-Flex',
            'NES-Flex',
            'Gameboy-Flex',
            'Gameboy-Color-Flex',
            'Gameboy-Advance-Flex',
            'Genesis-Not-Combined',
            'Genesis-Left-Handed-Pad-Order',
            'Genesis-Left-Handed-Mirror',
            'Genesis-FLEX',
            'Genesis',
        ],
    },
    'themameking-arcade-flex': {
        'name': 'TheMameKing Arcade Flex Skins',
        'repository': 'TheMameKing/manic-emu-arcade-skins',
        'commit': '83f89c2f92af19c2890d53a87ee7179fe9ff463d',
        'source': 'manic-emu',
        'author': 'TheMameKing',
        'license': 'CC BY 4.0',
        'url': 'https://github.com/TheMameKing/manic-emu-arcade-skins',
        'kind': 'release_zips',
        # Newer Arcade Flex releases after Provenance's v1.11 pin.
        'release_tags': [
            'v1.16',
            'v1.15',
            'v1.14',
            'v1.13',
            'v1.12',
            'v1.13-Singles',
        ],
    },
    'sv-deltaskins': {
        'name': 'SV-DeltaSkins',
        'repository': 'simonevisciano/SV-DeltaSkins',
        'commit': '51f1b858ef90f2995a7b2cf4dabcc27715560e32',
        'source': 'community-skins',
        'author': 'simonevisciano',
        'license': None,
        'url': 'https://github.com/simonevisciano/SV-DeltaSkins',
        'kind': 'tree',
    },
    'leahsiddall-deltaskins': {
        'name': 'leahsiddall Delta Skins',
        'repository': 'leahsiddall/deltaskins',
        'commit': '74278076428de9ffed261e80602e10aa4904ce20',
        'source': 'community-skins',
        'author': 'leahsiddall',
        'license': 'MIT',
        'url': 'https://github.com/leahsiddall/deltaskins',
        'kind': 'tree',
    },
    'whoisryosuke-onyx': {
        'name': 'Onyx 3D Delta Skins',
        'repository': 'whoisryosuke/delta-skin-onyx',
        'commit': '61bc2b9d6f033ef8467b908a4de779882da208c6',
        'source': 'community-skins',
        'author': 'whoisryosuke',
        'license': None,
        'url': 'https://github.com/whoisryosuke/delta-skin-onyx',
        'kind': 'tree',
    },
    'ruben172-deltaskins': {
        'name': 'Ruben172 Delta Skins',
        'repository': 'Ruben172/DeltaSkins',
        'commit': 'f27d416281b60f6f3cd390767a2514607d98449c',
        'source': 'community-skins',
        'author': 'Ruben172',
        'license': None,
        'url': 'https://github.com/Ruben172/DeltaSkins',
        'kind': 'tree',
    },
    'mtcbx-deltaskin': {
        'name': 'mtcbx DS Skins',
        'repository': 'mtcbx/mtcbxDeltaSkin',
        'commit': '7014241db56aa30a738822fa22ed383e73e9f668',
        'source': 'community-skins',
        'author': 'mtcbx',
        'license': None,
        'url': 'https://github.com/mtcbx/mtcbxDeltaSkin',
        'kind': 'tree',
    },
    'delta-duo-nds': {
        'name': 'iPhone Duo NDS Skin',
        'repository': '5vstn8vj2k-jpg/delta-duo-nds-skin',
        'commit': '60037c7ff0df4b6d1995b3dd79cbc2498090bba2',
        'source': 'community-skins',
        'author': '5vstn8vj2k-jpg',
        'license': None,
        'url': 'https://github.com/5vstn8vj2k-jpg/delta-duo-nds-skin',
        'kind': 'tree',
    },
    'gamebaby-delta': {
        'name': 'GAMEBABY Delta Skins',
        'repository': 'mmmmmmarcus/GAMEBABY-Skin-for-Delta',
        'commit': 'eb27a71df91829b9812ebb40a25cf1662b3f9718',
        'source': 'community-skins',
        'author': 'mmmmmmarcus',
        'license': None,
        'url': 'https://github.com/mmmmmmarcus/GAMEBABY-Skin-for-Delta',
        'kind': 'tree',
    },
    'realdemirhd-skins': {
        'name': 'realdemirHD Delta Skins',
        'repository': 'realdemirHD/delta-emulator-skins',
        'commit': 'e4d13f0341855aaaf8f1c20ec21bf9be57a2f031',
        'source': 'community-skins',
        'author': 'realdemirHD',
        'license': None,
        'url': 'https://github.com/realdemirHD/delta-emulator-skins',
        'kind': 'tree',
    },
    'andrido-kagura-ds': {
        'name': 'Kagura DS Skin',
        'repository': 'andrido/kagura-ds-skin-deltaEmulator',
        'commit': '30b8e66d3681974a82d9a10585e3d11a4ecbb00b',
        'source': 'community-skins',
        'author': 'andrido',
        'license': None,
        'url': 'https://github.com/andrido/kagura-ds-skin-deltaEmulator',
        'kind': 'tree',
    },
    'andreabenedetti-nds': {
        'name': 'andreabenedetti NDS Skins',
        'repository': 'andreabenedetti/ndsDeltaSkins',
        'commit': '3943edced8b278d6817af0f4b1ad9b4927edfefe',
        'source': 'community-skins',
        'author': 'andreabenedetti',
        'license': None,
        'url': 'https://github.com/andreabenedetti/ndsDeltaSkins',
        'kind': 'tree',
    },
    'delta-absorb': {
        'name': 'Absorb Delta Skins',
        'repository': 'AndrewHaglund/delta-absorb',
        'commit': '5d58568ee65a471631f3c537611ca7514c145d6d',
        'source': 'community-skins',
        'author': 'AndrewHaglund',
        'license': None,
        'url': 'https://github.com/AndrewHaglund/delta-absorb',
        'kind': 'tree',
    },
    'epicminer256-deltaskins': {
        'name': 'Epicminer256 Delta Skins',
        'repository': 'Epicminer256/deltaskins',
        'commit': '8b4faba6f02ac32123131cc293c9d4e929972001',
        'source': 'community-skins',
        'author': 'Epicminer256',
        'license': None,
        'url': 'https://github.com/Epicminer256/deltaskins',
        'kind': 'tree',
    },
    'njdom24-gamepads': {
        'name': 'njdom24 Skins',
        'repository': 'njdom24/retroarch-gamepads',
        'commit': 'a9fd3e5928ffd0b7e029eac6d9482f5ac29b552e',
        'source': 'community-skins',
        'author': 'njdom24',
        'license': None,
        'url': 'https://github.com/njdom24/retroarch-gamepads',
        'kind': 'tree',
    },
    # --- December 2026 Expansion (verified live via GitHub API) ---
    'manic-emu-app-skins': {
        'name': 'Manic EMU Built-in Skins',
        'repository': 'Manic-EMU/ManicEMU',
        'commit': '3a65aa1898a61c089217ae1d0ef448a4919834d2',
        'source': 'manic-emu',
        'author': 'Manic EMU',
        'license': 'AGPL-3.0',
        'url': 'https://github.com/Manic-EMU/ManicEMU',
        'kind': 'tree',
    },
    'masonkoleh-deltaskins': {
        'name': 'masonkoleh Delta Skins',
        'repository': 'masonkoleh/deltaskins',
        'commit': 'c5fb96d718d010b411562f7d9c5806ba2c36e037',
        'source': 'community-skins',
        'author': 'masonkoleh',
        'license': None,
        'url': 'https://github.com/masonkoleh/deltaskins',
        'kind': 'tree',
    },
    'polyphian-deltaemu': {
        'name': 'Polyphian deltaEmu Skins',
        'repository': 'Polyphian/deltaEmu',
        'commit': 'a3c2411e99fb18ebc4aa50745da4548b9d37ed77',
        'source': 'community-skins',
        'author': 'Polyphian',
        'license': None,
        'url': 'https://github.com/Polyphian/deltaEmu',
        'kind': 'tree',
    },
    'liam-douglas-manic': {
        'name': 'Liam-Douglas Manic Skins',
        'repository': 'Liam-Douglas/Manic-skins',
        'commit': 'c7dee804b8086120a238f686d2227fae57b88837',
        'source': 'manic-emu',
        'author': 'Liam-Douglas',
        'license': None,
        'url': 'https://github.com/Liam-Douglas/Manic-skins',
        'kind': 'tree',
    },
    'jesseazizi-delta-skins': {
        'name': 'jesseazizi Delta Skins',
        'repository': 'jesseazizi/delta-skins',
        'commit': 'ce3b87c7cb9e5e790410eafa09fc31c4c21b5f6d',
        'source': 'community-skins',
        'author': 'jesseazizi',
        'license': None,
        'url': 'https://github.com/jesseazizi/delta-skins',
        'kind': 'tree',
    },
    'roundestofmen-nds': {
        'name': 'RoundestofMen NDS Skins',
        'repository': 'RoundestofMen/NDS-Skins',
        'commit': 'fbb9d8dff146a7538dc2d03d02f34cccb836d1c9',
        'source': 'community-skins',
        'author': 'RoundestofMen',
        'license': 'GPL-3.0',
        'url': 'https://github.com/RoundestofMen/NDS-Skins',
        'kind': 'tree',
    },
    'metalsyntax-deltavita': {
        'name': 'MetalSyntax DeltaVita Skins',
        'repository': 'MetalSyntax/DeltaVita',
        'commit': '9084b1d8cfef81b79a68bba046a740141e0712ad',
        'source': 'community-skins',
        'author': 'MetalSyntax',
        'license': 'GPL-3.0',
        'url': 'https://github.com/MetalSyntax/DeltaVita',
        'kind': 'tree',
    },
    'metalsyntax-deltadroid': {
        'name': 'MetalSyntax DeltaDroid Skins',
        'repository': 'MetalSyntax/DeltaDroid',
        'commit': '142209b46961eedbedb4946c74f4843fd419c787',
        'source': 'community-skins',
        'author': 'MetalSyntax',
        'license': 'GPL-3.0',
        'url': 'https://github.com/MetalSyntax/DeltaDroid',
        'kind': 'tree',
    },
    'superokazaki-delta-skins': {
        'name': 'SuperOkazaki Delta Skins',
        'repository': 'SuperOkazaki/Delta-Skins',
        'commit': 'fc5b53446ddd0c2d49f44181412efaa4e47d49f7',
        'source': 'community-skins',
        'author': 'SuperOkazaki',
        'license': 'GPL-3.0',
        'url': 'https://github.com/SuperOkazaki/Delta-Skins',
        'kind': 'tree',
    },
    'wasokeli-fleuro': {
        'name': 'Fleuro Delta Skins',
        'repository': 'wasokeli/fleuro',
        'commit': '059eba95cb4fd183e881aa673a56acd064972a15',
        'source': 'community-skins',
        'author': 'wasokeli',
        'license': None,
        'url': 'https://github.com/wasokeli/fleuro',
        'kind': 'tree',
    },
    'bradenhirschi-deltaskins': {
        'name': 'bradenhirschi Delta Skins',
        'repository': 'bradenhirschi/deltaskins',
        'commit': '0fd771561df9c089b1b016e32bdf95264cf7bf8b',
        'source': 'community-skins',
        'author': 'bradenhirschi',
        'license': None,
        'url': 'https://github.com/bradenhirschi/deltaskins',
        'kind': 'tree',
    },
    'ammako-fantastic-pancake': {
        'name': 'Ammako Fantastic Pancake Skins',
        'repository': 'Ammako/fantastic-pancake',
        'commit': '3cf924cef809dd1f3c75320f7882088c498f5940',
        'source': 'community-skins',
        'author': 'Ammako',
        'license': None,
        'url': 'https://github.com/Ammako/fantastic-pancake',
        'kind': 'tree',
    },
    'belle000-custom-delta': {
        'name': 'belle000 Custom Delta Skins',
        'repository': 'belle000/Custom-Delta-Skins',
        'commit': '851c3c4e47845a89544b6d64d94d26c152ed7faa',
        'source': 'community-skins',
        'author': 'belle000',
        'license': None,
        'url': 'https://github.com/belle000/Custom-Delta-Skins',
        'kind': 'tree',
    },
    'aphaits-deltaskin-template': {
        'name': 'aphaits Delta Skins',
        'repository': 'aphaits/Deltaskin-Template',
        'commit': '2980ac741c9ab96aa3d794108ac95c8bdbca6c19',
        'source': 'community-skins',
        'author': 'aphaits',
        'license': 'CC0-1.0',
        'url': 'https://github.com/aphaits/Deltaskin-Template',
        'kind': 'tree',
    },
    'smashandclash-delta': {
        'name': 'smashandclash Delta Skins',
        'repository': 'smashandclash/delta',
        'commit': 'c396b4f04c5c46ef3662d701cf69f57740ae1355',
        'source': 'community-skins',
        'author': 'smashandclash',
        'license': None,
        'url': 'https://github.com/smashandclash/delta',
        'kind': 'tree',
    },
    'manish-ach-prismadvance': {
        'name': 'prismAdvance GBA Skin',
        'repository': 'manish-ach/prismAdvance',
        'commit': 'c10d04a4cd646ee619253e921ae9e20b4b66a66e',
        'source': 'community-skins',
        'author': 'manish-ach',
        'license': 'MPL-2.0',
        'url': 'https://github.com/manish-ach/prismAdvance',
        'kind': 'tree',
    },
    'raijeku-delta-skins': {
        'name': 'Raijeku Delta Skins',
        'repository': 'Raijeku/delta-skins',
        'commit': '0a2d78bdf71dcfceb22a6b0767654588364a4422',
        'source': 'community-skins',
        'author': 'Raijeku',
        'license': 'CC-BY-4.0',
        'url': 'https://github.com/Raijeku/delta-skins',
        'kind': 'tree',
    },
    'nirvanabear-grizzly-paw': {
        'name': 'Grizzly Paw Delta Skin',
        'repository': 'nirvanabear/delta-grizzly-paw',
        'commit': '3065efb37a924a85ae9af5a22035c4aa3b75a151',
        'source': 'community-skins',
        'author': 'nirvanabear',
        'license': 'MIT',
        'url': 'https://github.com/nirvanabear/delta-grizzly-paw',
        'kind': 'tree',
    },
    'angelschavez-sonicrush': {
        'name': 'AngelSChavez Sonic Rush NDS Skin',
        'repository': 'AngelSChavez/Delta-NDS-SonicRush-Skin',
        'commit': '23ea99b25cabf24be6bef53638f71717b80e8dd0',
        'source': 'community-skins',
        'author': 'AngelSChavez',
        'license': None,
        'url': 'https://github.com/AngelSChavez/Delta-NDS-SonicRush-Skin',
        'kind': 'tree',
    },
    'angelschavez-ydenn': {
        'name': 'AngelSChavez Ydenn NDS Skin',
        'repository': 'AngelSChavez/Delta-NDS-Skin-ydennpensterMODIFED',
        'commit': '3b4398ceadcdebc7a1c24c0b21f159d5e2a17a2b',
        'source': 'community-skins',
        'author': 'AngelSChavez',
        'license': None,
        'url': 'https://github.com/AngelSChavez/Delta-NDS-Skin-ydennpensterMODIFED',
        'kind': 'tree',
    },
    'rajsodhinyu-deltaskins': {
        'name': 'rajsodhinyu Delta Skins',
        'repository': 'rajsodhinyu/deltaskins',
        'commit': '86df5dc9fe8f9bec50288a9e54a3e40e8b6a7203',
        'source': 'community-skins',
        'author': 'rajsodhinyu',
        'license': None,
        'url': 'https://github.com/rajsodhinyu/deltaskins',
        'kind': 'tree',
    },
    # --- GitHub Release direct .deltaskin / .manicskin assets ---
    'keewhi-sp': {
        'name': 'KeeWhi SP Delta Skins',
        'repository': 'keewhi/KeeWhiSP',
        'commit': 'cb2f2a4627ef55a9404a53df67af10fe568aac4b',
        'source': 'community-skins',
        'author': 'keewhi',
        'license': None,
        'url': 'https://github.com/keewhi/KeeWhiSP',
        'kind': 'release_assets',
    },
    'keewhi-color': {
        'name': 'KeeWhi Color Delta Skins',
        'repository': 'keewhi/keewhicolor',
        'commit': '56d1e16af7d2e6214098ca2ddbc32b3e4f6e84bc',
        'source': 'community-skins',
        'author': 'keewhi',
        'license': None,
        'url': 'https://github.com/keewhi/keewhicolor',
        'kind': 'release_assets',
    },
    'kaisxu-onebutton': {
        'name': 'OneButton Delta Skins',
        'repository': 'kaisxu/onebutton-delta-skins',
        'commit': 'f3b4f90882013cea17e73f465b89295fb8da0fd8',
        'source': 'community-skins',
        'author': 'kaisxu',
        'license': None,
        'url': 'https://github.com/kaisxu/onebutton-delta-skins',
        'kind': 'release_assets',
    },
    'nobidevs-poketgba': {
        'name': 'poketGBA Delta Skins',
        'repository': 'NobiDevs/poketGBA',
        'commit': '8225b4f04a072e0c9f187496180be526080e25e7',
        'source': 'community-skins',
        'author': 'NobiDevs',
        'license': None,
        'url': 'https://github.com/NobiDevs/poketGBA',
        'kind': 'release_assets',
    },
    'athattayathu-ergo': {
        'name': 'Ergo Delta Skin',
        'repository': 'athattayathu/ergo-delta-skin',
        'commit': '270590fd0ad8f37910c6d025f080d049e0f99ecb',
        'source': 'community-skins',
        'author': 'athattayathu',
        'license': 'GPL-3.0',
        'url': 'https://github.com/athattayathu/ergo-delta-skin',
        'kind': 'release_assets',
    },
    'johncannon-backbone': {
        'name': 'JohnCannon87 Backbone DS Skin',
        'repository': 'JohnCannon87/DeltaControllerSkin',
        'commit': '613db88468be07dbfc659970aebd1c2d92bac871',
        'source': 'community-skins',
        'author': 'JohnCannon87',
        'license': None,
        'url': 'https://github.com/JohnCannon87/DeltaControllerSkin',
        'kind': 'tree',
    },
    'delta-skins-github': {
        'name': 'Delta Skins GitHub Archive',
        'repository': 'delta-skins/delta-skins.github.io',
        'commit': '61dad28f552051bc05f519f968e913bf243d22eb',
        'source': 'community-skins',
        'author': 'delta-skins contributors',
        'license': None,
        'url': 'https://github.com/delta-skins/delta-skins.github.io',
        'kind': 'tree',
    },
}

# Exact console mapping matching LibretroSkin.m `consolesForGameTypeIdentifier:`
# and DolphinSkins.consoleOfGameType (`lib/services/dolphin_skins.dart`).
GAME_BOY = ['gb', 'gbc']
MEGA_DRIVE = ['md', 'mcd', '32x']
PC_ENGINE = ['pce', 'tg16', 'pccd', 'tgcd']
WONDERSWAN = ['ws', 'wsc']
NEOGEO_POCKET = ['ngp', 'ngpc']

GAME_TYPE_CONSOLES = {
    # LibretroSkin.m exact table
    'nds': ['nds'], 'ds': ['nds'],
    'gbc': GAME_BOY, 'gb': GAME_BOY,
    'gba': ['gba'],
    'nes': ['nes'],
    'snes': ['snes'],
    'n64': ['n64'],
    'md': MEGA_DRIVE, 'genesis': MEGA_DRIVE, 'megadrive': MEGA_DRIVE, 'mcd': MEGA_DRIVE, '32x': MEGA_DRIVE,
    'ms': ['sms'], 'sms': ['sms'], 'mastersystem': ['sms'],
    'gg': ['gg'], 'gamegear': ['gg'],
    'sg1000': ['sg1000'],
    'psx': ['psx'], 'ps1': ['psx'],
    'psp': ['psp'],
    '3ds': ['3ds'], 'threeds': ['3ds'],
    'arcade': ['arcade'], 'fbneo': ['arcade'], 'mame': ['arcade'],
    'pce': PC_ENGINE, 'pcengine': PC_ENGINE, 'tg16': PC_ENGINE, 'turbografx16': PC_ENGINE, 'turbografx': PC_ENGINE,
    'pcecd': PC_ENGINE, 'pccd': PC_ENGINE, 'pcenginecd': PC_ENGINE, 'tgcd': PC_ENGINE, 'turbografxcd': PC_ENGINE,
    'ws': WONDERSWAN, 'wsc': WONDERSWAN, 'wonderswan': WONDERSWAN, 'wonderswancolor': WONDERSWAN,
    'ngp': NEOGEO_POCKET, 'ngpc': NEOGEO_POCKET, 'neogeopocket': NEOGEO_POCKET, 'neogeopocketcolor': NEOGEO_POCKET,
    'lynx': ['lynx'], 'atarilynx': ['lynx'],
    'vb': ['vb'], 'virtualboy': ['vb'],
    '2600': ['2600'], 'atari2600': ['2600'],
    '7800': ['7800'], 'atari7800': ['7800'],
    '5200': ['5200'], 'atari5200': ['5200'],
    'cv': ['cv'], 'coleco': ['cv'], 'colecovision': ['cv'],
    'pokemini': ['mini'], 'pokemonmini': ['mini'],
    'gw': ['gw'], 'gameandwatch': ['gw'],
    'megaduck': ['duck'],
    'supervision': ['wsv'], 'wsv': ['wsv'],
    'arduboy': ['ard'],
    'wasm4': ['wasm4'],
    'uzebox': ['uze'],
    'channelf': ['chf'], 'fairchildchannelf': ['chf'],
    'intellivision': ['intv'], 'intv': ['intv'],
    'odyssey2': ['mo2'], 'magnavoxodyssey2': ['mo2'], 'videopac': ['mo2'],
    'pcfx': ['pcfx'],
    # DolphinSkins.consoleOfGameType exact table
    'ngc': ['gc'], 'gc': ['gc'], 'gamecube': ['gc'], 'dol': ['gc'], 'dolphin': ['gc'],
    'wii': ['wii'], 'rvl': ['wii'], 'revolution': ['wii'],
    'ps2': ['ps2'], 'playstation2': ['ps2'], 'sonyplaystation2': ['ps2'], 'armsx2': ['ps2'], 'pcsx2': ['ps2'],
    'switch': ['switch'], 'nintendoswitch': ['switch'], 'nx': ['switch'], 'melonx': ['switch'],
}


def game_type_key(gt: str) -> str:
    last = gt.strip().split('.')[-1].lower()
    return re.sub(r'[^a-z0-9]', '', last)


def consoles_for_game_type(gt: str | None) -> list[str]:
    if not gt:
        return []
    return list(GAME_TYPE_CONSOLES.get(game_type_key(gt), []))


def canonical_name(raw: str) -> str:
    value = unicodedata.normalize('NFKD', raw.strip().lower())
    value = ''.join(ch for ch in value if not unicodedata.combining(ch))
    value = re.sub(r'\s*\(\d+\)\s*$', '', value)
    value = re.sub(r'\s+copy(?:\s+\d+)?\s*$', '', value)
    value = re.sub(r'[_.\-/\\]+', ' ', value)
    value = re.sub(r'[^\w\s]+', ' ', value)
    return re.sub(r'\s+', ' ', value).strip()


def canonical_author(raw: str | None) -> str:
    if not raw:
        return ''
    return re.sub(r'\s+', ' ', raw.strip().lower().lstrip('@'))


def _merge_skin(winner: dict, other: dict) -> dict:
    merged = dict(winner)
    for field in ('thumbnailURL', 'license', 'author', 'origin'):
        if not merged.get(field) and other.get(field):
            merged[field] = other[field]
    return merged


def norm_url(url: str) -> str:
    u = url.strip().replace(' ', '%20').replace('#', '%23')
    p = urllib.parse.urlsplit(u)
    host = p.netloc.lower()
    if host.startswith('www.'):
        host = host[4:]
    segs = [urllib.parse.unquote(s) for s in p.path.split('/') if s]
    if host == 'github.com' and len(segs) > 4 and segs[2] in ('raw', 'blob'):
        host = 'raw.githubusercontent.com'
        segs = [segs[0], segs[1], *segs[3:]]
    q = f'?{p.query}' if host == 'drive.google.com' and p.query else ''
    return f"{host}/{'/'.join(segs)}{q}"


def gh_token() -> str:
    try:
        r = subprocess.run(['gh', 'auth', 'token'], capture_output=True, text=True, timeout=10)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout.strip()
    except Exception:
        pass
    return os.environ.get('GH_TOKEN') or os.environ.get('GITHUB_TOKEN') or ''


TOKEN = gh_token()


def http_get(url: str, *, gh: bool = False, headers_extra: dict | None = None, method: str = 'GET', retries: int = 3):
    headers = {'User-Agent': USER_AGENT}
    if gh:
        headers['Accept'] = 'application/vnd.github+json'
        if TOKEN:
            headers['Authorization'] = f'Bearer {TOKEN}'
    if headers_extra:
        headers.update(headers_extra)
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = b'' if method == 'HEAD' else resp.read()
                return body, dict(resp.headers), resp.status
        except urllib.error.HTTPError as e:
            if e.code in (500, 502, 503, 504) and attempt < retries - 1:
                time.sleep(1.0 * (attempt + 1))
                continue
            raise
        except Exception:
            if attempt < retries - 1:
                time.sleep(1.0)
                continue
            raise


def gh_json(url: str):
    body, _, _ = http_get(url, gh=True)
    return json.loads(body.decode('utf-8', errors='replace'))


def _parse_cd(cd: bytes) -> list[tuple[str, int, int, int, int]]:
    entries = []
    pos = 0
    while pos + 46 <= len(cd) and cd[pos:pos + 4] == b'PK\x01\x02':
        method = struct.unpack_from('<H', cd, pos + 10)[0]
        csize, usize = struct.unpack_from('<II', cd, pos + 20)
        nlen, elen, clen = struct.unpack_from('<HHH', cd, pos + 28)
        off = struct.unpack_from('<I', cd, pos + 42)[0]
        name = cd[pos + 46:pos + 46 + nlen].decode('utf-8', errors='replace')
        entries.append((name, method, csize, usize, off))
        pos += 46 + nlen + elen + clen
    return entries


def _extract_entry_from_bytes(buf: bytes, local_off: int, method: int, csize: int) -> bytes:
    if buf[local_off:local_off + 4] != b'PK\x03\x04':
        raise ValueError('bad local header')
    nlen, elen = struct.unpack_from('<HH', buf, local_off + 26)
    start = local_off + 30 + nlen + elen
    raw = buf[start:start + csize]
    if method == 0:
        return raw
    if method == 8:
        import zlib
        return zlib.decompress(raw, -15)
    raise ValueError(f'unsupported compression method {method}')


def remote_zip_entries(url: str, known_size: int | None = None) -> tuple[int, list[tuple[str, int, int, int, int]], bytes | None]:
    """Read a remote ZIP's central directory using bounded closed HTTP Range requests."""
    total = known_size
    if total is None:
        _, hdrs, _ = http_get(url, method='HEAD')
        cl = hdrs.get('Content-Length') or hdrs.get('content-length')
        if cl and cl.isdigit():
            total = int(cl)
    if total is not None and total > 50 * 1024 * 1024:
        raise ValueError('archive exceeds 50 MiB limit')
    if total is not None and total > 0:
        start = max(0, total - 65536)
        tail, _, status = http_get(url, headers_extra={'Range': f'bytes={start}-{total - 1}'})
        if status == 200:
            with zipfile.ZipFile(io.BytesIO(tail)) as zf:
                ents = [(i.filename, i.compress_type, i.compress_size, i.file_size, i.header_offset) for i in zf.infolist()]
            return len(tail), ents, tail
        idx = tail.rfind(b'PK\x05\x06')
        if idx < 0:
            raise ValueError('not a ZIP archive')
        cd_size, cd_off = struct.unpack_from('<II', tail, idx + 12)
        if cd_off >= start and cd_off + cd_size <= total:
            cd = tail[cd_off - start:cd_off - start + cd_size]
        else:
            cd, _, _ = http_get(url, headers_extra={'Range': f'bytes={cd_off}-{cd_off + cd_size - 1}'})
        return total, _parse_cd(cd), None
    whole, _, _ = http_get(url)
    if len(whole) > 50 * 1024 * 1024:
        raise ValueError('archive exceeds 50 MiB limit')
    with zipfile.ZipFile(io.BytesIO(whole)) as zf:
        ents = [(i.filename, i.compress_type, i.compress_size, i.file_size, i.header_offset) for i in zf.infolist()]
    return len(whole), ents, whole


def fetch_zip_member(url: str, total: int, entry: tuple[str, int, int, int, int], whole: bytes | None) -> bytes:
    _, method, csize, _, off = entry
    if whole is not None:
        return _extract_entry_from_bytes(whole, off, method, csize)
    end = min(total - 1, off + 30 + 1024 + csize - 1)
    chunk, _, _ = http_get(url, headers_extra={'Range': f'bytes={off}-{end}'})
    nlen, elen = struct.unpack_from('<HH', chunk, 26)
    needed = 30 + nlen + elen + csize
    if needed > len(chunk):
        chunk, _, _ = http_get(url, headers_extra={'Range': f'bytes={off}-{off + needed - 1}'})
    return _extract_entry_from_bytes(chunk, 0, method, csize)


def inspect_skin_zip_bytes(data: bytes) -> dict | None:
    with zipfile.ZipFile(io.BytesIO(data)) as zf:
        names = [n for n in zf.namelist() if not n.startswith('__MACOSX/') and not n.endswith('/')]
        info_path = None
        if 'info.json' in names:
            info_path = 'info.json'
        else:
            tops = {n.split('/')[0] for n in names}
            if len(tops) == 1:
                cand = f'{next(iter(tops))}/info.json'
                if cand in names:
                    info_path = cand
        if not info_path:
            # Single nested skin?
            nested = [n for n in names if n.lower().endswith(('.deltaskin', '.manicskin'))]
            if len(nested) == 1:
                return inspect_skin_zip_bytes(zf.read(nested[0]))
            return None
        info = json.loads(zf.read(info_path).decode('utf-8-sig', errors='replace'))
        prefix = info_path[:-len('info.json')]
        rel_files = {n[len(prefix):] for n in names if n.startswith(prefix) and n != info_path}
        return validate_info_json(info, rel_files)


def inspect_remote_skin(url: str, known_size: int | None = None, archive_entry: str | None = None) -> dict | None:
    total, entries, whole = remote_zip_entries(url, known_size=known_size)
    clean = [e for e in entries if not e[0].startswith('__MACOSX/') and not e[0].endswith('/')]
    if archive_entry is not None:
        match = next((e for e in clean if e[0] == archive_entry), None)
        if not match:
            return None
        inner = fetch_zip_member(url, total, match, whole)
        return inspect_skin_zip_bytes(inner)
    info_ent = next((e for e in clean if e[0] == 'info.json'), None)
    if info_ent is None:
        tops = {e[0].split('/')[0] for e in clean}
        if len(tops) == 1:
            cand = f'{next(iter(tops))}/info.json'
            info_ent = next((e for e in clean if e[0] == cand), None)
    if info_ent is None:
        nested = [e for e in clean if e[0].lower().endswith(('.deltaskin', '.manicskin'))]
        if len(nested) == 1:
            inner = fetch_zip_member(url, total, nested[0], whole)
            return inspect_skin_zip_bytes(inner)
        return None
    if info_ent[3] > 1024 * 1024:
        return None
    raw_info = fetch_zip_member(url, total, info_ent, whole)
    info = json.loads(raw_info.decode('utf-8-sig', errors='replace'))
    prefix = info_ent[0][:-len('info.json')]
    rel_files = {e[0][len(prefix):] for e in clean if e[0].startswith(prefix) and e[0] != info_ent[0]}
    return validate_info_json(info, rel_files)


def _dolphin_check(console: str, layout: dict, rel_files: set[str]) -> bool:
    """Mirror DolphinSkins.inspect essentials check so unplayable Dolphin/ARMSX2/MeloNX skins are never indexed."""
    assets = layout.get('assets')
    if not isinstance(assets, dict):
        return False
    art = next((assets.get(k) for k in ('resizable', 'large', 'medium', 'small') if isinstance(assets.get(k), str) and assets.get(k).strip()), None)
    if not art or art not in rel_files:
        return False
    provided = set()
    for item in layout.get('items') or []:
        if not isinstance(item, dict):
            continue
        raw_inp = item.get('inputs')
        names = raw_inp if isinstance(raw_inp, list) else list(raw_inp.values()) if isinstance(raw_inp, dict) else []
        for raw in names:
            if not isinstance(raw, str):
                continue
            k = re.sub(r'[^a-z0-9]', '', raw.lower())
            if any(k == f'{p}{d}' for p in ('leftthumbstick', 'analogstick', 'leftstick', 'leftanalog', 'analog', 'thumbstick') for d in ('up', 'down', 'left', 'right')):
                for d in ('Up', 'Down', 'Left', 'Right'):
                    if k.endswith(d.lower()):
                        provided.add('stick' + d)
            elif k in ('up', 'down', 'left', 'right', 'dpadup', 'dpaddown', 'dpadleft', 'dpadright'):
                provided.add(k.removeprefix('dpad'))
            elif console == 'gc':
                if k in ('a', 'b', 'x', 'y', 'z', 'start'):
                    provided.add(k)
                elif k in ('run', 'plus'):
                    provided.add('start')
            elif console == 'wii':
                if k in ('a', 'b'):
                    provided.add(k)
            elif console == 'ps2':
                if k in ('cross', 'circle', 'square', 'triangle', 'start'):
                    provided.add(k)
            elif console == 'switch':
                if k in ('a', 'b', 'plus'):
                    provided.add(k)
                elif k == 'start':
                    provided.add('plus')
    if console == 'gc':
        return {'stickUp', 'stickDown', 'stickLeft', 'stickRight', 'a', 'b', 'start'}.issubset(provided)
    if console == 'wii':
        has_dir = {'up', 'down', 'left', 'right'}.issubset(provided) or {'stickUp', 'stickDown', 'stickLeft', 'stickRight'}.issubset(provided)
        return has_dir and {'a', 'b'}.issubset(provided)
    if console == 'ps2':
        return {'up', 'down', 'left', 'right', 'cross', 'circle', 'start'}.issubset(provided)
    if console == 'switch':
        return {'stickUp', 'stickDown', 'stickLeft', 'stickRight', 'a', 'b', 'plus'}.issubset(provided)
    return False


def validate_info_json(info: object, rel_files: set[str]) -> dict | None:
    if not isinstance(info, dict):
        return None
    name = (info.get('name') or '').strip() if isinstance(info.get('name'), str) else ''
    identifier = (info.get('identifier') or '').strip() if isinstance(info.get('identifier'), str) else ''
    gt = (info.get('gameTypeIdentifier') or '').strip() if isinstance(info.get('gameTypeIdentifier'), str) else ''
    reps = info.get('representations')
    if not name or not identifier or not gt or not isinstance(reps, dict):
        return None
    consoles = consoles_for_game_type(gt)
    if not consoles:
        return None
    # Verify at least one iPhone or iPad layout exists with touch items.
    usable_layouts = []
    for dev in ('iphone', 'ipad'):
        dmap = reps.get(dev)
        if not isinstance(dmap, dict):
            continue
        for disp in ('edgeToEdge', 'standard'):
            omap = dmap.get(disp)
            if not isinstance(omap, dict) and disp == 'standard' and ('portrait' in dmap or 'landscape' in dmap):
                omap = dmap
            if not isinstance(omap, dict):
                continue
            for ori in ('portrait', 'landscape'):
                lay = omap.get(ori)
                if isinstance(lay, dict) and isinstance(lay.get('mappingSize'), dict) and isinstance(lay.get('items'), list) and len(lay['items']) > 0:
                    usable_layouts.append(lay)
    if not usable_layouts:
        return None
    if consoles[0] in ('gc', 'wii', 'ps2', 'switch'):
        if not any(_dolphin_check(consoles[0], lay, rel_files) for lay in usable_layouts):
            return None
    author = (info.get('author') or '').strip() if isinstance(info.get('author'), str) else ''
    return {
        'name': name,
        'identifier': identifier,
        'gameTypeIdentifier': gt,
        'consoles': consoles,
        'author': author or None,
    }


def load_existing_dedup(provenance_cache: Path | None) -> tuple[set[str], set[tuple[str, str, tuple[str, ...]]]]:
    urls: set[str] = set()
    identities: set[tuple[str, str, tuple[str, ...]]] = set()
    if provenance_cache and provenance_cache.exists():
        prov = json.loads(provenance_cache.read_text(encoding='utf-8'))
    else:
        body, _, _ = http_get('https://raw.githubusercontent.com/Provenance-Emu/skins/main/catalog.json')
        prov = json.loads(body.decode('utf-8', errors='replace'))
    for skin in prov.get('skins', []):
        dl = (skin.get('downloadURL') or '').strip()
        if dl:
            urls.add(norm_url(dl))
        nm = (skin.get('name') or '').strip().lower()
        au = (skin.get('author') or '').strip().lower()
        # Map Provenance systems to RewindBox consoles
        cons = sorted({c for s in (skin.get('systems') or []) for c in consoles_for_game_type(s)}
                      | set(consoles_for_game_type(skin.get('gameTypeIdentifier'))))
        if nm and cons:
            identities.add((nm, au, tuple(cons)))

    # Live delta-skins.github.io cards
    for page in ('gba', 'gbc', 'nds', 'n64', 'nes', 'snes', 'unofficial'):
        try:
            body, _, _ = http_get(f'https://raw.githubusercontent.com/delta-skins/delta-skins.github.io/master/{page}.html')
            html = body.decode('utf-8', errors='replace')
            for m in re.finditer(r'data-download\s*=\s*(?:"([^"]*)"|\'([^\']*)\')', html, re.I):
                dl = html_lib.unescape((m.group(1) or m.group(2) or '').strip())
                if dl:
                    urls.add(norm_url(dl))
        except Exception as e:
            print(f'  warn: delta-skins/{page} skipped: {e}', file=sys.stderr)
    return urls, identities


def make_id(url: str, archive_entry: str | None = None) -> str:
    key = f'{url}#{archive_entry}' if archive_entry else url
    return 'cs-' + hashlib.sha256(key.encode('utf-8')).hexdigest()[:16]


def scan_tree_repo(repo_id: str, spec: dict, existing_urls: set[str]) -> list[dict]:
    repo = spec['repository']
    commit = spec['commit']
    tree = gh_json(f'https://api.github.com/repos/{repo}/git/trees/{commit}?recursive=1')
    blobs = [i for i in tree.get('tree', []) if i.get('type') == 'blob' and i['path'].lower().endswith(('.deltaskin', '.manicskin'))]
    # Also check default branch name for deduplication against Provenance URLs using /main/ or /HEAD/
    meta = gh_json(f'https://api.github.com/repos/{repo}')
    branch = meta.get('default_branch', 'main')

    def inspect_blob(blob: dict) -> dict | None:
        rel = blob['path']
        quoted = '/'.join(urllib.parse.quote(seg) for seg in rel.split('/'))
        dl = f'https://raw.githubusercontent.com/{repo}/{commit}/{quoted}'
        for ref in (commit, branch, 'HEAD'):
            if norm_url(f'https://raw.githubusercontent.com/{repo}/{ref}/{rel}') in existing_urls:
                return None
        try:
            res = inspect_remote_skin(dl, known_size=blob.get('size'))
        except Exception:
            return None
        if not res:
            return None
        file_stem = Path(rel).stem.replace('_', ' ').strip()
        name = res['name']
        # Disambiguate generic info.json names if multiple files share it (e.g. bward or SV colorways).
        if repo_id in ('bward-manic-nds-3ds', 'sv-deltaskins', 'whoisryosuke-onyx', 'mtcbx-deltaskin'):
            if file_stem.lower() != name.lower() and file_stem:
                name = file_stem
        entry = {
            'id': make_id(dl),
            'name': name,
            'author': res['author'] or spec['author'],
            'systems': res['consoles'],
            'gameTypeIdentifier': res['gameTypeIdentifier'],
            'downloadURL': dl,
            'source': spec['source'],
            'origin': repo,
            '_identifier': res['identifier'],
        }
        if spec.get('license'):
            entry['license'] = spec['license']
        return entry

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        for item in ex.map(inspect_blob, blobs):
            if item:
                results.append(item)
    return results


def scan_release_zips_repo(repo_id: str, spec: dict, existing_urls: set[str]) -> list[dict]:
    repo = spec['repository']
    wanted_tags = set(spec['release_tags'])
    releases = gh_json(f'https://api.github.com/repos/{repo}/releases?per_page=100')
    results = []
    for rel in releases:
        tag = rel['tag_name']
        if tag not in wanted_tags:
            continue
        assets = [a for a in rel.get('assets', []) if a['name'].lower().endswith('.zip') and a.get('size', 0) <= 50 * 1024 * 1024]
        if not assets:
            continue

        # Validate one representative .manicskin in this release tag (smallest zip first) to confirm
        # gameTypeIdentifier and compatibility (e.g. rejects incompatible layouts automatically).
        sample_assets = sorted(assets, key=lambda a: a.get('size', 0))
        validated_gt = None
        validated_consoles = None
        for sa in sample_assets[:2]:
            try:
                total, ents, whole = remote_zip_entries(sa['browser_download_url'], known_size=sa['size'])
                skins = [e for e in ents if not e[0].startswith('__MACOSX/') and e[0].lower().endswith(('.manicskin', '.deltaskin'))]
                if not skins:
                    continue
                inner = fetch_zip_member(sa['browser_download_url'], total, skins[0], whole)
                check = inspect_skin_zip_bytes(inner)
                if check:
                    validated_gt = check['gameTypeIdentifier']
                    validated_consoles = check['consoles']
                    break
            except Exception:
                continue
        if not validated_gt or not validated_consoles:
            print(f'  skip release {repo}@{tag}: failed compatibility validation', file=sys.stderr)
            continue

        def list_pack(asset: dict) -> list[dict]:
            dl = asset['browser_download_url']
            if norm_url(dl) in existing_urls:
                return []
            try:
                _, ents, _ = remote_zip_entries(dl, known_size=asset['size'])
            except Exception:
                return []
            out = []
            for e in ents:
                member = e[0]
                if member.startswith('__MACOSX/') or not member.lower().endswith(('.manicskin', '.deltaskin')):
                    continue
                skin_name = Path(member).stem.strip()
                entry = {
                    'id': make_id(dl, member),
                    'name': skin_name,
                    'author': spec['author'],
                    'systems': validated_consoles,
                    'gameTypeIdentifier': validated_gt,
                    'downloadURL': dl,
                    'archiveEntry': member,
                    'source': spec['source'],
                    'origin': f'{repo} ({tag})',
                }
                if spec.get('license'):
                    entry['license'] = spec['license']
                out.append(entry)
            return out

        with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
            for chunk in ex.map(list_pack, assets):
                results.extend(chunk)
    return results


def scan_release_assets_repo(repo_id: str, spec: dict, existing_urls: set[str]) -> list[dict]:
    repo = spec['repository']
    releases = gh_json(f'https://api.github.com/repos/{repo}/releases?per_page=100')
    assets: list[tuple[str, dict]] = []
    for rel in releases:
        tag = rel.get('tag_name', '')
        for asset in rel.get('assets', []):
            name = asset.get('name', '')
            if not name.lower().endswith(('.deltaskin', '.manicskin')) or asset.get('size', 0) > 50 * 1024 * 1024:
                continue
            dl = asset.get('browser_download_url', '')
            if not dl or norm_url(dl) in existing_urls:
                continue
            assets.append((tag, asset))

    def inspect_asset(pair: tuple[str, dict]) -> dict | None:
        tag, asset = pair
        dl = asset['browser_download_url']
        try:
            res = inspect_remote_skin(dl, known_size=asset.get('size'))
        except Exception:
            return None
        if not res:
            return None
        file_stem = Path(asset['name']).stem.replace('_', ' ').strip()
        name = res['name']
        if len(assets) > 1 and file_stem and file_stem.lower() != name.lower():
            name = file_stem
        entry = {
            'id': make_id(dl),
            'name': name,
            'author': res['author'] or spec['author'],
            'systems': res['consoles'],
            'gameTypeIdentifier': res['gameTypeIdentifier'],
            'downloadURL': dl,
            'source': spec['source'],
            'origin': f'{repo} ({tag})' if tag else repo,
            '_identifier': res['identifier'],
        }
        if spec.get('license'):
            entry['license'] = spec['license']
        return entry

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=10) as ex:
        for item in ex.map(inspect_asset, assets):
            if item:
                results.append(item)
    return results


def scan_skins4delta(existing_urls: set[str]) -> list[dict]:
    pages = ('gba', 'gbc', 'ds', 'nes', 'snes', 'n64', 'sega', 'other')
    cards: list[tuple[str, str | None, str | None]] = []
    seen_dl = set()
    for page in pages:
        try:
            body, _, _ = http_get(f'https://skins4delta.com/pages/{page}')
            html = body.decode('utf-8', errors='replace')
        except Exception as e:
            print(f'  warn: skins4delta/{page} skipped: {e}', file=sys.stderr)
            continue
        # Parse each card anchor referencing a .deltaskin / .manicskin
        for m in re.finditer(r'<div[^>]*class=["\'][^"\']*card[^"\']*["\'][^>]*>(.*?)</div>\s*</div>', html, re.S | re.I):
            block = m.group(1)
            dl_m = re.search(r'href=["\']([^"\']+\.(?:deltaskin|manicskin))["\']', block, re.I)
            if not dl_m:
                continue
            dl = urllib.parse.urljoin('https://skins4delta.com/', html_lib.unescape(dl_m.group(1).strip()))
            if dl in seen_dl or norm_url(dl) in existing_urls:
                continue
            seen_dl.add(dl)
            img_m = re.search(r'<img[^>]*src=["\']([^"\']+)["\']', block, re.I)
            thumb = urllib.parse.urljoin('https://skins4delta.com/', html_lib.unescape(img_m.group(1).strip())) if img_m else None
            creator_m = re.search(r'(?:Creator[:\s]*|<div[^>]*class=["\']creator["\'][^>]*>)\s*([^<]+)', block, re.I)
            author = html_lib.unescape(creator_m.group(1)).strip() if creator_m else None
            if author and author.lower() in ('', 'unknown', 'n/a'):
                author = None
            cards.append((dl, thumb, author))
        # Catch any links whose card structure differs (e.g. `sega` / `other` where `<a ... class="card">`).
        for m in re.finditer(r'<a[^>]*href=["\']([^"\']+\.(?:deltaskin|manicskin))["\'][^>]*>(.*?)</a>', html, re.S | re.I):
            dl = urllib.parse.urljoin('https://skins4delta.com/', html_lib.unescape(m.group(1).strip()))
            if dl in seen_dl or norm_url(dl) in existing_urls:
                continue
            seen_dl.add(dl)
            inner = m.group(2)
            img_m = re.search(r'<img[^>]*src=["\']([^"\']+)["\']', inner, re.I)
            thumb = urllib.parse.urljoin('https://skins4delta.com/', html_lib.unescape(img_m.group(1).strip())) if img_m else None
            creator_m = re.search(r'(?:Creator[:\s]*|<div[^>]*class=["\']creator["\'][^>]*>)\s*([^<]+)', inner, re.I)
            author = html_lib.unescape(creator_m.group(1)).strip() if creator_m else None
            cards.append((dl, thumb, author))

    def inspect_card(card: tuple[str, str | None, str | None]) -> dict | None:
        dl, thumb, author = card
        try:
            res = inspect_remote_skin(dl)
        except Exception:
            return None
        if not res:
            return None
        entry = {
            'id': make_id(dl),
            'name': res['name'],
            'author': res['author'] or author,
            'systems': res['consoles'],
            'gameTypeIdentifier': res['gameTypeIdentifier'],
            'downloadURL': dl,
            'source': 'skins4delta',
            'origin': 'skins4delta.com',
        }
        if thumb and thumb.startswith('https://'):
            entry['thumbnailURL'] = thumb
        return entry

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
        for item in ex.map(inspect_card, cards):
            if item:
                results.append(item)
    return results


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--output', type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument('--provenance-cache', type=Path, default=None)
    args = parser.parse_args()

    print('Loading live Provenance + Delta Skins deduplication sets...')
    existing_urls, existing_identities = load_existing_dedup(args.provenance_cache)
    print(f'  existing URLs={len(existing_urls)}, identities={len(existing_identities)}')

    raw_entries: list[dict] = []
    sources_meta: list[dict] = []

    for repo_id, spec in PINNED_REPOS.items():
        if spec['kind'] == 'tree':
            found = scan_tree_repo(repo_id, spec, existing_urls)
        elif spec['kind'] == 'release_assets':
            found = scan_release_assets_repo(repo_id, spec, existing_urls)
        else:
            found = scan_release_zips_repo(repo_id, spec, existing_urls)
        print(f'  [{repo_id:<26}] {len(found):4d} verified entries ({spec["repository"]})')
        raw_entries.extend(found)
        sources_meta.append({
            'id': repo_id,
            'name': spec['name'],
            'repository': spec['repository'],
            'commit': spec['commit'],
            'source': spec['source'],
            'author': spec['author'],
            'license': spec.get('license'),
            'url': spec['url'],
            'count': len(found),
        })

    s4d = scan_skins4delta(existing_urls)
    print(f'  [{"skins4delta":<26}] {len(s4d):4d} verified entries (skins4delta.com)')
    raw_entries.extend(s4d)
    sources_meta.append({
        'id': 'skins4delta',
        'name': 'Skins4Delta',
        'source': 'skins4delta',
        'url': 'https://skins4delta.com',
        'license': None,
        'count': len(s4d),
    })

    # Strict final deduplication against Provenance, Delta Skins, and self.
    # Uses URL key, canonical (name, author, systems) key, and non-generic identifier.
    seen_keys: set[str] = set()
    existing_canon_identities = {
        (canonical_name(nm), canonical_author(au), cons)
        for nm, au, cons in existing_identities
    }
    by_ident: dict[tuple[str, str, tuple[str, ...]], int] = {}
    by_skin_id: dict[tuple[str, tuple[str, ...]], int] = {}
    generic_ids = {'default', 'standard', 'skin', 'template', 'custom', 'test'}
    deduped: list[dict] = []
    for entry in raw_entries:
        key = norm_url(entry['downloadURL']) + (f"#{entry['archiveEntry']}" if entry.get('archiveEntry') else '')
        if key in seen_keys:
            continue
        cons_key = tuple(sorted(entry['systems']))
        cname = canonical_name(entry['name'])
        cauthor = canonical_author(entry.get('author'))
        ident = (cname, cauthor, cons_key)
        if ident in existing_canon_identities:
            continue
        if ident in by_ident:
            idx = by_ident[ident]
            deduped[idx] = _merge_skin(deduped[idx], entry)
            continue
        raw_ident = (entry.get('_identifier') or '').strip().lower()
        if raw_ident and len(raw_ident) > 10 and '.' in raw_ident and raw_ident.split('.')[-1] not in generic_ids:
            id_key = (raw_ident, cons_key)
            if id_key in by_skin_id:
                idx = by_skin_id[id_key]
                deduped[idx] = _merge_skin(deduped[idx], entry)
                continue
            by_skin_id[id_key] = len(deduped)
        seen_keys.add(key)
        by_ident[ident] = len(deduped)
        deduped.append({k: v for k, v in entry.items() if k != '_identifier'})

    deduped.sort(key=lambda e: (e['source'], e['systems'][0], e['name'].lower(), e['id']))

    # Update exact post-dedup counts per source.
    by_origin = Counter(e.get('origin', '') for e in deduped)
    by_console = Counter(c for e in deduped for c in e['systems'])
    by_source = Counter(e['source'] for e in deduped)

    payload = {
        'version': 1,
        'generatedAt': dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'totalSkins': len(deduped),
        'sources': sources_meta,
        'skins': deduped,
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(payload, ensure_ascii=False, separators=(',', ':')) + '\n', encoding='utf-8', newline='\n')
    size_kb = args.output.stat().st_size / 1024
    print(f'\nWrote {args.output}: {len(deduped)} verified unique skins ({size_kb:.1f} KiB)')
    print('By source:', dict(by_source))
    print('By console:', dict(by_console.most_common()))
    return 0


if __name__ == '__main__':
    sys.exit(main())
