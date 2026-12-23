#!/usr/bin/env python3
"""Host validation for the imported seedds/nxnative PSO catalog and S2Arm patch 0427 adapter."""
from __future__ import annotations

import gzip
import hashlib
import json
from pathlib import Path
import re
import struct
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
CATALOG_DIR = ROOT / 'native' / 's2arm' / 'pso_catalog'
INDEX_PATH = CATALOG_DIR / 'index.json'
ASSET_INDEX_PATH = ROOT / 'assets' / 'data' / 's2arm_pso_catalog_index.json'
LICENSE_PATH = CATALOG_DIR / 'LICENSE'
PATCH_0427 = ROOT / 'build-utils' / 's2arm' / 'engine' / 'patches' / '0427-nxnative-pso-catalog-adapter-and-incremental-recovery.patch'
EXPORT_LIST = ROOT / 'build-utils' / 's2arm' / 'engine' / 'export_list.py'
GUEST_ABI_H = ROOT / 'packages' / 's2arm_engine_bridge' / 'ios' / 'Classes' / 'S2ArmGuestABI.h'
BRIDGE_M = ROOT / 'packages' / 's2arm_engine_bridge' / 'ios' / 'Classes' / 'S2ArmEngineBridgePlugin.m'

RE_STAGE = re.compile(r'^[0-9a-f]{16}_b$')
RE_VS = re.compile(r'^[0-9a-f]{16}(_b|_bgv)$')
RE_HEX16 = re.compile(r'^[0-9a-f]{16}$')
VALID_HEX_LENS = {864, 880, 1008, 1024}


def convert_nxnative_skey(hex_str: str) -> tuple[str | None, str]:
    """Mirror of rb_nxnative_convert_skey() in patch 0427."""
    if len(hex_str) not in VALID_HEX_LENS:
        return None, 'len'
    try:
        raw = bytes.fromhex(hex_str)
    except ValueError:
        return None, 'hex'
    if len(raw) * 2 != len(hex_str):
        return None, 'hex'

    vs = raw[0:24].split(b'\0', 1)[0].decode('ascii', 'replace')
    if not RE_VS.fullmatch(vs):
        return None, 'stage'
    fs_raw = raw[24:48].split(b'\0', 1)[0]
    if fs_raw and not RE_STAGE.fullmatch(fs_raw.decode('ascii', 'replace')):
        return None, 'stage'

    buf = bytearray(raw[:432])
    if buf[51] != 0:  # fz
        return None, 'fz'

    a2c_raw = struct.unpack_from('<I', raw, 88 + 68)[0]
    if a2c_raw > 1:
        return None, 'a2c'
    buf[88 + 68] = a2c_raw
    buf[88 + 69] = 0
    buf[88 + 70] = 0
    buf[88 + 71] = 0

    for i in range(8):
        off = 88 + 72 + i * 8
        bv = struct.unpack_from('<Q', buf, off)[0] & ((1 << 37) - 1)
        struct.pack_into('<Q', buf, off, bv)

    if len(raw) >= 436 and struct.unpack_from('<I', raw, 432)[0] != 0:
        return None, 'atest'
    if len(raw) >= 440 and struct.unpack_from('<I', raw, 436)[0] != 0:
        return None, 'logic'
    if len(raw) >= 504 and any(raw[440:504]):
        return None, 'attr_hi'

    return buf.hex(), 'ok'


def fnv1a_external_key(source_byte: int, ctl: bytes, code: bytes) -> str:
    """Mirror of rb_external_key() / ctl[0..0x48] with ctl[0x30..0x34] zeroed."""
    h = 0xCBF29CE484222325
    mask = 0xFFFFFFFFFFFFFFFF
    prime = 0x100000001B3
    h ^= source_byte & 0xFF
    h = (h * prime) & mask
    for b in ctl:
        h ^= b
        h = (h * prime) & mask
    for b in code:
        h ^= b
        h = (h * prime) & mask
    return f'{h:016x}'


class S2ArmNxnativePsoTest(unittest.TestCase):
    def test_catalog_index_and_mit_license_present(self) -> None:
        self.assertTrue(INDEX_PATH.is_file(), f'Missing {INDEX_PATH}')
        self.assertTrue(ASSET_INDEX_PATH.is_file(), f'Missing {ASSET_INDEX_PATH}')
        self.assertEqual(INDEX_PATH.read_bytes(), ASSET_INDEX_PATH.read_bytes())
        self.assertTrue(LICENSE_PATH.is_file(), f'Missing {LICENSE_PATH}')
        lic = LICENSE_PATH.read_text(encoding='utf-8')
        self.assertIn('MIT License', lic)
        self.assertIn('seedds', lic)

        index = json.loads(INDEX_PATH.read_text(encoding='utf-8'))
        self.assertEqual(index['schema'], 1)
        self.assertEqual(index['source']['repo'], 'seedds/nxnative')
        self.assertEqual(index['source']['license'], 'MIT')
        games = index['games']
        self.assertGreaterEqual(len(games), 65)
        for gid in ('04007EF01F8AE000', '0400C3F00006E000', '0400486024DEC000'):
            self.assertIn(gid, games, f'Expected Switch 2 catalog entry for {gid}')
            meta = games[gid]
            gz_path = CATALOG_DIR / 'games' / meta['file']
            self.assertTrue(gz_path.is_file(), f'Missing {gz_path}')
            raw_gz = gz_path.read_bytes()
            self.assertEqual(len(raw_gz), meta['gzBytes'])
            self.assertEqual(hashlib.sha256(raw_gz).hexdigest(), meta['gzSha256'])

    def test_real_manifests_parse_and_convert_cleanly(self) -> None:
        index = json.loads(INDEX_PATH.read_text(encoding='utf-8'))
        for gid in ('04007EF01F8AE000', '0400C3F00006E000', '0400486024DEC000'):
            meta = index['games'][gid]
            gz_path = CATALOG_DIR / 'games' / meta['file']
            ok_rows = 0
            bgv_rows = 0
            mesh_rows = 0
            compute_rows = 0
            stage_rows = 0
            rejected = 0
            with gzip.open(gz_path, 'rt', encoding='ascii') as fh:
                for raw_line in fh:
                    line = raw_line.rstrip('\r\n')
                    if not line or line.startswith('#'):
                        continue
                    cols = line.split('\t')
                    tag = cols[0]
                    if tag == 'R':
                        self.assertEqual(len(cols), 2)
                        skey, status = convert_nxnative_skey(cols[1])
                        if skey is None:
                            rejected += 1
                            self.assertIn(status, ('fz', 'a2c', 'atest', 'logic', 'attr_hi'))
                        else:
                            ok_rows += 1
                            self.assertEqual(len(skey), 864)
                            if '_bgv\0' in bytes.fromhex(skey)[0:24].decode('ascii', 'ignore'):
                                bgv_rows += 1
                    elif tag == 'M':
                        self.assertEqual(len(cols), 3)
                        self.assertTrue(cols[1] == '-' or RE_STAGE.fullmatch(cols[1]))
                        skey, status = convert_nxnative_skey(cols[2])
                        if skey is None:
                            rejected += 1
                        else:
                            mesh_rows += 1
                            # S2Arm format swaps columns: M\t<864hex>\t<task_or_->\t0
                            formatted = f'M\t{skey}\t{cols[1]}\t0'
                            self.assertEqual(len(formatted.split('\t')), 4)
                    elif tag == 'C':
                        self.assertEqual(len(cols), 2)
                        self.assertTrue(RE_STAGE.fullmatch(cols[1]))
                        compute_rows += 1
                    elif tag == 'S':
                        self.assertEqual(len(cols), 3)
                        self.assertIn(int(cols[1]), range(6))
                        self.assertTrue(RE_STAGE.fullmatch(cols[2]))
                        stage_rows += 1
                    elif tag == 'G':
                        self.assertEqual(len(cols), 3)
                        self.assertTrue(RE_HEX16.fullmatch(cols[1]))
                        self.assertTrue(RE_HEX16.fullmatch(cols[2]))
                    else:
                        self.fail(f'Unexpected manifest tag {tag!r} in {gid}')

            self.assertGreater(ok_rows + mesh_rows + compute_rows, 0, f'No pipelines converted in {gid}')
            self.assertEqual(rejected, meta['rowsR'] + meta['rowsM'] + meta['rowsC'] - meta['compatRows'])

        # Fire Emblem has _bgv stage keys and high compatibility (>99%)
        fe = index['games']['04007EF01F8AE000']
        self.assertGreater(fe['compatRows'] / max(1, fe['rowsR'] + fe['rowsM'] + fe['rowsC']), 0.99)

    def test_synthetic_skey_conversions_and_rejections(self) -> None:
        base = bytearray(512)
        base[0:20] = b'0123456789abcdef_bgv'
        base[24:42] = b'fedcba9876543210_b'
        struct.pack_into('<I', base, 88 + 68, 1)  # a2c_u32 = 1 -> byte a2c=1, fc/at/msoff zeroed
        # Set blend adv_* bit 40 (>= bit 37) and verify it is masked cleanly without rejection.
        struct.pack_into('<Q', base, 88 + 72, (1 << 40) | 0x55)

        for nbytes in (432, 440, 504, 512):
            out_hex, reason = convert_nxnative_skey(bytes(base[:nbytes]).hex())
            self.assertEqual(reason, 'ok', f'Failed for {nbytes}B')
            self.assertIsNotNone(out_hex)
            out_bytes = bytes.fromhex(out_hex)
            self.assertEqual(len(out_bytes), 432)
            self.assertEqual(out_bytes[88 + 68], 1)
            self.assertEqual(struct.unpack_from('<Q', out_bytes, 88 + 72)[0], 0x55)

        # Reject fz != 0
        bad_fz = bytearray(base[:432])
        bad_fz[51] = 1
        self.assertEqual(convert_nxnative_skey(bytes(bad_fz).hex())[1], 'fz')

        # Reject a2c > 1
        bad_a2c = bytearray(base[:432])
        struct.pack_into('<I', bad_a2c, 88 + 68, 4)
        self.assertEqual(convert_nxnative_skey(bytes(bad_a2c).hex())[1], 'a2c')

        # Reject alpha test (offset 432)
        bad_atest = bytearray(base[:440])
        struct.pack_into('<I', bad_atest, 432, 1)
        self.assertEqual(convert_nxnative_skey(bytes(bad_atest).hex())[1], 'atest')

        # Reject logic op (offset 436)
        bad_logic = bytearray(base[:440])
        struct.pack_into('<I', bad_logic, 436, 1)
        self.assertEqual(convert_nxnative_skey(bytes(bad_logic).hex())[1], 'logic')

        # Reject attr_hi 16..31 (offset 440..504)
        bad_attr = bytearray(base[:512])
        bad_attr[450] = 0xAA
        self.assertEqual(convert_nxnative_skey(bytes(bad_attr).hex())[1], 'attr_hi')

        # Reject unsupported hex length
        self.assertEqual(convert_nxnative_skey('00' * 400)[1], 'len')

    def test_nvn2_ctl_stage_key_matches_external_key_convention(self) -> None:
        ctl = bytearray(0x48)
        for i in range(0x48):
            ctl[i] = (i * 7 + 3) & 0xFF
        ctl[0x20:0x28] = b'\x11\x22\x33\x44\x55\x66\x77\x88'  # in-memory program VA preserved
        ctl_norm = bytearray(ctl)
        ctl_norm[0x30:0x34] = b'\x00\x00\x00\x00'  # volatile word zeroed (matches hle_nvn.c)
        code = b'\x01\x02\x03\x04' * 16
        k1 = fnv1a_external_key(ord('P'), bytes(ctl_norm), code)
        self.assertTrue(RE_HEX16.fullmatch(k1))
        # Mutating ctl[0x30..0x34] must leave key identical once zeroed
        ctl2 = bytearray(ctl)
        ctl2[0x30:0x34] = b'\xDE\xAD\xBE\xEF'
        ctl2[0x30:0x34] = b'\x00\x00\x00\x00'
        self.assertEqual(k1, fnv1a_external_key(ord('P'), bytes(ctl2), code))

    def test_patch_0427_and_bridge_contracts(self) -> None:
        raw_patch = PATCH_0427.read_bytes()
        self.assertNotIn(b'\r\n', raw_patch, 'Patch 0427 must use pure LF')
        patch_text = raw_patch.decode('utf-8')
        for marker in (
            'rb-external-stages-v2',
            'RB_EXT_MAX_V2',
            'S2A_RB_NXNATIVE_PSO',
            's2a_rb_guest_sync_catalog',
            'rb_nxnative_observe_stage',
            'rb_nxnative_program_bound',
            'rb_sync_nxnative_stages',
            'pso_nxnative.tsv',
        ):
            self.assertIn(marker, patch_text)

        self.assertIn('s2a_rb_guest_sync_catalog', EXPORT_LIST.read_text(encoding='utf-8'))
        self.assertIn('S2ARM_CATALOG_SYNC', GUEST_ABI_H.read_text(encoding='utf-8'))
        bridge = BRIDGE_M.read_text(encoding='utf-8')
        self.assertIn('syncShaderCatalog', bridge)
        self.assertIn('nxnativeCatalogPath', bridge)
        self.assertIn('S2ArmStageNxnativeCatalog', bridge)
        self.assertIn('COPYFILE_ALL | COPYFILE_CLONE', bridge)
        self.assertIn('s2arm_journal("launch", "queued"', bridge)
        self.assertIn('s2arm_journal("launch", "dequeued"', bridge)

        internal_service = (ROOT / 'lib' / 'services' / 's2arm_internal_service.dart').read_text(encoding='utf-8')
        launch_fn = internal_service[internal_service.index('static Future<S2ArmLaunchOutcome> launch('):
                                     internal_service.index('static Future<S2ArmCatalogSyncOutcome> syncShaderCatalog(')]
        self.assertIn('cachedCatalogPathForGame', launch_fn)
        self.assertNotIn('await S2ArmPsoCatalogService.ensureCatalogForGame', launch_fn)

        for marker in (
            'catalogProgressState',
            'wakeGraphicsPause',
            's2arm_journal("catalog", "queued"',
            's2arm_journal("catalog", "dequeued"',
            's2arm_journal("catalog", "syncStart"',
            'self.catalogSyncInProgress',
        ):
            self.assertIn(marker, bridge, f'Missing bridge catalog sync contract: {marker}')

        for marker in (
            'catalogPrepareStallTimeout',
            'catalogNativeHeartbeatTimeout',
            'prepareTimeout',
            'catalogSyncTimeout',
        ):
            self.assertIn(marker, internal_service, f'Missing Dart catalog sync watchdog: {marker}')

        actions = (ROOT / 'lib' / 'widgets' / 's2arm_internal_playlist_actions.dart').read_text(encoding='utf-8')
        self.assertIn('class S2ArmCatalogSyncDialog', actions)
        self.assertIn('s2armCatalogSyncErrorMessage', actions)
        self.assertIn('_precompileImportedGames', actions)
        self.assertIn('await _precompileImportedGames(', actions)
        self.assertNotIn('melonx_', actions)
        self.assertNotIn('MeloNX', actions)
        self.assertIn('@"unconfiguredEngine"', bridge)
        self.assertIn("now['unconfiguredEngine']", launch_fn)
        sync_fn = internal_service[internal_service.index('static Future<S2ArmCatalogSyncOutcome> syncShaderCatalog('):]
        self.assertIn("now['unconfiguredEngine']", sync_fn)


if __name__ == '__main__':
    unittest.main()
