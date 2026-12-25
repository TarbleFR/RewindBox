"""Control tree of a fail-closed MeloNX adapter, rebuilt from a final preparation that already contains it.

The fixtures of adapt_pipeline_warmup_parity and adapt_device_short_trim compare the tree as prepared for Core 631
(control) with that tree plus the adapter (candidate); those of the PR #154 adapters do the same against the Core 639
preparation. Each adapter's BASELINE pins the preparation it applies to. Once prepare_embedded.py runs the adapter, the Core gates hand
them the final preparation instead. control_source() then copies it, reverses exactly the adapter's own `once`
replacements in its files, requires every file to be the adapter's pinned preparation bytes (BASELINE) again, and requires the
adapter re-applied to that control to reproduce the final preparation byte for byte. A tree that is neither the 631
preparation nor exactly it plus this adapter is refused.
"""
from __future__ import annotations

import hashlib
import importlib
import os
from pathlib import Path
import shutil
import tempfile

BOM = b'\xef\xbb\xbf'
# The adapters prepare_embedded.py runs after every Core 631 step, in its order (checked by
# melonx_adapter_control_order_test.py). A later adapter that edits a file of an earlier one is reversed first.
ORDER = ('adapt_pipeline_warmup_parity', 'adapt_device_short_trim', 'adapt_moltenvk_barrier_ordering',
         'adapt_descriptor_scratch_all_titles', 'adapt_readback_occupied_attribution', 'adapt_pipeline_miss_context',
         'adapt_readback_receivers', 'adapt_present_source_attribution', 'adapt_teardown_compile_cancel',
         'adapt_pause_guest_threads', 'adapt_teardown_phase_marks', 'adapt_binder_teardown', 'adapt_artifact_counters',
         'adapt_array_rebuild_allocations', 'adapt_present_pacing', 'adapt_present_drawable_residency',
         'adapt_present_pacer_fixes', 'adapt_shader_save_poll', 'adapt_warmup_key_parity', 'adapt_setprogram_warmup', 'adapt_teardown_cache', 'adapt_forced_syncpoint_wait', 'adapt_session_retention', 'adapt_memory_inventory', 'adapt_guest_fault_context', 'adapt_host_warning_trim', 'adapt_safe_point_compaction', 'adapt_cold_texture_release', 'adapt_bindless_retention', 'adapt_moltenvk_stage_ordering',
         'adapt_buffer_array_barriers', 'adapt_hogwarts_precise_math', 'adapt_shader_save_journal',
         'adapt_nan_scrub', 'adapt_main_cache_checkpoint',
         'adapt_checkpoint_side_cache', 'adapt_evicted_buffer_recreate',
         'adapt_audio_start_deferred', 'adapt_pipeline_cache_room',
         'adapt_pipeline_cache_persist', 'adapt_pipeline_build_journal',
         'adapt_pipeline_cache_growth', 'adapt_occupied_readback_buffers',
         'adapt_async_regenerated_targets', 'adapt_released_texture_flush',
         'adapt_pipeline_failure_identity', 'adapt_worker_main_cache_lookup',
         'adapt_compute_switch_bindings', 'adapt_bgc_keepalive',
         'adapt_array_delta_invalidated', 'adapt_pipeline_cache_background',
         'adapt_sync_wait_attribution', 'adapt_synced_buffer_reads',
         'adapt_layout_used_types', 'adapt_same_program_descriptors',
         'adapt_retention_chain', 'adapt_short_cache_reuse',
         'adapt_pipeline_variant_replay', 'adapt_pipeline_snapshot_retire',
         'adapt_extra_set_binds', 'adapt_array_reference_deltas', 'adapt_worker_library_share',
         'adapt_bgc_fragmentation_guard', 'adapt_pipeline_cache_mapped_data',
         'adapt_gc_keepalive_dormant', 'adapt_gc_pause_journal', 'adapt_extra_array_dirty', 'adapt_array_barrier_epoch',
         'adapt_variant_replay_all', 'adapt_pause_checkpoint_growth',
         'adapt_vulkan_memory_journal', 'adapt_pipeline_cache_compact', 'adapt_cold_buffer_trim',
         'adapt_host_thread_class', 'adapt_remap_sweep_range', 'adapt_npad_config_snapshot',
         'adapt_playtime_warmup_all_titles', 'adapt_array_storage_counts', 'adapt_submit_causes',
         'adapt_build_journal_load_wait', 'adapt_nifm_network_watch',
         'adapt_paced_strict_syncs', 'adapt_sibling_pipelines', 'adapt_array_sync_epochs',
         'adapt_collection_class', 'adapt_stall_compaction',
         'adapt_wait_spin_bound', 'adapt_darwin_timed_waits',
         'adapt_timer_earliest_wake', 'adapt_keepalive_memory_hold', 'adapt_buffer_last_hit',
         'adapt_partition_snapshot', 'adapt_array_dirty_log', 'adapt_fence_status',
         'adapt_command_buffer_ownership', 'adapt_signalled_fence_release', 'adapt_buffer_hit_sets',
         'adapt_array_log_membership', 'adapt_partition_dispose_order', 'adapt_keepalive_hold_off',
         'adapt_darwin_spin_yield', 'adapt_pool_slot_copy', 'adapt_texture_play_clock',
         'adapt_private_span_snapshot', 'adapt_query_prereset', 'adapt_merged_buffer_order',
         'adapt_queued_3d_syncpoints', 'adapt_compute_warmup_demand', 'adapt_variant_journal_room',
         'adapt_queued_variant_record', 'adapt_keepalive_after_ephemeral', 'adapt_stall_compaction_drain_guard',
         'adapt_pacer_margin_decay', 'adapt_device_critical_trim', 'adapt_private_span_lazy',
         'adapt_pinned_command_queue', 'adapt_array_membership_filter', 'adapt_render_command_clock',
         'adapt_replay_integer_mask', 'adapt_nextendo_online', 'adapt_runtime_yield',
         'adapt_draw_wait_lanes', 'adapt_mirror_copy_journal', 'adapt_array_attachment_members',
         'adapt_empty_worker_snapshot', 'adapt_release_passes', 'adapt_array_walk_size',
         'adapt_loh_compaction_request', 'adapt_guest_break_context',
         'adapt_shader_load_binary_release', 'adapt_streaming_memory', 'adapt_nextendo_data', 'adapt_buffer_mirror_windows',
         'adapt_cheat_report', 'adapt_descriptor_pool_lifetime', 'adapt_descriptor_and_block_usage', 'adapt_cached_shader_stages',
         'adapt_account_cache_import', 'adapt_xci_update_identity', 'adapt_hogwarts_frame_budget',
         'adapt_fifo_channel_retirement', 'adapt_hogwarts_steady_render', 'adapt_hogwarts_pipeline_replay',
         'adapt_guest_stop_compile_cancel', 'adapt_deferred_release_roots',
         'adapt_render_thread_compile_relief', 'adapt_guest_start_during_shader_load', 'adapt_shader_code_table_load',
         'adapt_variant_journal_capacity', 'adapt_jit_arena_usage_journal',
         'adapt_bgc_suspension_pending', 'adapt_shader_cache_parallel_read', 'adapt_descriptor_pool_capacity', 'adapt_pipeline_probe_contention', 'adapt_hogwarts_steady_path', 'adapt_cache_fence_efficiency', 'adapt_restore_hogwarts_warmup', 'adapt_hogwarts_853_stability', 'adapt_replay_active_programs', 'adapt_audio_catchup_bounds', 'adapt_array_snapshot_classes', 'adapt_tracking_delegates', 'adapt_replay_budget_accounting', 'adapt_adaptive_compile_worker',
         'adapt_gpu_flush_attribution', 'adapt_guest_flush_wait_attribution', 'adapt_demand_main_lock_wait',
         'adapt_host_frame_constraint', 'adapt_array_reference_leases',
         'adapt_extended_dynamic_state', 'adapt_draw_wait_priority', 'adapt_guest_flush_access_kind',
         'adapt_descriptor_set_trim', 'adapt_queue_global_priority', 'adapt_constraint_release_priority',
         'adapt_array_bind_dedup', 'adapt_descriptor_first_pool', 'adapt_render_wake_batching',
         'adapt_mapped_size_scan', 'adapt_host_constraint_adaptive', 'adapt_guest_wait_attribution',
         'adapt_bindless_delta_pages', 'adapt_pool_id_occupancy', 'adapt_pool_pages',
         'adapt_uma_donor_and_diskcache_p20', 'adapt_paged_texture_array',
         'adapt_paged_image_array', 'adapt_clean_correctness_fixes', 'adapt_donor_kernel_zero',
         'adapt_small_buffer_pools', 'adapt_descriptor_set_sharing',
         'adapt_apple_period_waits', 'adapt_kernel_schedule_path', 'adapt_bgc_thread_kept',
         'adapt_keepalive_no_collection', 'adapt_mirror_settle', 'adapt_vertex_handle_rebind',
         'adapt_descriptor_set_reuse', 'adapt_audio_output_reuse',
         'adapt_small_array_spares', 'adapt_native_opus', 'adapt_gpu_residual_allocations',
         'adapt_index_draw_range', 'adapt_query_prereset_pool', 'adapt_mirror_pages_and_pass_paths',
         'adapt_descriptor_cache_image_pools_and_gpu_paths', 'adapt_inline_helper_and_sampler_leases',
         'adapt_buffer_array_handles_dma_simd_and_fence_mask',
         'adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths',
         'adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks',
         'adapt_native_loh_image_pools_and_ram_trims',
         'adapt_unified_memory_zero_copy',
         'adapt_unified_rebind_and_universal_policies',
         'adapt_shader_lookup_loh_pool_and_hot_allocs',
         'adapt_nxnative_hogwarts_shader_fixes',
         'adapt_lazy_loadop_clear_and_tbdr_pass_reuse',
         'adapt_shader_fixes_lean_compute_priority_and_launch_speed',
         'adapt_vertex_canonical_key_inline_auto_and_gpu_allocs',
         'adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io',
         'adapt_shader_spec_lean_bindings_and_buffer_alloc_trims',
         'adapt_inline_texture_binding_buffer_hits_and_inline_pool_owner',
         'adapt_inline_region_handles_lazy_texture_group_and_unified_cap',
         'adapt_lifecycle_pause_ram_stability_and_unified_retention',
         'adapt_vertex_attr_mask_replay_priority_and_cache_launch',
         'adapt_descriptor_persistence_aligned_vb_and_sync_pacing',
         'adapt_concurrent_main_cache_setprogram_epoch_and_teardown',
         'adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable',
         'adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries',
         'adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync',
         'adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath',
         'adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass',
         'adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable',
         'adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead',
         'adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap',
         'adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision',
         'adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath',
         'adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths',
         'adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths',
         'adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing',
         'adapt_metal_rhi_foundation',
         'adapt_lightningjit_arm64_quasinative',
         'adapt_short_cache_duplicate_key_fix',
         'adapt_memory_pressure_backoff',
         'adapt_metal_separate_stage_bindings_and_alloc_trims',
         'adapt_ram_consolidation_gc_and_teardown',
         'adapt_memory_budget_cache_and_array_lru',
         'adapt_cold_bindless_array_and_pool_release',
         'adapt_private_span_valid_bounds')


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class _NoDigests(dict):
    """The adapter's file list without its entry digests (apply() checks digests through items())."""

    def items(self):
        return []


# What each ordered adapter found before it ran, recorded by test/melonx_adapter_preimages.py during a real preparation.
PREIMAGES = Path(os.environ.get('MELONX_ADAPTER_PREIMAGES') or Path(__file__).resolve().parents[1] / 'dist/melonx/adapter-preimages')


def _restore(module_name: str, tree: Path, only=None) -> bool:
    """Put back the files of the adapter's BASELINE as it found them, from the recorded preimages: each must have the
    digest the adapter pins. False (nothing written) when the store lacks one of them; the caller then undoes the
    adapter's text replacements, which fails where a replacement's new text is not unique in the file."""
    module = importlib.import_module(module_name)
    names = [name for name in module.BASELINE if only is None or name in only]
    stored = {name: PREIMAGES / module_name / name for name in names}
    if not names or not all(path.is_file() and sha(path) == module.BASELINE[name] for name, path in stored.items()):
        return False
    for name, path in stored.items():
        shutil.copyfile(path, tree / name)
    return True


def _reverse(module_name: str, tree: Path) -> None:
    if _restore(module_name, tree):
        return
    module = importlib.import_module(module_name)
    original = module.once

    def undo(path, old, new):
        text = path.read_text(encoding='utf-8-sig')
        assert text.count(new) == 1, (str(path), new[:90], text.count(new))
        path.write_text(text.replace(new, old), encoding='utf-8')

    module.once = undo
    try:
        baseline = module.BASELINE
        module.BASELINE = _NoDigests(baseline)  # the files are adapted here; the caller checks both directions
        try:
            module.apply(tree)
        finally:
            module.BASELINE = baseline
    finally:
        module.once = original
    for name, expected in baseline.items():
        path = tree / name
        if sha(path) != expected and hashlib.sha256(BOM + path.read_bytes()).hexdigest() == expected:
            path.write_bytes(BOM + path.read_bytes())  # once() drops a byte order mark; the 631 bytes carry it


def later_sharing(module_name: str) -> list:
    """Adapters that run after `module_name` and edit one of its files (directly or through another such adapter)."""
    files = set(importlib.import_module(module_name).BASELINE)
    found = []
    for later in ORDER[ORDER.index(module_name) + 1:]:
        names = set(importlib.import_module(later).BASELINE)
        if names & files:
            found.append(later)
            files |= names
    return found


def postimage(module_name: str, final_source: Path, tree: Path) -> list:
    """Copy into `tree` the files of `module_name` and of every later adapter sharing them, taken from the final
    preparation, then reverse those later adapters (latest first): `tree` holds this adapter's own postimage. Returns
    the later adapters, in preparation order (re-applying them forward must give the final preparation back)."""
    later = later_sharing(module_name)
    files = set(importlib.import_module(module_name).BASELINE)
    for name in later:
        files |= set(importlib.import_module(name).BASELINE)
    for file in sorted(files):
        (tree / file).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(final_source / file, tree / file)
    for name in reversed(later):
        _reverse(name, tree)
    return later


def control_source(source: Path, module_name: str, holder: list) -> tuple[Path, bool]:
    """Return (tree as prepared before this adapter (its BASELINE), whether `source` already contained the adapter).

    Later adapters sharing a file are reversed first (latest first) and re-applied in the forward check, so the
    control holds neither this adapter nor them in those files; the final preparation must be reproduced exactly."""
    module = importlib.import_module(module_name)
    if all(sha(source / name) == expected for name, expected in module.BASELINE.items()):
        return source, False
    later = later_sharing(module_name)
    temporary = tempfile.TemporaryDirectory(prefix='melonx-adapter-control-')
    holder.append(temporary)
    control = Path(temporary.name) / 'control'
    shutil.copytree(source, control, ignore=shutil.ignore_patterns('.git', 'bin', 'obj'), symlinks=True)
    for name in reversed(later):
        _reverse(name, control)
        for file, expected in importlib.import_module(name).BASELINE.items():
            assert sha(control / file) == expected, 'not the pinned preparation plus ' + name + ': ' + file
    _reverse(module_name, control)
    for name, expected in module.BASELINE.items():
        assert sha(control / name) == expected, 'not the pinned preparation plus this adapter: ' + name
    forward = Path(temporary.name) / 'forward'
    files = set(module.BASELINE).union(*(importlib.import_module(name).BASELINE for name in later))
    for name in files:
        (forward / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(control / name, forward / name)
    module.apply(forward)
    for name in later:
        importlib.import_module(name).apply(forward)
    for name in sorted(files):
        assert (forward / name).read_bytes() == (source / name).read_bytes(), 'the final preparation differs from the adapter: ' + name
    return control, True


def apply_present(target: Path, module_name: str, only=None) -> list:
    """Apply the adapter to those of its files a composition holds, in preparation order (it runs after every Core 631
    step). Each such file must be exactly its pinned preparation bytes (BASELINE) first; files the composition lacks are skipped."""
    module = importlib.import_module(module_name)
    # `only`: the files the composition binds to the final source; other files it holds stay partial and untouched.
    present = [name for name in module.BASELINE if (target / name).exists() and (only is None or name in only)]
    for name in present:
        assert sha(target / name) == module.BASELINE[name], 'composition is not the pinned preparation: ' + name
    if not present:
        return []
    original = module.once

    def once_present(path, old, new):
        if path.exists() and (only is None or path.relative_to(target).as_posix() in only):
            original(path, old, new)

    baseline = module.BASELINE
    module.once, module.BASELINE = once_present, _NoDigests(baseline)
    try:
        module.apply(target)
    finally:
        module.once, module.BASELINE = original, baseline
    return present


def reverse_present(target: Path, module_name: str, only=None) -> list:
    """Undo the adapter's `once` replacements in those of its files a composition holds: the inverse of apply_present,
    without digest checks (the caller compares the result with its control). Files the composition lacks are skipped."""
    module = importlib.import_module(module_name)
    present = [name for name in module.BASELINE if (target / name).exists() and (only is None or name in only)]
    if not present:
        return []
    if _restore(module_name, target, set(present)):
        return present
    original = module.once

    def undo_present(path, old, new):
        if path.exists() and (only is None or path.relative_to(target).as_posix() in only):
            text = path.read_text(encoding='utf-8-sig')
            assert text.count(new) == 1, (str(path), new[:90], text.count(new))
            path.write_text(text.replace(new, old), encoding='utf-8')

    baseline = module.BASELINE
    module.once, module.BASELINE = undo_present, _NoDigests(baseline)
    try:
        module.apply(target)
    finally:
        module.once, module.BASELINE = original, baseline
    return present


JOURNAL_START_CALL = '''        if (Path.GetFileName(path) == "MeloNX-core.log")
        {
            try { MakeRoomAtStart(path); } catch { }
        }
'''


def journal_without_start_room(text: str) -> str:
    """The engine journal (EmbeddedLaunchDiagnostics.cs) without Core 725's room at the start of a process: the call in
    ConfigureJournal and the block that follows it (two constants and MakeRoomAtStart). What is left must be the journal
    the earlier Cores were prepared with; a journal without the addition is returned as it is."""
    if 'MakeRoomAtStart' not in text:
        return text
    assert text.count(JOURNAL_START_CALL) == 1 and text.count('MakeRoomAtStart') == 2, 'unexpected journal start-room edit'
    start = text.index('    // A process starts with room for its whole journal.')
    end = text.index('    // Engine warnings and errors repeat:')
    assert start < end and text.index(JOURNAL_START_CALL) < start
    return (text[:start] + text[end:]).replace(JOURNAL_START_CALL, '')


def journal_of_earlier_cores(text: str) -> str:
    """The engine journal the Cores before 725 were prepared with: Core 733's kept snapshot reversed first (the exact
    pairs of build-utils/melonx/core733_native.py), then Core 725's room at the start of a process taken out. A journal
    without either addition is returned as it is."""
    import core733_native
    if core733_native.present(text, core733_native.JOURNAL):
        text = core733_native.reverse(text, core733_native.JOURNAL)
    return journal_without_start_room(text)


def use_authenticated_libhac_feed(tree: Path, root: Path) -> bool:
    """A copied MeloNX tree that still declares the unreachable upstream LibHac feed (a prepared source build_libhac.py did
    not configure) uses the authenticated local package instead: dist/melonx/libhac-feed holding the pinned package whose
    SHA-256 is the build_libhac identity receipt's (build_libhac.configure_feed). Otherwise the tree is left unchanged.
    Returns whether the feed was switched; a present package with a wrong digest is refused."""
    import json
    import sys
    lock = json.loads((root / 'build-utils/melonx/source.json').read_text())['libHac']
    feed = root / 'dist/melonx/libhac-feed'
    package = feed / (lock['package'] + '.' + lock['version'] + '.nupkg')
    receipt = root / 'dist/melonx/libhac-identity.json'
    config = (tree / 'nuget.config').read_text(encoding='utf-8-sig')
    if 'https://starforgejo.dev/api/packages/Ryulynx/nuget/index.json' not in config or not package.is_file() or not receipt.is_file():
        return False
    identity = json.loads(receipt.read_text())
    assert identity['source'] == lock and sha(package) == identity['packageSha256'], 'the local LibHac package is not the authenticated one'
    if str(root / 'build-utils/melonx') not in sys.path:
        sys.path.insert(0, str(root / 'build-utils/melonx'))
    from build_libhac import configure_feed
    configure_feed(tree, feed, lock['package'])
    return True



def files_edited_later(module_name: str) -> set:
    """This adapter's files that a later adapter also edits. For those, a candidate (control plus this adapter) is not the
    final preparation's bytes; control_source() already proved, in its forward check, that control plus this adapter
    plus the later ones reproduces the final preparation exactly."""
    files = set(importlib.import_module(module_name).BASELINE)
    later = set().union(*(set(importlib.import_module(name).BASELINE) for name in later_sharing(module_name)))
    return files & later
