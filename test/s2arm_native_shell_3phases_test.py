#!/usr/bin/env python3
"""Host contract tests for S2Arm patches 0428, 0429, and 0430 (3-phase native shell)."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
PATCH_DIR = ROOT / 'build-utils' / 's2arm' / 'engine' / 'patches'
README_PATH = ROOT / 'build-utils' / 's2arm' / 'engine' / 'README.md'

P0428 = PATCH_DIR / '0428-aot-gpu-pipeline-archive-prebake.patch'
P0429 = PATCH_DIR / '0429-apfs-ssd-data-streaming-and-apfs-readahead.patch'
P0430 = PATCH_DIR / '0430-pcore-rt-overrun-fix-args-s2-cross-and-tbdr-barriers.patch'
P0434 = PATCH_DIR / '0434-harden-aot-shaders-pipelines-v2-and-apfs-ssd.patch'


def added_lines(patch_text: str, file_suffix: str | None = None) -> list[str]:
    lines: list[str] = []
    in_target = file_suffix is None
    for raw in patch_text.splitlines():
        if raw.startswith('diff --git '):
            if file_suffix is None:
                in_target = True
            else:
                in_target = raw.endswith(file_suffix)
            continue
        if in_target and raw.startswith('+') and not raw.startswith('+++'):
            lines.append(raw[1:])
    return lines


class S2ArmNativeShell3PhasesTest(unittest.TestCase):
    def test_patches_present_lf_and_clean(self) -> None:
        for p in (P0428, P0429, P0430, P0434, README_PATH):
            self.assertTrue(p.is_file(), f'Missing {p}')
            raw = p.read_bytes()
            self.assertEqual(raw.count(b'\r'), 0, f'CRLF found in {p.name}')
            self.assertNotIn(b'AutoResearch', raw)

    def test_0428_aot_gpu_pipeline_prebake_contract(self) -> None:
        txt = P0428.read_text(encoding='utf-8')
        self.assertIn('diff --git a/graphics/nvn/gfx/nvn/rb_nxnative_catalog.inc', txt)
        self.assertIn('diff --git a/graphics/nvn/gfx/nvn/nvn_mtl.m', txt)

        for sym in (
            'S2A_RB_AOT_BAKE',
            'rb_nx_aot_load_shader',
            'rb_nxnative_aot_bake',
            'rb_aot_read_depth_mode',
            'rb_par_task_archived',
            'rb_depth_mode.txt',
            '@selector(setShouldMaximizeConcurrentCompilation:)',
            'NSProcessInfoThermalStateCritical',
            'NSProcessInfoThermalStateSerious',
            'NSProcessInfoThermalStateFair',
            'os_proc_available_memory()',
            'batch-%llx-%d.metalarchive',
            '[rb-nxnative-aot] baked=',
            'par_mkey(',
        ):
            self.assertIn(sym, txt, f'0428 missing {sym}')

        # Review invariants: no `goto` inside Objective-C @autoreleasepool blocks, __block counters present
        cat_added = '\n'.join(added_lines(txt, 'rb_nxnative_catalog.inc'))
        self.assertIsNone(re.search(r'\bgoto\b', cat_added), 'goto found in 0428 catalog code')
        self.assertIn('__block uint64_t', cat_added)

    def test_0429_apfs_ssd_streaming_contract(self) -> None:
        txt = P0429.read_text(encoding='utf-8')
        for expected_file in (
            'runtime/src/os.c',
            'services/S2A.Services/ApfsStream.cs',
            'services/S2A.Services/Application.cs',
            'services/S2A.Services/RomFsIndex.cs',
            'graphics/nvn/gfx/nvn/nvn_mtl.m',
            'graphics/nvn/gfx/nvn/rb_archive_preopen.inc',
        ):
            self.assertIn(f'diff --git a/{expected_file}', txt)

        for sym in (
            's2a_apfs_set_rdahead',
            's2a_apfs_rdadvise',
            'visibility("hidden")',
            'S2A_RB_APFS_STREAM',
            'S2A_RB_ROMFS_MAX_OPEN',
            '[DllImport("s2a_native")]',
            'DllNotFoundException',
            'EntryPointNotFoundException',
            'Math.Clamp(parsed, 64, 384)',
            'S2A_RB_APFS_READAHEAD',
            'rb_guest_file_advise',
            'S2A_RB_ARCHIVE_APFS_ADVISE',
            'rb_apfs_advise_file',
            '#include <fcntl.h>',
            '#ifdef F_RDAHEAD',
            '#ifdef F_RDADVISE',
        ):
            self.assertIn(sym, txt, f'0429 missing {sym}')

        # Ensure FileOptions.RandomAccess is gone from added lines and replaced by ApfsStream.OpenOptions
        cs_added = '\n'.join(added_lines(txt, 'Application.cs') + added_lines(txt, 'RomFsIndex.cs'))
        self.assertNotIn('FileOptions.RandomAccess', cs_added)
        self.assertIn('ApfsStream.OpenOptions', cs_added)

    def test_0430_pcore_rt_cross_owner_and_tbdr_prim_barrier_contract(self) -> None:
        txt = P0430.read_text(encoding='utf-8')
        for expected_file in (
            'graphics/nvn/gfx/nvn/hle_nvn.c',
            'graphics/nvn/gfx/nvn/nvn_rec.h',
            'graphics/nvn/gfx/nvn/rb_draw_barriers.h',
            'graphics/nvn/gfx/nvn/nvn_mtl.m',
        ):
            self.assertIn(f'diff --git a/{expected_file}', txt)

        for sym in (
            'S2A_RB_30HZ_RT_STEP',
            'step_30hz_ms',
            'step_over_streak',
            'rb_30hz_rt_step_on()',
            'requested_cap_ms=%.3f',
            'rt_comp_tick(rtp);',
            'S2A_RB_ENC_RT_STEP',
            'rb_enc_rt_step_on()',
            'g_rb_enc_30hz_us',
            'static __thread uint64_t t_prev_wall, t_prev_cpu;',
            'rb_bar_bits_prim_only',
            'S2A_RB_PRIM_NARROW_BARRIER',
            'enc_prim_barrier_begin',
            'narrowed primitives-only',
            'S2A_RB_ARGS_S2_CROSS',
            'rb_ab_epoch',
            'g_rb_arg_epoch',
            'g_rb_ubo_epoch',
            'g_rb_sbuf_epoch',
            'g_rb_push_epoch',
            'g_rb_hdl_epoch',
            'g_rb_other_epoch',
            '[rb-args-s2]',
        ):
            self.assertIn(sym, txt, f'0430 missing {sym}')

    def test_0430_prim_only_barrier_bit_truth_table(self) -> None:
        # From rb_draw_barriers.h:
        order_primitives = 1 << 3
        invalidate_texture = 1 << 0
        invalidate_shader = 1 << 1
        invalidate_texture_desc = 1 << 2
        invalidate_zcull = 1 << 4
        order_indirect = 1 << 5
        unknown_bit = 1 << 6

        relaxed_bits = invalidate_texture_desc | invalidate_zcull

        def prim_only(bits: int) -> bool:
            return (bits & order_primitives) != 0 and (bits & ~(relaxed_bits | order_primitives)) == 0

        self.assertFalse(prim_only(0))
        self.assertTrue(prim_only(order_primitives))
        self.assertTrue(prim_only(order_primitives | invalidate_texture_desc))
        self.assertTrue(prim_only(order_primitives | invalidate_zcull))
        self.assertTrue(prim_only(order_primitives | relaxed_bits))
        self.assertFalse(prim_only(invalidate_texture_desc))
        self.assertFalse(prim_only(invalidate_zcull))
        self.assertFalse(prim_only(order_primitives | invalidate_texture))
        self.assertFalse(prim_only(order_primitives | invalidate_shader))
        self.assertFalse(prim_only(order_primitives | order_indirect))
        self.assertFalse(prim_only(order_primitives | unknown_bit))

    def test_0434_aot_v2_mesh_depth_and_apfs_window_contract(self) -> None:
        txt = P0434.read_text(encoding='utf-8')
        for expected_file in (
            'graphics/nvn/gfx/nvn/rb_nxnative_catalog.inc',
            'graphics/nvn/gfx/nvn/nvn_mtl.m',
            'services/S2A.Services/ApfsStream.cs',
            'services/S2A.Services/Application.cs',
        ):
            self.assertIn(f'diff --git a/{expected_file}', txt)

        for sym in (
            'rb_aot_read_main_build_id',
            'rb_aot_scoped_identity',
            'rb_aot_v2_stamp_compatible',
            'rb_aot_read_recorded_depth',
            'rb_aot_depth_mode.txt',
            'rb_fallback_metallib_ok',
            'DM_GAME_TEX_DYN_SLOTS',
            'o->geo_output',
            'o->has_atms',
            'rb_aot_fallback_cap',
            'RB_NX_ROW_COMPUTE',
            'rb_warm_task_archive_key',
            'pso_nxnative.tsv',
            'MaxCoalesceAhead',
            'advisedEnd = -1',
            '_lastEnd = -1',
        ):
            self.assertIn(sym, txt, f'0434 missing {sym}')

        cat_added = '\n'.join(added_lines(txt, 'rb_nxnative_catalog.inc'))
        self.assertIsNone(re.search(r'\bgoto\b', cat_added), 'goto found in 0434 catalog code')

        # Truth table mirroring fixed ApfsStream.AdviseAhead window bounds
        max_coalesce_ahead = 2097152

        def advise_model(advised_end: int, next_offset: int, file_size: int, bytes_read: int, sequential: bool) -> tuple[bool, int]:
            if not sequential:
                advised_end = -1
                if bytes_read < 65536:
                    return False, advised_end
            want = min(max(bytes_read * 2, 262144), 1048576, file_size - next_offset)
            if want < 32768:
                return False, advised_end
            coalesced_window = (
                sequential
                and advised_end > next_offset
                and (advised_end - next_offset) <= max_coalesce_ahead
            )
            if coalesced_window and next_offset + (want >> 1) <= advised_end:
                return False, advised_end
            req_off = advised_end if (coalesced_window and advised_end < file_size) else next_offset
            req_len = min(want, file_size - req_off)
            if req_len < 32768:
                return False, advised_end
            return True, req_off + req_len

        # 1) Big romfs.img seek backwards from 18 GiB to 1 MiB (< 64 KiB read -> resets advisedEnd)
        #    then small sequential read at 1 MiB + 16 KiB must still trigger read-ahead!
        advised = 18 * 1024 * 1024 * 1024
        issued, advised = advise_model(advised, 1024 * 1024, 20 * 1024 * 1024 * 1024, 16384, False)
        self.assertFalse(issued)
        self.assertEqual(advised, -1)
        issued, advised = advise_model(advised, 1024 * 1024 + 16384, 20 * 1024 * 1024 * 1024, 16384, True)
        self.assertTrue(issued)
        self.assertEqual(advised, 1024 * 1024 + 16384 + 262144)

        # 2) Verify bridge iOS fixes
        bridge = (ROOT / 'packages' / 's2arm_engine_bridge' / 'ios' / 'Classes' / 'S2ArmEngineBridgePlugin.m').read_text(encoding='utf-8')
        gen = (ROOT / 'packages' / 's2arm_engine_bridge' / 'ios' / 'Classes' / 'S2ArmGraphicsGeneration.m').read_text(encoding='utf-8')
        self.assertIn('stage-index-external-v1-', bridge)
        self.assertNotIn('stage-index-external-v1-%@.tsv', bridge)
        self.assertIn('[generation stage:', bridge)
        for name in ('pso_nxnative.tsv', 'nxnative_pso.tsv', 'nxnative-stages.tsv', 'nxnative_stage_map.tsv', 'rb_depth_mode.txt', 'rb_aot_depth_mode.txt'):
            self.assertIn(name, gen)

    def test_readme_documents_0428_to_0430(self) -> None:
        readme = README_PATH.read_text(encoding='utf-8')
        for marker in (
            '0428-aot-gpu-pipeline-archive-prebake.patch',
            '0429-apfs-ssd-data-streaming-and-apfs-readahead.patch',
            '0430-pcore-rt-overrun-fix-args-s2-cross-and-tbdr-barriers.patch',
            'Validation physique A18 Pro : `NON MESURÉ`',
        ):
            self.assertIn(marker, readme)


if __name__ == '__main__':
    unittest.main()
