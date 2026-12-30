#!/usr/bin/env python3
"""Reject stale or mis-scoped Hogwarts DMA-copy Core receipts, source contracts and routes."""
import argparse
import copy
import hashlib
import io
import json
from pathlib import Path
import re
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'build-utils/melonx'))
import verify_dma_core as verify
from freeze_performance_core import changed_dependencies
from adapt_bindless_array_deltas import COUNTERS, DIAGNOSTIC_EDITS, DIAGNOSTICS, NAMES as ARRAY_NAMES, WORK_ROWS
from adapt_cheat_report import BASELINE as CHEAT_REPORT, MOD_LOADER as CHEAT_MOD_LOADER, TAMPER as CHEAT_TAMPER
from adapt_descriptor_pool_lifetime import MANAGER as DESCRIPTOR_POOL_MANAGER
from adapt_cached_shader_stages import BASELINE as CACHED_STAGES, SOURCE as STAGE_SOURCE, PACK as STAGE_PACK, SHADER as VK_STAGE
from adapt_buffer_mirror_windows import BASELINE as BUFFER_MIRRORS
from adapt_nextendo_data import SERVICE_CREATOR
from adapt_streaming_memory import BASELINE as STREAMING_MEMORY
from adapt_hogwarts_dma_copies import CONFIG, DMA, LIBRARY, LIBRARY_OLD, NAMES as DMA_NAMES
from adapt_queued_syncpoints import NAMES as QUEUE_NAMES
from adapt_pipeline_warmup_parity import BASELINE as WARMUP_BASELINE
from adapt_device_short_trim import BASELINE as TRIM_BASELINE
from adapt_moltenvk_barrier_ordering import BASELINE as BARRIER_BASELINE
from adapt_descriptor_scratch_all_titles import BASELINE as SCRATCH_BASELINE
from adapt_readback_occupied_attribution import BASELINE as OCCUPIED_BASELINE
from adapt_pipeline_miss_context import BASELINE as MISS_BASELINE
from adapt_readback_receivers import BASELINE as RECEIVERS_BASELINE
from adapt_present_source_attribution import BASELINE as PRESENT_BASELINE
from adapt_teardown_compile_cancel import BASELINE as TEARDOWN_BASELINE
from adapt_pause_guest_threads import BASELINE as PAUSE_BASELINE
from adapt_teardown_phase_marks import BASELINE as MARKS_BASELINE
from adapt_binder_teardown import BASELINE as BINDER_BASELINE
from adapt_artifact_counters import BASELINE as COUNTERS_BASELINE
from adapt_array_rebuild_allocations import BASELINE as ARRAY_REBUILD_BASELINE
from adapt_present_pacing import BASELINE as PACING_BASELINE
from adapt_present_drawable_residency import BASELINE as RESIDENCY_BASELINE
from adapt_present_pacer_fixes import BASELINE as C661_PRESENT_PACER_FIXES
from adapt_shader_save_poll import BASELINE as C661_SHADER_SAVE_POLL
from adapt_warmup_key_parity import BASELINE as C661_WARMUP_KEY_PARITY
from adapt_setprogram_warmup import BASELINE as C661_SETPROGRAM_WARMUP
from adapt_teardown_cache import BASELINE as C661_TEARDOWN_CACHE
from adapt_forced_syncpoint_wait import BASELINE as C661_FORCED_SYNCPOINT_WAIT
from adapt_session_retention import BASELINE as C661_SESSION_RETENTION
from adapt_memory_inventory import BASELINE as C661_MEMORY_INVENTORY
from adapt_guest_fault_context import BASELINE as C661_GUEST_FAULT_CONTEXT
from adapt_host_warning_trim import BASELINE as C661_HOST_WARNING_TRIM
from adapt_safe_point_compaction import BASELINE as C661_SAFE_POINT_COMPACTION
from adapt_cold_texture_release import BASELINE as C661_COLD_TEXTURE_RELEASE
from adapt_bindless_retention import BASELINE as C661_BINDLESS_RETENTION
from adapt_moltenvk_stage_ordering import BASELINE as C661_MOLTENVK_STAGE_ORDERING
from adapt_buffer_array_barriers import BASELINE as C667_BUFFER_ARRAY_BARRIERS
from adapt_hogwarts_precise_math import BASELINE as C667_HOGWARTS_PRECISE_MATH
from adapt_shader_save_journal import BASELINE as C667_SHADER_SAVE_JOURNAL
from adapt_nan_scrub import BASELINE as C671_NAN_SCRUB
from adapt_main_cache_checkpoint import BASELINE as C673_MAIN_CACHE_CHECKPOINT
from adapt_checkpoint_side_cache import BASELINE as C675_CHECKPOINT_SIDE_CACHE
from adapt_evicted_buffer_recreate import BASELINE as C677_EVICTED_BUFFER_RECREATE
from adapt_audio_start_deferred import BASELINE as C679_AUDIO_START_DEFERRED
from adapt_pipeline_cache_room import BASELINE as C681_PIPELINE_CACHE_ROOM
from adapt_pipeline_cache_persist import BASELINE as C683_PIPELINE_CACHE_PERSIST
from adapt_pipeline_build_journal import BASELINE as C685_PIPELINE_BUILD_JOURNAL
from adapt_pipeline_cache_growth import BASELINE as C687_PIPELINE_CACHE_GROWTH
from adapt_occupied_readback_buffers import BASELINE as C689_OCCUPIED_READBACK_BUFFERS  # noqa: E402
from adapt_async_regenerated_targets import BASELINE as C689_ASYNC_REGENERATED_TARGETS  # noqa: E402
from adapt_released_texture_flush import BASELINE as C691_RELEASED_TEXTURE_FLUSH  # noqa: E402
from adapt_pipeline_failure_identity import BASELINE as C691_PIPELINE_FAILURE_IDENTITY  # noqa: E402
from adapt_worker_main_cache_lookup import BASELINE as C691_WORKER_MAIN_CACHE_LOOKUP  # noqa: E402
from adapt_compute_switch_bindings import BASELINE as C693_COMPUTE_SWITCH_BINDINGS  # noqa: E402
from adapt_bgc_keepalive import BASELINE as C693_BGC_KEEPALIVE  # noqa: E402
from adapt_host_thread_class import BASELINE as C733_HOST_THREAD_CLASS  # noqa: E402
from adapt_npad_config_snapshot import BASELINE as C737_NPAD_CONFIG_SNAPSHOT  # noqa: E402
from adapt_submit_causes import BASELINE as C743_SUBMIT_CAUSES  # noqa: E402
from adapt_build_journal_load_wait import BASELINE as C743_BUILD_JOURNAL_LOAD_WAIT  # noqa: E402
from adapt_nifm_network_watch import BASELINE as C745_NIFM_NETWORK_WATCH, SERVICE as C745_NIFM_SERVICE  # noqa: E402
from adapt_paced_strict_syncs import BASELINE as C745_PACED_STRICT_SYNCS  # noqa: E402
from adapt_sibling_pipelines import BASELINE as C745_SIBLING_PIPELINES  # noqa: E402
from adapt_array_sync_epochs import BASELINE as C745_ARRAY_SYNC_EPOCHS  # noqa: E402
from adapt_collection_class import BASELINE as C745_COLLECTION_CLASS  # noqa: E402
from adapt_stall_compaction import BASELINE as C745_STALL_COMPACTION  # noqa: E402
from adapt_wait_spin_bound import BASELINE as C747_WAIT_SPIN_BOUND  # noqa: E402
from adapt_darwin_timed_waits import BASELINE as C749_DARWIN_TIMED_WAITS  # noqa: E402
from adapt_partition_snapshot import BASELINE as C751_PARTITION_SNAPSHOT  # noqa: E402
from adapt_fence_status import BASELINE as C752_FENCE_STATUS  # noqa: E402
from adapt_command_buffer_ownership import BASELINE as C753_COMMAND_BUFFER_OWNERSHIP  # noqa: E402
from adapt_darwin_spin_yield import BASELINE as C753_DARWIN_SPIN_YIELD  # noqa: E402
# Next lot: the five adapters after adapt_pool_slot_copy (adapt_texture_play_clock, adapt_private_span_snapshot,
# adapt_query_prereset, adapt_merged_buffer_order, adapt_queued_3d_syncpoints).
from adapt_texture_play_clock import BASELINE as C766_TEXTURE_PLAY_CLOCK  # noqa: E402
from adapt_private_span_snapshot import BASELINE as C766_PRIVATE_SPAN_SNAPSHOT  # noqa: E402
from adapt_query_prereset import BASELINE as C766_QUERY_PRERESET  # noqa: E402
from adapt_merged_buffer_order import BASELINE as C766_MERGED_BUFFER_ORDER  # noqa: E402
from adapt_queued_3d_syncpoints import BASELINE as C766_QUEUED_3D_SYNCPOINTS  # noqa: E402
# IPA 740 compute freeze: a play-time compute program's warm-up demanded at once, demanded compiles to the idle demand thread.
from adapt_compute_warmup_demand import BASELINE as C766_COMPUTE_WARMUP_DEMAND  # noqa: E402
# Variant journal lot: a full journal gives up the first state of its eviction order not met in the session (would be
# dropped at the next load, then fewest sessions, longest ago, lowest ranked), a full file is compacted; a state a
# skipped draw queued is recorded once built, the draws that wait for its compile counted, the async skips split by cause.
from adapt_variant_journal_room import BASELINE as C766_VARIANT_JOURNAL_ROOM  # noqa: E402
from adapt_queued_variant_record import BASELINE as C766_QUEUED_VARIANT_RECORD  # noqa: E402
# Lot after IPA 748-751, plan 748 rank 16: a partition's private spans are rebuilt by the first lookup after an Update,
# under the read lock, instead of by every Map and Unmap.
from adapt_private_span_lazy import BASELINE as NEXT_PRIVATE_SPAN_LAZY  # noqa: E402
# Lot after IPA 748-751, plan 748 ranks 17 and 14: the threaded renderer's command queue allocated pinned; the texture
# arrays' 256-bit membership filter tested before a signalled texture's lookup; one clock read per render command.
from adapt_pinned_command_queue import BASELINE as NEXT_PINNED_COMMAND_QUEUE  # noqa: E402
from adapt_array_membership_filter import BASELINE as NEXT_ARRAY_MEMBERSHIP_FILTER  # noqa: E402
from adapt_render_command_clock import BASELINE as NEXT_RENDER_COMMAND_CLOCK  # noqa: E402
# Lot after IPA 748-751, plan 748 rank 18: a recorded variant is replayed with the integer-format mask a draw has for its
# colour attachments (recomputed when read), the recomputes counted in the variants summary.
from adapt_replay_integer_mask import BASELINE as NEXT_REPLAY_INTEGER_MASK  # noqa: E402
# Nextendo online lot (adapt_nextendo_online, last in ORDER, inert unless the host configures online play): five engine
# files (HleConfiguration.cs, ManagerServer.cs, DnsMitmResolver.cs, DnsBlacklist.cs, SslManagedSocketConnection.cs) and the
# prepared EmbeddedContent.cs change; src/Ryujinx.HLE/EmbeddedOnline.cs is added (native/melonx/EmbeddedOnline.cs).
from adapt_nextendo_online import BASELINE as C768_NEXTENDO_ONLINE  # noqa: E402
C768_ONLINE_ADDITION = 'src/Ryujinx.HLE/EmbeddedOnline.cs'
# After IPA 759 (adapt_runtime_yield, last in ORDER, every title): Ryujinx.Library.csproj gains the target that compiles
# and links the Core's own sched_yield, and the C file is a production addition. Neither is in the GPU closure; the
# runtime-yield gate runs the target, builds the objects and links a stand-in.
from adapt_runtime_yield import BASELINE as C770_RUNTIME_YIELD, C_FILE as C770_RUNTIME_YIELD_ADDITION  # noqa: E402
# After IPA 760 (adapt_draw_wait_lanes, last in ORDER, every title): while a draw waits for a pipeline compile, the programs
# queued behind it are created and the demand thread starts the next compile. Its five files (ProgramQueue.cs,
# ThreadedRenderer.cs, ShaderCollection.cs, BackgroundCompilationScheduler.cs, PipelineBase.cs) are changed already; the
# draw-wait-lanes gate runs the final scheduler and program queue whole.
from adapt_draw_wait_lanes import BASELINE as C772_DRAW_WAIT_LANES  # noqa: E402
# After IPA 760 (adapt_mirror_copy_journal, last in ORDER, every title, journal only): the bytes held by the managed
# whole-buffer copies of mirror data are counted in BufferHolder.cs, a file changed already; no gate of its own (the
# final GPU build of fragmented-reads binds it, as it does every changed GPU file).
from adapt_mirror_copy_journal import BASELINE as C772_MIRROR_COPY_JOURNAL  # noqa: E402
from adapt_guest_flush_wait_attribution import BASELINE as P856_GUEST_FLUSH_WAITS  # noqa: E402
from adapt_demand_main_lock_wait import BASELINE as P856_DEMAND_MAIN_LOCK_WAIT  # noqa: E402
from adapt_host_frame_constraint import BASELINE as P857_HOST_FRAME_CONSTRAINT  # noqa: E402
from adapt_array_reference_leases import BASELINE as P857_ARRAY_REFERENCE_LEASES  # noqa: E402
from adapt_extended_dynamic_state import BASELINE as P858_EXTENDED_DYNAMIC_STATE  # noqa: E402
from adapt_draw_wait_priority import BASELINE as P858_DRAW_WAIT_PRIORITY  # noqa: E402
from adapt_guest_flush_access_kind import BASELINE as P858_GUEST_FLUSH_ACCESS_KIND  # noqa: E402
from adapt_descriptor_set_trim import BASELINE as P861_DESCRIPTOR_SET_TRIM  # noqa: E402
from adapt_queue_global_priority import BASELINE as P861_QUEUE_GLOBAL_PRIORITY  # noqa: E402
from adapt_constraint_release_priority import BASELINE as P861_CONSTRAINT_RELEASE_PRIORITY  # noqa: E402
from adapt_array_bind_dedup import BASELINE as P861_ARRAY_BIND_DEDUP  # noqa: E402
from adapt_descriptor_first_pool import BASELINE as P861_DESCRIPTOR_FIRST_POOL  # noqa: E402
from adapt_render_wake_batching import BASELINE as P861_RENDER_WAKE_BATCHING  # noqa: E402
from adapt_mapped_size_scan import BASELINE as P866_MAPPED_SIZE_SCAN  # noqa: E402
from adapt_host_constraint_adaptive import BASELINE as P10_HOST_CONSTRAINT_ADAPTIVE  # noqa: E402
from adapt_guest_wait_attribution import BASELINE as P10_GUEST_WAIT_ATTRIBUTION  # noqa: E402
from adapt_bindless_delta_pages import BASELINE as P11_BINDLESS_DELTA_PAGES  # noqa: E402
from adapt_pool_id_occupancy import BASELINE as P11_POOL_ID_OCCUPANCY  # noqa: E402
from adapt_pool_pages import BASELINE as P12_POOL_PAGES  # noqa: E402
from adapt_uma_donor_and_diskcache_p20 import BASELINE as OPT1_UMA_DONOR_AND_DISKCACHE  # noqa: E402
from adapt_paged_texture_array import BASELINE as OPT1_PAGED_TEXTURE_ARRAY  # noqa: E402
from adapt_paged_image_array import BASELINE as OPT1_PAGED_IMAGE_ARRAY  # noqa: E402
from adapt_clean_correctness_fixes import BASELINE as OPT1_CLEAN_CORRECTNESS_FIXES  # noqa: E402
from adapt_donor_kernel_zero import BASELINE as P895_DONOR_KERNEL_ZERO  # noqa: E402
from adapt_small_buffer_pools import BASELINE as P895_SMALL_BUFFER_POOLS  # noqa: E402
from adapt_descriptor_set_sharing import BASELINE as P895_DESCRIPTOR_SET_SHARING  # noqa: E402
from adapt_apple_period_waits import BASELINE as P895_APPLE_PERIOD_WAITS  # noqa: E402
from adapt_kernel_schedule_path import BASELINE as P895_KERNEL_SCHEDULE_PATH  # noqa: E402
from adapt_keepalive_no_collection import BASELINE as P895_KEEPALIVE_NO_COLLECTION  # noqa: E402
from adapt_mirror_settle import BASELINE as P895_MIRROR_SETTLE  # noqa: E402
from adapt_vertex_handle_rebind import BASELINE as P895_VERTEX_HANDLE_REBIND  # noqa: E402
from adapt_descriptor_set_reuse import BASELINE as P895_DESCRIPTOR_SET_REUSE  # noqa: E402
from adapt_audio_output_reuse import BASELINE as P895_AUDIO_OUTPUT_REUSE  # noqa: E402
from adapt_small_array_spares import BASELINE as P895_SMALL_ARRAY_SPARES  # noqa: E402
from adapt_native_opus import BASELINE as P895_NATIVE_OPUS, DECODER as P895_NATIVE_OPUS_DECODER  # noqa: E402
from adapt_gpu_residual_allocations import BASELINE as P895_GPU_RESIDUAL_ALLOCATIONS, SYNCPOINT as P895_GPU_RESIDUAL_SYNCPOINT  # noqa: E402
from adapt_index_draw_range import BASELINE as P895_INDEX_DRAW_RANGE, STATE as P895_INDEX_DRAW_RANGE_STATE  # noqa: E402
from adapt_query_prereset_pool import BASELINE as P895_QUERY_PRERESET_POOL  # noqa: E402
from adapt_descriptor_cache_image_pools_and_gpu_paths import BASELINE as P898_LOT16, BUFFER_MANAGER as P898_LOT16_BUFFER_MANAGER  # noqa: E402
from adapt_inline_helper_and_sampler_leases import BASELINE as P898_LOT17, SAMPLER_HOLDER as P898_LOT17_SAMPLER_HOLDER  # noqa: E402
from adapt_buffer_array_handles_dma_simd_and_fence_mask import BASELINE as P898_LOT18, OFFSET_CALC as P898_LOT18_OFFSET_CALC  # noqa: E402
from adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths import BASELINE as P899_LOT19, POOL_CACHE as P899_LOT19_POOL_CACHE  # noqa: E402
from adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks import (  # noqa: E402
    BASELINE as P899_LOT20,
    RENDER_PASS_KEY as P899_LOT20_RPK,
    VERTEX_BUFFER_STATE as P899_LOT20_VBS,
)
from adapt_native_loh_image_pools_and_ram_trims import (  # noqa: E402
    BASELINE as P899_LOT21,
    IFILE as P899_LOT21_IFILE,
    NSO_EXECUTABLE as P899_LOT21_NSO,
)
from adapt_unified_memory_zero_copy import (  # noqa: E402
    BASELINE as P899_LOT22,
    NEW_UPSTREAM_GPU as P899_LOT22_NEW_UPSTREAM,
)
from adapt_unified_rebind_and_universal_policies import BASELINE as P900_LOT23  # noqa: E402
from adapt_shader_lookup_loh_pool_and_hot_allocs import (  # noqa: E402
    BASELINE as P900_LOT24,
    MEMORY_STREAM_MANAGER as P900_LOT24_MSM,
)
from adapt_nxnative_hogwarts_shader_fixes import (  # noqa: E402
    BASELINE as P900_LOT25,
    NEW_UPSTREAM_GPU as P900_LOT25_NEW_UPSTREAM,
)
from adapt_lazy_loadop_clear_and_tbdr_pass_reuse import BASELINE as P900_LOT26  # noqa: E402
from adapt_shader_fixes_lean_compute_priority_and_launch_speed import BASELINE as P902_LOT27  # noqa: E402
from adapt_vertex_canonical_key_inline_auto_and_gpu_allocs import BASELINE as P902_LOT28  # noqa: E402
from adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io import (  # noqa: E402
    BASELINE as P902_LOT29,
    NEW_UPSTREAM_GPU as P902_LOT29_NEW_UPSTREAM,
)
from adapt_shader_spec_lean_bindings_and_buffer_alloc_trims import (  # noqa: E402
    BASELINE as P902_LOT30,
    NEW_UPSTREAM_GPU as P902_LOT30_NEW_UPSTREAM,
)
from adapt_lifecycle_pause_ram_stability_and_unified_retention import (  # noqa: E402
    BASELINE as P903_LOT33,
    HLE_POSTIMAGES as P903_LOT33_HLE_POSTIMAGES,
    NEW_UPSTREAM_HLE as P903_LOT33_NEW_UPSTREAM,
)
from adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable import BASELINE as P904_LOT37  # noqa: E402
from adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries import BASELINE as P905_LOT38  # noqa: E402
from adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync import BASELINE as P906_LOT39  # noqa: E402
from adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath import BASELINE as P907_LOT40  # noqa: E402
from adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass import BASELINE as P908_LOT41  # noqa: E402
from adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable import (  # noqa: E402
    BASELINE as P908_LOT42,
    HORIZON_POSTIMAGES as P908_LOT42_HORIZON_POSTIMAGES,
    NEW_UPSTREAM_HORIZON as P908_LOT42_NEW_UPSTREAM,
)
from adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead import BASELINE as P909_LOT43  # noqa: E402
from adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap import BASELINE as P910_LOT44  # noqa: E402
from adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision import BASELINE as P911_LOT45  # noqa: E402
from adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath import BASELINE as P912_LOT46  # noqa: E402
from adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths import BASELINE as P913_LOT47  # noqa: E402
from adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths import BASELINE as P914_LOT48  # noqa: E402
from adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing import BASELINE as P915_LOT49  # noqa: E402
from adapt_metal_rhi_foundation import BASELINE as METAL_RHI_FOUNDATION  # noqa: E402
from adapt_lightningjit_arm64_quasinative import (  # noqa: E402
    BASELINE as LIGHTNINGJIT_OPT1,
    NEW_UPSTREAM as LIGHTNINGJIT_OPT1_NEW_UPSTREAM,
)
from adapt_short_cache_duplicate_key_fix import BASELINE as SHORT_CACHE_DUPLICATE_KEY_FIX  # noqa: E402
from adapt_memory_pressure_backoff import BASELINE as MEMORY_PRESSURE_BACKOFF  # noqa: E402
from adapt_metal_separate_stage_bindings_and_alloc_trims import BASELINE as METAL_SEPARATE_STAGE_BINDINGS  # noqa: E402
from adapt_ram_consolidation_gc_and_teardown import BASELINE as RAM_CONSOLIDATION_GC_AND_TEARDOWN  # noqa: E402
from adapt_memory_budget_cache_and_array_lru import BASELINE as MEMORY_BUDGET_CACHE_AND_ARRAY_LRU  # noqa: E402
from adapt_cold_bindless_array_and_pool_release import BASELINE as COLD_BINDLESS_ARRAY_RELEASE  # noqa: E402
from adapt_private_span_valid_bounds import BASELINE as PRIVATE_SPAN_VALID_BOUNDS  # noqa: E402
from adapt_txm_jit_arena_per_title import BASELINE as TXM_JIT_ARENA_PER_TITLE  # noqa: E402
from adapt_chunked_partition_hashtable import BASELINE as CHUNKED_PARTITION_HASHTABLE  # noqa: E402
from adapt_array_delta_invalidated import BASELINE as C697_ARRAY_DELTA_INVALIDATED  # noqa: E402
from adapt_pipeline_cache_background import BASELINE as C697_PIPELINE_CACHE_BACKGROUND  # noqa: E402
from adapt_sync_wait_attribution import BASELINE as C699_SYNC_WAIT_ATTRIBUTION  # noqa: E402
from adapt_synced_buffer_reads import BASELINE as C701_SYNCED_BUFFER_READS  # noqa: E402
from adapt_layout_used_types import BASELINE as C703_LAYOUT_USED_TYPES  # noqa: E402
from adapt_same_program_descriptors import BASELINE as C705_SAME_PROGRAM_DESCRIPTORS  # noqa: E402
from adapt_retention_chain import BASELINE as C707_RETENTION_CHAIN  # noqa: E402
from adapt_short_cache_reuse import BASELINE as C709_SHORT_CACHE_REUSE  # noqa: E402
from adapt_pipeline_variant_replay import BASELINE as C711_PIPELINE_VARIANT_REPLAY  # noqa: E402
from adapt_pipeline_snapshot_retire import BASELINE as C713_PIPELINE_SNAPSHOT_RETIRE  # noqa: E402
from adapt_extra_set_binds import BASELINE as C715_EXTRA_SET_BINDS  # noqa: E402
from adapt_array_reference_deltas import BASELINE as C715_ARRAY_REFERENCE_DELTAS  # noqa: E402
from adapt_worker_library_share import BASELINE as C717_WORKER_LIBRARY_SHARE  # noqa: E402
from adapt_bgc_fragmentation_guard import BASELINE as C719_BGC_FRAGMENTATION_GUARD  # noqa: E402
from adapt_host_qos_pipeline_budget import (NAMES as HOST_NAMES, WINDOW, TEXTURE_STORAGE, RESOURCE_ARRAY, LAYOUT_ENTRY,
                                            DESCRIPTOR_UPDATER, TEXTURE_ARRAY)

parser = argparse.ArgumentParser()
parser.add_argument('--helpers-only', action='store_true')
parser.add_argument('--archive', type=Path, help='Delivered 614 Core artifact (arrays Core b181cbe1)')
args = parser.parse_args()
checks = 0
ARGS = ['{baseline}', '--candidate-source', '{candidate}']
CONTROLS = {'array-snapshot-classes': 'delivered', 'tracking-delegates': 'delivered', 'donor-kernel-zero': 'delivered', 'bindless-array-deltas': 'delivered611', 'fragmented-reads': 'delivered609', 'performance-diagnostics': 'ada',
            'binding-data-snapshots': 'delivered611', 'hogwarts-dma-copies': 'delivered', 'pipeline-checkpoint': 'ada',
            # Build 631: the fixtures whose receipts declare DescriptorSetUpdater.cs or TextureArray.cs, on the final source.
            'scalar-texture-descriptors': 'delivered', 'fallback-descriptor-scratch': 'delivered',
            'single-resource-bindings': 'delivered', 'bounded-binding-snapshots': 'delivered',
            'counter-report-compaction': 'ada',
            # Core 639 (PR #153 lot): their fixtures rebuild their own exact Core 631 control from the final source.
            'pipeline-warmup-parity': 'delivered', 'device-short-trim': 'delivered',
            # Core 642 (PR #154 lot): the same form, against the Core 639 preparation each adapter pins.
            'moltenvk-barrier-ordering': 'delivered', 'descriptor-scratch-all-titles': 'delivered',
            'readback-occupied-attribution': 'delivered', 'pipeline-miss-context': 'delivered',
            # The build 87 barrier compaction proof declares BarrierBatch.cs (changed by the barrier ordering adapter).
            'barrier-compaction': 'delivered',
            # Core 644 (PR #156 lot).
            'readback-receivers': 'delivered', 'present-source-attribution': 'delivered',
            # Core 647 (PR #156 follow-up).
            'teardown-compile-cancel': 'delivered', 'pause-guest-threads': 'delivered',
            # Core 649 (teardown phase marks).
            'teardown-phase-marks': 'delivered',
            # Core 654 (PR #156 new lot): the binder release, the collector's gcEvent lines, the artifact-path counters.
            'binder-teardown': 'delivered', 'gc-events': 'delivered', 'artifact-counters': 'delivered',
            # Core 656 (MeloNX levers from the IPA 650 logs): bounded rebuild arrays, 30 fps present pacing.
            'array-rebuild-allocations': 'delivered', 'present-pacing': 'delivered',
            # Core 658 (IPA 657 fix): the game image written into the iOS drawable by a render pass.
            'present-drawable-residency': 'delivered',
            # Core 661 (Hogwarts 658 logs): fifteen adapters and the gcEvent fallback flag.
            'present-pacer-fixes': 'delivered',
            'shader-save-poll': 'delivered',
            'warmup-key-parity': 'delivered',
            'setprogram-warmup': 'delivered',
            'teardown-cache': 'delivered',
            'forced-syncpoint-wait': 'delivered',
            'session-retention': 'delivered',
            'memory-inventory': 'delivered',
            'guest-fault-context': 'delivered',
            'gc-fallback': 'delivered',
            'host-warning-trim': 'delivered',
            'safe-point-compaction': 'delivered',
            'cold-texture-release': 'delivered',
            'bindless-retention': 'delivered',
            'moltenvk-stage-ordering': 'delivered',
            'core667-fixes': 'delivered',
            'nan-scrub': 'delivered',
            'main-cache-checkpoint': 'delivered',
            'checkpoint-side-cache': 'delivered',
            'evicted-buffer-recreate': 'delivered',
            'audio-start-deferred': 'delivered',
            'pipeline-cache-room': 'delivered',
            'pipeline-cache-persist': 'delivered',
            'pipeline-build-journal': 'delivered',
            'pipeline-cache-growth': 'delivered',
            # Core 689: occupied read-backs into a buffer; async skips only into regenerated targets.
            'occupied-readback-buffers': 'delivered', 'async-regenerated-targets': 'delivered',
            # Core 691: released-texture flush, pipeline failure identity, worker main-cache lookup.
            'released-texture-flush': 'delivered', 'pipeline-failure-identity': 'delivered', 'worker-main-cache-lookup': 'delivered',
            # Core 693: compute/graphics switch bindings; background GC keep-alive.
            'compute-switch-bindings': 'delivered', 'bgc-keepalive': 'delivered',
            # Core 697: background main pipeline cache load.
            'pipeline-cache-background': 'delivered',
            # Core 699: the GPU thread's synchronous waits attributed per invoked command.
            'sync-wait-attribution': 'delivered',
            # Core 701: buffer flushes read after their sync without a round trip.
            'synced-buffer-reads': 'delivered',
            # Core 703: a stage's layout declares each used binding with its used type.
            'layout-used-types': 'delivered',
            # Core 705: the program already set keeps its bound descriptor sets.
            'same-program-descriptors': 'delivered',
            # Core 707: the retention chain journal of a closed session.
            'retention-chain': 'delivered',
            # Core 709: valid textures kept past the short texture cache, bounded.
            'texture-pool-allocations': 'delivered',
            # Core 711: graphics pipeline states replayed at launch.
            'pipeline-variant-replay': 'delivered',
            # Core 713: worker snapshots main's file holds removed at the close.
            'pipeline-snapshot-retire': 'delivered',
            # Core 715: extra array sets kept bound; texture array references by delta.
            'extra-set-binds': 'delivered', 'array-reference-deltas': 'delivered',
            # Core 717: a worker's libraries published to main during play.
            'worker-library-share': 'delivered',
            # Core 719 (lot 9): the GC keep-alive's fragmentation guard.
            'bgc-fragmentation-guard': 'delivered',
            'pipeline-cache-mapped-data': 'delivered',
            # Core 723 (lot 9): the keep-alive's dormant line and pause journal, the separate-array dirty bit, the
            # texture array barrier epoch.
            'gc-keepalive-dormant': 'delivered', 'gc-pause-journal': 'delivered', 'extra-array-dirty': 'delivered',
            'array-barrier-epoch': 'delivered',
            # Core 725 (lot 9): every recorded pipeline state replayed at launch.
            'variant-replay-all': 'delivered',
            # Core 727 (lot 9): the pause checkpoint threshold; the Vulkan allocator's blocks in the journal.
            'pause-checkpoint-growth': 'delivered', 'vulkan-memory-journal': 'delivered',
            # Core 727: the allocator range-update proof run again on the final allocator (journal methods added).
            'allocator-range-update': 'delivered', 'allocator-blocks': 'delivered',
            # Core 729 (lot 10): the main pipeline cache file written again once when it is at least twice main's data.
            'pipeline-cache-compact': 'delivered',
            # Core 731 (lot 11): the buffer cache's trim while only the device is short.
            'cold-buffer-trim': 'delivered',
            # Core 733 (lot 12): the threads a frame or the sound waits for in the user-interactive class; the engine's
            # diagnostics snapshot keeps its bytes (native journal and export, against the delivered ones).
            'host-thread-class': 'delivered', 'diagnostics-snapshot-reuse': 'delivered',
            # Core 733: the kernel timer proof run again on the final timer manager (its worker asks the class).
            'kernel-timer-allocations': 'delivered',
            # Core 735 (lot 14): the remap sweep of the partially mapped textures.
            'remap-sweep-range': 'delivered',
            # Core 737: the controller manager's own copy of the input configuration.
            'npad-config-snapshot': 'delivered',
            # Core 739: the play-time warm-up for every title.
            'playtime-warmup-all-titles': 'delivered',
            # Core 741: the texture array's storage counts (Hogwarts policy).
            'array-storage-counts': 'delivered',
            # Core 743: submissions by cause and host syncs by site; the build journal without the main load wait.
            'submit-causes': 'delivered',
            'build-journal-load-wait': 'delivered',
            # Core 745: a closed session is not kept by nifm's network address subscription; Hogwarts paced strict syncs.
            'nifm-network-watch': 'delivered',
            'paced-strict-syncs': 'delivered',
            # Core 745: programs of one code share the pipelines they hold.
            'sibling-pipelines': 'delivered',
            # Core 745: a bound texture array walks its textures when one of them needs it.
            'array-sync-epochs': 'delivered',
            # Core 745: a collection that stops the engine runs in the user-interactive class.
            'collection-class': 'delivered',
            # Core 745: the heap's free space is given back while the game presents nothing.
            'stall-compaction': 'delivered',
            # Core 747: waits spin before blocking only as long as it pays (heat).
            'wait-spin-bound': 'delivered',
            # Core 749 candidate: on Apple platforms a wait until a host time is one kernel timed wait (heat lot 2).
            'darwin-timed-waits': 'delivered',
            # IPA 740 lot: on Apple platforms the adaptive spin yields without the depression to priority 0.
            'darwin-spin-yield': 'delivered',
            # IPA 740 lot: the core87 auto-ownership receipt declares Auto.cs and CommandBufferPool.cs, which
            # adapt_command_buffer_ownership changes: run again on the final source against the delivered one.
            'auto-ownership': 'delivered',
            # Next lot: adapt_queued_3d_syncpoints changes guest-visible syncpoint ordering (ThreedClass.cs,
            # SemaphoreUpdater.cs, GPFifoDevice.cs, ...): the queued syncpoints fixture is run on the final source.
            'queued-3d-syncpoints': 'delivered',
            # After IPA 759: the Core's own sched_yield (project target and C file).
            'runtime-yield': 'delivered',
            # After IPA 760: the draw's wait for a compile (program queue and compile scheduler).
            'draw-wait-lanes': 'delivered',
            # Core 743: its receipt declares SyncManager.cs, which adapt_submit_causes changes: run again on the final one.
            'sync-allocations': 'delivered',
            # Core 661: the native display fixture declares EmbeddedMemory.cs (adapt_safe_point_compaction): rerun.
            'display-native': 'delivered',
            # Core 654: its receipt declares the collector (postimage), so the single-virtual-dependency fixture is rerun.
            'single-virtual-dependency': 'ada',
            # After IPA 767: the large object heap request at a host pressure report, the game's own break journaled, and
            # the historical kernel wait gate's successor (its receipt declares Syscall.cs, which the break context changes).
            'loh-compaction-request': 'delivered', 'guest-break-context': 'delivered', 'kernel-wait-lifetime-final': 'delivered',
            # After IPA 771: the shader cache load keeps no host code of cached programs.
            'shader-load-binary-release': 'delivered', 'streaming-memory': 'delivered',
            'nextendo-data': 'delivered', 'buffer-mirror-windows': 'delivered', 'cheat-report': 'delivered',
            # After IPA 820: a close cancels the queued compiles at the guest's stop; the loading thread's release keeps no session.
            'guest-stop-compile-cancel': 'delivered', 'deferred-release-roots': 'delivered',
            # After IPA 821: no compile on the render thread for a skippable draw, the guest starts during the shader load,
            # the guest code tables are filled once at the end of the load.
            'render-thread-compile-relief': 'delivered', 'guest-start-during-shader-load': 'delivered',
            'shader-code-table-load': 'delivered',
            # Second lot after IPA 821: the background collector lets foreground collections through, the shader cache is
            # read ahead of its consumer, the variant journal holds a session's states, the JIT arena's use is journaled.
            'variant-journal-capacity': 'delivered', 'jit-arena-usage-journal': 'delivered',
            'bgc-suspension-pending': 'delivered', 'shader-cache-parallel-read': 'delivered',
            'descriptor-pool-capacity': 'delivered'}
TEXTURE = 'src/Ryujinx.Graphics.Gpu/Image/Texture.cs'
# Core 654: the collector (DIAGNOSTICS) is a reviewed change again, its gcEvent lines bound by the gc-events gate.
CHANGES = (set(ARRAY_NAMES) | set(DMA_NAMES) | set(HOST_NAMES) | set(QUEUE_NAMES) |
           set(WARMUP_BASELINE) | set(TRIM_BASELINE) | set(BARRIER_BASELINE) | set(SCRATCH_BASELINE) |
           set(OCCUPIED_BASELINE) | set(MISS_BASELINE) | set(RECEIVERS_BASELINE) | set(PRESENT_BASELINE) |
           set(TEARDOWN_BASELINE) | set(PAUSE_BASELINE) | set(MARKS_BASELINE) | set(BINDER_BASELINE) | set(COUNTERS_BASELINE) |
           set(ARRAY_REBUILD_BASELINE) | set(PACING_BASELINE) | set(RESIDENCY_BASELINE) |
           # Core 661: its adapters' files and the native runtime (the guest fault context handler).
           set(C661_PRESENT_PACER_FIXES) | set(C661_SHADER_SAVE_POLL) | set(C661_WARMUP_KEY_PARITY) | set(C661_SETPROGRAM_WARMUP) | set(C661_TEARDOWN_CACHE) | set(C661_FORCED_SYNCPOINT_WAIT) | set(C661_SESSION_RETENTION) | set(C661_MEMORY_INVENTORY) | set(C661_GUEST_FAULT_CONTEXT) | set(C661_HOST_WARNING_TRIM) | set(C661_SAFE_POINT_COMPACTION) | set(C661_COLD_TEXTURE_RELEASE) | set(C661_BINDLESS_RETENTION) | set(C661_MOLTENVK_STAGE_ORDERING) |
           {'src/Ryujinx.Library/EmbeddedRuntime.cs'} |
           # Core 667: its adapters' files and the native launch preflight (the arena choice and the launch title).
           set(C667_BUFFER_ARRAY_BARRIERS) | set(C667_HOGWARTS_PRECISE_MATH) | set(C667_SHADER_SAVE_JOURNAL) |
           {'src/Ryujinx.Library/EmbeddedLaunchPreflight.cs'} |
           # Core 725: the engine journal (a process starts with room for its whole journal).
           {'src/Ryujinx.Common/EmbeddedLaunchDiagnostics.cs'} |
           # Core 727: the Vulkan allocator's two files (its blocks in the journal).
           {'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs', 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'} |
           # Core 671: the translator and host shader cache files of the NaN scrub.
           set(C671_NAN_SCRUB) |
           # Core 673: the pipeline cache manager and pipeline state (already changed files).
           set(C673_MAIN_CACHE_CHECKPOINT) | set(C675_CHECKPOINT_SIDE_CACHE) |
           set(C677_EVICTED_BUFFER_RECREATE) | set(C679_AUDIO_START_DEFERRED) |
           set(C681_PIPELINE_CACHE_ROOM) | set(C683_PIPELINE_CACHE_PERSIST) |
           set(C685_PIPELINE_BUILD_JOURNAL) | set(C687_PIPELINE_CACHE_GROWTH) |
           # Core 689: DmaClass.cs (already changed) and the Vulkan files of the async rule (FramebufferParams.cs new).
           set(C689_OCCUPIED_READBACK_BUFFERS) | set(C689_ASYNC_REGENERATED_TARGETS) |
           # Core 691: the flush guard (ITexture.cs, PersistentFlushBuffer.cs and TextureView.cs new), PipelineState/Base.
           set(C691_RELEASED_TEXTURE_FLUSH) | set(C691_PIPELINE_FAILURE_IDENTITY) | set(C691_WORKER_MAIN_CACHE_LOOKUP) |
           # Core 693: TextureManager.cs and TextureBindingsManager.cs (GPU), EmbeddedSession.cs (Library).
           set(C693_COMPUTE_SWITCH_BINDINGS) | set(C693_BGC_KEEPALIVE) |
           # Core 697: TextureBindingsArrayCache.cs, PipelineCacheManager.cs, PipelineState.cs, VulkanRenderer.cs (already changed).
           set(C697_ARRAY_DELTA_INVALIDATED) | set(C697_PIPELINE_CACHE_BACKGROUND) |
           # Core 699: ThreadedRenderer.cs (already changed).
           set(C699_SYNC_WAIT_ATTRIBUTION) |
           # Core 701: IRenderer.cs and Buffer.cs (new), ThreadedRenderer.cs.
           set(C701_SYNCED_BUFFER_READS) |
           # Core 703: ShaderInfoBuilder.cs (new).
           set(C703_LAYOUT_USED_TYPES) |
           # Core 705: DescriptorSetUpdater.cs, PipelineBase.cs (already changed).
           set(C705_SAME_PROGRAM_DESCRIPTORS) |
           # Core 707: Library.cs, EmbeddedMemory.cs, WindowBase.cs, Horizon.cs, KProcess.cs (already changed).
           set(C707_RETENTION_CHAIN) |
           # Core 709: AutoDeleteCache.cs, TextureCache.cs, GpuContext.cs (already changed).
           set(C709_SHORT_CACHE_REUSE) |
           # Core 711: PipelineCacheManager.cs, ShaderCollection.cs, PipelineBase.cs, PipelineState.cs (already changed).
           set(C711_PIPELINE_VARIANT_REPLAY) |
           # Core 713: PipelineCacheManager.cs (already changed).
           set(C713_PIPELINE_SNAPSHOT_RETIRE) |
           # Core 715: DescriptorSetUpdater.cs, TextureArray.cs (already changed).
           set(C715_EXTRA_SET_BINDS) | set(C715_ARRAY_REFERENCE_DELTAS) |
           # Core 717: PipelineCacheManager.cs, PipelineState.cs (already changed).
           set(C717_WORKER_LIBRARY_SHARE) |
           # Core 733: the eight files of the host thread class (SurfaceFlinger.cs already changed; KThread.cs,
           # KTimeManager.cs and AudioProcessor.cs prepared members changed for the first time; four files new).
           set(C733_HOST_THREAD_CLASS) |
           # Core 737: NpadManager.cs (new).
           set(C737_NPAD_CONFIG_SNAPSHOT) |
           # Core 743: the submission sites' ten files (SyncManager.cs, AutoFlushCounter.cs, StagingBuffer.cs changed for the
           # first time in this plan; HelperShader.cs new) and PipelineState.cs (already changed).
           set(C743_SUBMIT_CAUSES) | set(C743_BUILD_JOURNAL_LOAD_WAIT) |
           # Core 745: nifm's IGeneralService.cs (new) and Library.cs; GpuContext.cs, AutoFlushCounter.cs and Library.cs
           # (already changed); ShaderCollection.cs (already changed).
           # Texture.cs and TextureBindingsArrayCache.cs (already changed).
           set(C745_NIFM_NETWORK_WATCH) | set(C745_PACED_STRICT_SYNCS) | set(C745_SIBLING_PIPELINES) |
           set(C745_ARRAY_SYNC_EPOCHS) |
           # Core 747: AsyncWorkQueue.cs (new: the adaptive spin event), KThread.cs and ThreadedRenderer.cs (already changed).
           set(C747_WAIT_SPIN_BOUND) |
           # Core 749 candidate: PreciseSleepHelper.cs (new: the Darwin timed waits).
           set(C749_DARWIN_TIMED_WAITS) |
           # IPA 736, second lot: AddressSpacePartitioned.cs (new: the partition lookup without the lock).
           set(C751_PARTITION_SNAPSHOT) |
           # IPA 736, third lot: FenceHolder.cs and MultiFenceHolder.cs (new: the fence state by vkGetFenceStatus).
           set(C752_FENCE_STATUS) |
           # IPA 740 lot: Auto.cs and CommandBufferPool.cs (new: a command buffer's own references); the lot's other
           # files (BufferCache.cs, Texture.cs, TextureBindingsArrayCache.cs, AddressSpacePartitioned.cs, EmbeddedSession.cs,
           # AsyncWorkQueue.cs, TextureArray.cs) are changed already.
           set(C753_COMMAND_BUFFER_OWNERSHIP) |
           # Next lot: AddressSpacePartition.cs (new: a partition's private spans published) and SemaphoreUpdater.cs
           # (changed for the first time: the report guard of the queued 3D increments); GpuContext.cs, PipelineFull.cs,
           # BufferCache.cs, ThreedClass.cs, GPFifoDevice.cs, DeferredCounterReport.cs and CounterCache.cs are changed already.
           set(C766_TEXTURE_PLAY_CLOCK) | set(C766_PRIVATE_SPAN_SNAPSHOT) | set(C766_QUERY_PRERESET) |
           set(C766_MERGED_BUFFER_ORDER) | set(C766_QUEUED_3D_SYNCPOINTS) |
           # IPA 740 compute freeze: ShaderCollection.cs and BackgroundCompilationScheduler.cs are changed already.
           set(C766_COMPUTE_WARMUP_DEMAND) |
           # Variant journal lot: PipelineCacheManager.cs, ShaderCollection.cs and PipelineBase.cs are changed already.
           set(C766_VARIANT_JOURNAL_ROOM) | set(C766_QUEUED_VARIANT_RECORD) |
           # Lot after IPA 748-751: AddressSpacePartition.cs is changed already.
           set(NEXT_PRIVATE_SPAN_LAZY) |
           # Lot after IPA 748-751: ThreadedRenderer.cs, Texture.cs and TextureBindingsArrayCache.cs are changed already.
           set(NEXT_PINNED_COMMAND_QUEUE) | set(NEXT_ARRAY_MEMBERSHIP_FILTER) | set(NEXT_RENDER_COMMAND_CLOCK) |
           # Lot after IPA 748-751 (plan 748 rank 18): PipelineState.cs and PipelineCacheManager.cs are changed already.
           set(NEXT_REPLAY_INTEGER_MASK) |
           # Nextendo online lot: its six files.
           set(C768_NEXTENDO_ONLINE) |
           # After IPA 759: Ryujinx.Library.csproj.
           set(C770_RUNTIME_YIELD) |
           # After IPA 760: its five GAL and Vulkan files are changed already.
           set(C772_DRAW_WAIT_LANES) |
           # After IPA 760, journal only: BufferHolder.cs is changed already.
           set(C772_MIRROR_COPY_JOURNAL) |
           # After IPA 767: the game's own break journaled (adapt_guest_break_context).
           {'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs'} |
           # After IPA 771: the shader cache loader (adapt_shader_load_binary_release; DiskCacheHostStorage.cs is changed already).
           {'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'} | set(STREAMING_MEMORY) | set(BUFFER_MIRRORS) | set(CACHED_STAGES) | {DESCRIPTOR_POOL_MANAGER} | set(CHEAT_REPORT) | {'src/Ryujinx.Library/EmbeddedGraphicsSettings.cs'} |
           {SERVICE_CREATOR, 'src/Ryujinx.Library/EmbeddedAddons.cs', 'src/Ryujinx.Library/EmbeddedSessionCoordinator.cs'} |
           # IPA 856 (phase 4): the guest flush wait attribution (BufferModifiedRangeList.cs changed for the first time in
           # this plan; Buffer.cs and TextureGroupHandle.cs changed already).
           set(P856_GUEST_FLUSH_WAITS) |
           # IPA 856 (phase 5): the demand thread waits for a busy main pipeline cache lock (both files changed already).
           set(P856_DEMAND_MAIN_LOCK_WAIT) |
           # IPA 857: the host render and GPU threads' Mach time constraint (its three files changed already).
           set(P857_HOST_FRAME_CONSTRAINT) |
           # IPA 857: one lease per texture array and command buffer (its five files changed already).
           set(P857_ARRAY_REFERENCE_LEASES) |
           # IPA 858: cull, front face, depth and stencil test as dynamic states (its six files changed already).
           set(P858_EXTENDED_DYNAMIC_STATE) |
           # IPA 858: the compile a draw waits for runs next, alone and at user-interactive QoS (its three files changed already).
           set(P858_DRAW_WAIT_PRIORITY) |
           # IPA 858: the guest flush wait line tells reads from writes (its three files changed already).
           set(P858_GUEST_FLUSH_ACCESS_KIND) |
           # IPA 861: cached descriptor sets trimmed (PipelineLayoutCache.cs joins the production changes), the queue's global
           # priority, and the released threads' priority (their other files changed already).
           set(P861_DESCRIPTOR_SET_TRIM) | set(P861_QUEUE_GLOBAL_PRIORITY) | set(P861_CONSTRAINT_RELEASE_PRIORITY) |
           # IPA 861 (campaign 2): bindless array re-sends, the first descriptor pool, render-thread wakes per batch
           # (ThreadedHelpers.cs joins the production changes; the other files changed already).
           set(P861_ARRAY_BIND_DEDUP) | set(P861_DESCRIPTOR_FIRST_POOL) | set(P861_RENDER_WAKE_BATCHING) |
           # IPA 866 (campaign 3): GetMappedSize per second-level table (its file changed already).
           set(P866_MAPPED_SIZE_SCAN) |
           # Phase 10: the adaptive host frame constraint and the game's waits by cause (their files changed already).
           set(P10_HOST_CONSTRAINT_ADAPTIVE) | set(P10_GUEST_WAIT_ATTRIBUTION) |
           # Phase 11: the bindless arrays' delta state in pages (its file changed already).
           set(P11_BINDLESS_DELTA_PAGES) |
           # Phase 11: the texture pools' id occupancy (diagnostics only) (its files changed already).
           set(P11_POOL_ID_OCCUPANCY) |
           # Campaign 12: the texture and sampler pools' items and descriptor copies in pages (every title) (its files changed already).
           set(P12_POOL_PAGES) |
           # Option 1 clean reset on top of Phase 12 (f32131dc1): UMA RAM Donor coalescing/MADV_FREE_REUSABLE +
           # DiskCache zero-LOH, SOH pagination for TextureArray and ImageArray, and 5 standalone correctness fixes
           # (VtgAsComputeState IB routing, ExtraArrayBindingTable Gfx/Compute separation + Rebind clear, PipelineBase
           # CB#0 DynamicState.ForceAllDirty & null-VB clear, VertexBufferUpdater 33-slot NativeArray bounds).
           set(OPT1_UMA_DONOR_AND_DISKCACHE) | set(OPT1_PAGED_TEXTURE_ARRAY) |
           set(OPT1_PAGED_IMAGE_ARRAY) | set(OPT1_CLEAN_CORRECTNESS_FIXES) |
           # After IPA 895: freed donated guest memory is zeroed by the kernel (PrivateMemoryAllocator.cs joins the
           # production changes; DonatedMemory.cs changed already).
           set(P895_DONOR_KERNEL_ZERO) |
           # After IPA 895: small Vulkan buffers share blocks of mapped memory (its three files changed already).
           set(P895_SMALL_BUFFER_POOLS) |
           # After IPA 895: a layout's command buffer slots share their free descriptor sets (its file changed already).
           set(P895_DESCRIPTOR_SET_SHARING) |
           # After IPA 895: the audio period and the display interval in one kernel timed wait on Apple platforms, the
           # timer's wake-ups after the kernel lock, unnamed threads' schedules without allocation (files changed already).
           set(P895_APPLE_PERIOD_WAITS) | set(P895_KERNEL_SCHEDULE_PATH) |
           # After IPA 895: the GC keep-alive requests no background gen2 any more (its file changed already); the
           # collector's own flag is kept by adapt_bgc_thread_kept in the C file, a production addition.
           set(P895_KEEPALIVE_NO_COLLECTION) |
           # After IPA 895: pending mirror ranges no command buffer uses any more are written to the buffer itself (its
           # file changed already).
           set(P895_MIRROR_SETTLE) |
           # After IPA 895: a write to a vertex buffer bound by handle rebinds it, the same binding sent again is kept
           # (its file changed already).
           set(P895_VERTEX_HANDLE_REBIND) |
           # After IPA 895: a set its program wrote with the same bytes in the command buffer recording is bound again
           # (its files changed already).
           set(P895_DESCRIPTOR_SET_REUSE) |
           # After IPA 895: the audio output's converted samples and guest snapshots reused, its flush without an array
           # (two upstream files join the changes).
           set(P895_AUDIO_OUTPUT_REUSE) |
           # After IPA 895: pooled arrays under 85,000 bytes returned while their length is pooled wait as small
           # spares (MemoryOwner.cs changed already).
           set(P895_SMALL_ARRAY_SPARES) |
           # After IPA 895: the hardware Opus service decodes with libopus compiled into the Core (HardwareOpusDecoder.cs
           # joins the changes; Ryujinx.Library.csproj changed already).
           set(P895_NATIVE_OPUS) |
           # After IPA 895: counter reports, the cached shader code check and syncpoint increments without per-call
           # allocations (Syncpoint.cs joins the changes from upstream, CounterQueueEvent.cs from the prepared members).
           set(P895_GPU_RESIDUAL_ALLOCATIONS) |
           # After IPA 895: an indexed draw binds only the indices it draws (IndexBufferState.cs joins the changes from
           # upstream; PipelineBase.cs changed already).
           set(P895_INDEX_DRAW_RANGE) |
           # After IPA 895: every free occlusion query of the pool is reset ahead (PipelineFull.cs changed already).
           set(P895_QUERY_PRERESET_POOL) |
           # IPA 898 lot 16: multi-slot descriptor reuse cache, small compressed non-attachment image pooling on iOS,
           # precise GPU-thread semaphore/counter tracking, pooled ReadOnlyRegion CB reads, and targeted compute rebind
           # (Ryujinx.Graphics.Gpu/Memory/BufferManager.cs joins from upstream; the other ten files changed already).
           set(P898_LOT16) |
           # IPA 898 lot 17: inline HelperShader.Blit/Clear on the active command buffer (guarded by HasActiveQueries)
           # and leased SamplerHolder references in TextureArray (SamplerHolder.cs joins from upstream).
           set(P898_LOT17) |
           # IPA 898 lot 18: handle-only CacheEntryFromBuffer matching, 16B/64B Vector128 block-linear DMA copy +
           # full-overwrite ReadInto elision, and bitmask/InlineArray MultiFenceHolder WaitForFences
           # (OffsetCalculator.cs joins from upstream).
           set(P898_LOT18) |
           # IPA 899 lot 19 (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): PoolCache.Touch +
           # TextureBindingsManager pool retention, content-addressed + incremental CacheEntryFromBuffer &
           # TextureArray tight-range SetRange, and O(1) 2-way WrittenSetCache + Reserve<T> + CmdBindDescriptorSets
           # dedup (PoolCache.cs joins from upstream).
           set(P899_LOT19) |
           # IPA 899 lot 20 (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): full render-target
           # reuse (active + inactive), zero-alloc RenderPassCacheKey, GPU BufferManager dirty checks + active VB
           # slice, ThreadedPipeline UBO/read-only SSBO delta filter, BufferMap Null fast paths, in-place
           # VertexBufferState reuse, and bitmask/shift BufferUsageBitmap (VertexBufferState.cs and
           # RenderPassCacheKey.cs join from upstream; ThreadedPipeline.cs, BufferMap.cs, BufferUsageBitmap.cs enter
           # productionChanges from baselinePreparedMembers).
           set(P899_LOT20) |
           # IPA 899 lot 21 (adapt_native_loh_image_pools_and_ram_trims): off-LOH NativeMemory backing for
           # MemoryOwner >= 85 KB & CircularSpanPool (32 MiB) & Texture._currentData, zero-LOH NsoExecutable RO scan,
           # pooled IFile.Write, working iOS 2 MiB small-image pools & 128 KiB buffer pools, 8 MiB texture staging
           # ring, 1 MiB capped PersistentFlushBuffer, fixed descriptor set peak decay & idle manual DS cleanup,
           # pressure-aware BufferCache cold/MultiRangeBuffer eviction, faster GpuContext escalation, and LightningJit
           # _oldFuncs guard on iOS dual-mapped arena (NsoExecutable.cs and IFile.cs join from upstream via
           # host-thread-class; CircularSpanPool.cs enters productionChanges from baselinePreparedMembers).
           set(P899_LOT21) |
           # IPA 899 lot 22 (adapt_unified_memory_zero_copy): true UMA zero-copy unified memory on Apple Silicon /
           # MoltenVK v1.4.2+ — live-probed VK_EXT_external_memory_host on iOS, zero-copy unified guest GPU buffers
           # (>= 16 KiB) with MemoryBlock range pinning, deferred PrivateMemoryAllocator frees, write-only
           # RegionHandle pre-action + one-shot dynamic demotion, zero-copy page-aligned NativeMemory texture uploads,
           # smaller iOS staging rings (8/2/16 MiB), and extended MTLHeap placement pools (1 MiB compressed / 256 KiB
           # uncompressed images, 512 KiB non-unified buffers). Four upstream files (MemoryBlock.cs,
           # MultiRegionHandle.cs, CreateHostBufferCommand.cs, HostMemoryAllocator.cs) join from upstream; four
           # prepared files (IVirtualMemoryManager.cs, RegionHandle.cs, MemoryManagerHostTracked.cs,
           # ConstantBufferUpdater.cs) enter productionChanges from baselinePreparedMembers.
           set(P899_LOT22) |
           # IPA 900 lot 23 (adapt_unified_rebind_and_universal_policies): fix mid-commit _rebind wipe after
           # unified buffer demotion (black 3D scene regression), harden demotion/tracking/fallback paths, and
           # promote six title-independent policies (IncrementalArrayDescriptors, ArrayReferenceLeases,
           # ExtendedDynamicState, DrawWaitPriority, ProgressAwareForcedSyncpointWait, CoalesceTextureStorage)
           # to all titles. All five edited files are already prepared members.
           set(P900_LOT23) |
           # IPA 900 lot 24 (adapt_shader_lookup_loh_pool_and_hot_allocs): zero-alloc InlineMappedDataAccessor +
           # MRU ShaderSpecializationList cache for ShaderLookup, bounded 64 KiB SOH RecyclableMemoryStreamManager
           # (MemoryStreamManager.cs joins from upstream via host-thread-class), TBDR 6 ms non-paced draw
           # auto-flush timer, idle BufferHolder.SetData fence check, pooled stackalloc GPFifo host command
           # buffers, and stackalloc/ArrayPool Syscall.ReplyAndReceive*.
           set(P900_LOT24) |
           # Lot 25 (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
           # SampleMask pass for SAM/RAM zero-gradient cube shadow comparisons (2,440 Hogwarts sites),
           # spilled LocalMemory bindless buffer-texture handle recovery (55 Hogwarts compute fetches),
           # c[1] embedded literal exclusion in GlobalToStorage, integer-bit Maxwell FP32 .FMZ and comparison .FTZ
           # guards immune to MTLMathModeFast, SPIR-V GlslNMin/NMax/NClamp (Metal precise::min/max/clamp),
           # EarlyFragmentTests/DepthReplacing validity guard, and host shader cache CodeGenVersion bump.
           set(P900_LOT25) |
           # Lot 26 (adapt_lazy_loadop_clear_and_tbdr_pass_reuse, inspired by seedds/nxnative MIT):
           # Native TBDR AttachmentLoadOp.Clear (MTLLoadActionClear) lazy-clear folding across 6 already-prepared
           # Vulkan files (FramebufferParams, RenderPassHolder, PipelineBase, PipelineFull, VulkanRenderer,
           # BufferHolder — RenderPassHolder enters productionChanges from baselinePreparedMembers).
           set(P900_LOT26) |
           # Lot 27 (adapt_shader_fixes_lean_compute_priority_and_launch_speed):
           # Fix Lot 25 SampleMask NRE + 10 spilled ImageStore handles, revert heavy .FMZ/.FTZ per-instruction IR
           # bitcast bloat slowing SSBU/Hogwarts, mirror graphics draw-wait priority for compute (7.57 s freeze),
           # trim 98%-failing SkippableDrawWait, and add lock-free CheckProgramLink + Vulkan 32-in-flight cache load
           # + capped guest translation workers across 9 already-changed files.
           set(P902_LOT27) |
           # Lot 28 (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs):
           # Canonicalize MoltenVK dynamic vertex input keys (compacting unreferenced bindings and dynamic strides
           # across draw/warm-up/replay, targeting 40/51 late vertex-input PSO variants = 6,597 ms), inline
           # Auto<T>.Get fast path, and reuse cleared scratch arrays in GPU BufferManager and BufferCache across 6
           # already-changed files.
           set(P902_LOT28) |
           # Lot 29 (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io):
           # Lazy secondary Vulkan TextureViews (_imageViewDraw/_imageViewIdentity/_imageView2dArray), 1.5 MiB
           # compressed iOS image placement heap cap (1024x1024 mipmapped textures), BufferHolder _hasConvertedBuffers
           # guard + lazy delegate, MultiFenceHolder/BufferUsageBitmap inline + AddReadWrite + single-unit fast path,
           # 64 KiB SequentialScan shader cache I/O (DiskCacheCommon.cs joins from upstream), and O(N log N) pre-sized
           # ParallelDiskCacheLoader list across 7 files.
           set(P902_LOT29) |
           # Lot 30 (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims):
           # Lean ShaderSpecializationState (lazy dictionaries + 2 ints for pool lengths + post-Prepare dictionary
           # release), ReadOnlyCollection<T>.Empty in ShaderProgramInfo, zero-LINQ CachedShaderBindings, lazy Lock
           # + lazy delegates in GPU Buffer, and lazy Texture._views across 5 files (CachedShaderBindings.cs and
           # ShaderProgramInfo.cs join from upstream).
           set(P902_LOT30) |
           # Lot 33 (adapt_lifecycle_pause_ram_stability_and_unified_retention):
           # Axis A3 pause GPU drain + idle input loop in WindowBase, Axis B1 removal of 30 s escalated
           # deviceCritical trim thrash in GpuContext, Axis B2 bool EnsureUnifiedBufferIdle + UBO redundancy
           # short-circuit + thresholded unified buffer demotion, Axis B3 512 KiB compressed image pool cap +
           # 1/2 MiB image blocks + pressure-aware MaxPooledFreeBytes, and Axis B4 off-LOH NativeMemory
           # NsoExecutable with immediate disposal (IExecutable, KipExecutable, NroExecutable, FileSystemExtensions
           # join from upstream; ProcessLoader enters productionChanges from baselinePreparedMembers).
           set(P903_LOT33) |
           # Lot 37 (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable):
           # CounterQueue _lock fix + 256 pool + idempotent BufferedQuery.PoolReset + opportunistic pass-end
           # pre-reset, TBDR 4 ms attachment auto-flush pacing, ArrayPool<byte> Vulkan hostCode pooling, and
           # parallel stage IdCache registration in ShaderCacheHashTable.AddRange (BufferedQuery.cs and
           # CounterQueue.cs enter productionChanges from baselinePreparedMembers).
           set(P904_LOT37) |
           # Lot 38 (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries):
           # 4096-entry block-indexed exact-handle DescriptorResourceEpoch (D11), non-mirrored Set 0 Uniform
           # persistent caching + expanded PersistentSetSlotCapacity (D12), universal guarded 2nd compile
           # worker + 2-thread Normal Vulkan _shaderQueue + 64-slot validation window (C10/C11), CounterQueue
           # 384 pool + batch-32 growth + accurate unreset scan (D13), and load-scoped HostCodePool (B10).
           set(P905_LOT38) |
           # Lot 39 (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync):
           # Opt-in 2nd compile worker default off (C12), disk-cached compute demoted below graphics
           # replays + PrebuildBurst=8 (C13), 250 ms post-demand cooldown + <=8% low-RAM pause on
           # _lowPriorityQueue (C14), severe-only descriptor trim hysteresis + 2x PersistentSetCache
           # lifetime (D14), 32 KiB SOH PersistentSetSlotCapacity + SetUniformBuffers/SetStorageBuffers
           # local handle cache (D15), and O(1) BindlessArrayMembershipCount eliminating 1 Hz 9k-texture
           # SynchronizeMemory full walks (B11).
           set(P906_LOT39) |
           # Lot 40 (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath):
           # Gate IsSpeculativeLowMemorySuspended behind _thermalThrottleSpeculative so _shaderQueue
           # never freezes on low RAM (unblocking 574 trapped graphics replays) and align _pipelineQueue
           # pause to severe pressure <=3% / <768 MiB (C15), size-scaled main pipeline cache checkpoints
           # for <=256 MiB key-stripped caches (C16), per-set PersistentSetSlotCapacity + <=8 KiB
           # WrittenSetSlotCapacity + lazy/nulled Data + streaming Uniform bypass & zero-hit eviction
           # (B12), and [AggressiveInlining] TextureStorage.QueueWriteToReadBarrier hot check (D16).
           set(P907_LOT40) |
           # Lot 41 (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass):
           # Promote recorded initial warm-ups from _lowPriorityQueue to _prebuildQueue in journal
           # playback order when ShaderCollection.Schedule matches _initialGraphicsWarmUpTask (C17),
           # stop 100%-timeout SkippableDrawWait task.Wait(1) sleep stalls (D18), align descriptor
           # trim severePressure to <=3% / <768 MiB and pace active _slotPeak decay to every 4s/2s
           # (B13), and lazy WrittenSetCache.Data + adaptive streaming Uniform bypass (D17).
           set(P908_LOT41) |
           # Lot 42 (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable):
           # Safe GPU CopyBuffer fallback in Buffer.DemoteFromHostUnified() on unmapped/non-contiguous
           # guest VA + immediate demotion when _unmappedUnified != 0 (A1, fixes SSBU match-end crash
           # & quarantine), inline pre-compiled SPIR-V vkCreateShaderModule + ShaderCollection
           # OfferRecordedVariants ordering + HostCodePool maxArraysPerBucket=32 (C18/B14), flat
           # int[]/Entry[] chaining in PartitionHashTable<T> eliminating Gen2 List<Entry> churn
           # (B15/C19), and HorizonStatic/PrepoService PlayReport thread & 625 KiB stderr trim (D19).
           set(P908_LOT42) |
           # Lot 43 (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead):
           # Lazy deduplicated DescriptorSetTemplate ownership in PipelineLayoutCacheEntry + PipelineLayoutCache
           # TryGetValue fast path + empty-segment Array.Empty (C20/B16), DiskCacheHostStorage 3 read-ahead threads
           # on 6+ cores & Window=16 (C21), 4-way PersistentSetCache with expanded SOH Set 1/Set 2 capacities &
           # 1024-write Uniform bypass + lazy ComputeBucketMask + direct zero-copy streaming Uniform path + early
           # SetProgram same-program fast path (D20/C22), per-CB-submission VertexBufferUpdater bind elision (D21),
           # and page-hoisted TextureArray.SetRange(ISampler) fast path (D22).
           set(P909_LOT43) |
           # Lot 44 (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap):
           # Compact SOH array-sequence keying for Set 2 TextureArrays + 4-way 8..16 KiB capacity (D23),
           # cross-CB active working-set descriptor trim + 4-slot 2-hit Set 0 Uniform persistent admission
           # + 4096 streaming bypass + 32-set <=128 / exact 8-set <=512 rollover pools (D24/B17),
           # lazy draw-time Index/Vertex Rebind + O(1) BufferHolder mirror bounds (D25),
           # bounded 8-entry TextureBuffer VkBufferView cache + exact StorageVersion dirty elision (D26),
           # and multi-segment Set 0 stackalloc streaming fast path + waiter-gated SyncMap.AssignSync (D27).
           set(P910_LOT44) |
           # Lot 45 (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision):
           # Split BufferTexture/BufferImage GlobalStorageVersion (P0), dynamic PersistentSetCache growth
           # (<=4 KiB initial -> <=64 KiB/128-slot hot) + adaptive rollover pools + 25s deviceShort idle trim (B18),
           # per-binding UsedMask O(1) descriptor elision + stage-only texture/image no-dirty (D28),
           # and same-array stage fast path + PipelineBase SignalGraphicsStateChange elision (D29).
           set(P911_LOT45) |
           # Lot 46 (adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath):
           # Restore 32-set rollover pools + cap Set 1/2 persistent slots 32/64 + idleEpochs trim +
           # bounded TextureBindingsArrayCache LRU (120k/1024) (B19); return strideChanged from
           # VertexBufferState.BindVertexBuffer + drop _vertexBuffersDirty from pipelineChanged +
           # guard SetRenderTargetColorMasks (D30); TextureStorage.TryFastShaderReadNoHazard +
           # SetTextureAndSampler/SetUniformBuffers/SetStorageBuffers fast paths + lazy _dummyBuffer +
           # BufferManager/BufferHolder/SamplerHolder inlining (D31).
           set(P912_LOT46) |
           # Lot 47 (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths):
           # P0 visual fix (Hogwarts-only via SpirvNanScrub.Enabled): R11G11B10F/FP16-safe finite HDR scrub
           # (16384.0f clamp / 64512.0f FP32 Inf clamp), fast-math-immune integer-bit EmitIsNanFP32, scrubbed
           # PackHalf2x16, targeted zero-compare .FTZ flush, and NanScrubCodeGenVersionStep=0x0002_0000 (V1);
           # SetImage MarkImageDirty correctness fix, relaxed Set 2 compact TextureArray keying, and Set 0 mirrored
           # streaming fast path + single bypass decrement (D32);
           # graphics-only PipelineBase state dirtying, dynamic-stride CreatePipeline elision, and BufferHolder /
           # MultiFenceHolder ReadCbMask wait elimination (D33).
           set(P913_LOT47) |
           # Lot 48 (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths):
           # Single-barrier DescriptorResourceEpoch.IsUnchanged + devirtualized Auto<T>.GetMirrorable/Get +
           # interned per-set layout compat IDs + inlined GetNewDescriptorSetCollection + 4-lane ILP
           # HashDescriptorData + RDNA3-only FeedbackLoopHazards + ConvertStageFast + Set 0 stackalloc 48 (D34);
           # identical SetRenderTargets no-flush + SetIndexBuffer match elision + sparse VB dirty mask +
           # VertexBufferUpdater submission check/inlining + ThreadedPipeline VB/IB delta filters (D35);
           # DescriptorSetTrimPolicy.PressureDevicePercent 10 -> 14 matching iOS 11-14% warning band (D36).
           set(P914_LOT48) |
           # Lot 49 (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing):
           # Async ThreadPool main cache checkpoint + active-play >128 MiB VM storm guard + demand lane
           # isolation for awaited compute/critical draws + PreferWarmup routing & PrebuildBurst=2 (F1);
           # BufferCache 9-10% coldAge/1/16 cold floor + tight-RAM bindless LRU + bounded boot HostCodePool (M1);
           # voluntary paced AutoFlushCounter timers 10/16 ms (C1).
           set(P915_LOT49) |
           # Metal RHI Phase 0-1 foundation (adapt_metal_rhi_foundation): opt-in with MoltenVK default & fallback.
           set(METAL_RHI_FOUNDATION) |
           # Option 1 ARM64 quasi-native execution (adapt_lightningjit_arm64_quasinative): 16 KiB HostTrackedUnsafe + TXM W^X.
           set(LIGHTNINGJIT_OPT1) |
           # Segment 52 crash fix (adapt_short_cache_duplicate_key_fix): handle duplicate live TextureDescriptor keys in AddShortCache.
           set(SHORT_CACHE_DUPLICATE_KEY_FIX) |
           # Segment 58 RAM/trim backoff (adapt_memory_pressure_backoff): back off low-yield Warning trims and empty cold scans with ample headroom.
           set(MEMORY_PRESSURE_BACKOFF) |
           # Segments 59-62 Metal binding separation & pool slab trim (adapt_metal_separate_stage_bindings_and_alloc_trims).
           set(METAL_SEPARATE_STAGE_BINDINGS) |
           # Post-IPA 965 RAM consolidation (adapt_ram_consolidation_gc_and_teardown).
           set(RAM_CONSOLIDATION_GC_AND_TEARDOWN) |
           # Segment 68 Viaduc sysctlbyname cache & array LRU (adapt_memory_budget_cache_and_array_lru).
           set(MEMORY_BUDGET_CACHE_AND_ARRAY_LRU) |
           # Segment 73 Viaduc cold bindless array & pool-only release (adapt_cold_bindless_array_and_pool_release).
           set(COLD_BINDLESS_ARRAY_RELEASE) |
           # Segment 77 valid-only PrivateSpanSnapshot bounds fast-reject (adapt_private_span_valid_bounds).
           set(PRIVATE_SPAN_VALID_BOUNDS) |
           # Per-title TXM JIT arena sizing: 512 MiB default, 1024 MiB Hogwarts update only (adapt_txm_jit_arena_per_title).
           set(TXM_JIT_ARENA_PER_TITLE) |
           # Chunked 24 KiB SOH PartitionHashTable storage to avoid LOH allocations (adapt_chunked_partition_hashtable).
           set(CHUNKED_PARTITION_HASHTABLE))
# Receipts of the delivered Core that were current proofs and declare a changed file: each is rerun.
CORE87 = 'historical-b99e754d/historical-1f12796c/historical-ae78b4be/historical-ada4058/historical-1630/historical-827f/historical-e714/historical-core87/'
RERUN = {'bindless-array-delta-checks.json', 'fragmented-reads-checks.json', 'performance-diagnostics-checks.json',
         'binding-data-snapshot-checks.json', 'pipeline-checkpoint-checks.json',
         # The queued syncpoints change CounterCache.cs and DeferredCounterReport.cs, which this receipt declares.
         'counter-report-compaction-final-checks.json',
         # Core 642: the barrier ordering adapter changes BarrierBatch.cs, which this core87 receipt declares.
         CORE87 + 'barrier-compaction-checks.json',
         # IPA 740 lot: adapt_command_buffer_ownership changes Auto.cs and CommandBufferPool.cs, which this core87 receipt
         # declares; it is run again on the final source (auto-ownership).
         CORE87 + 'auto-ownership-checks.json',
         # Core 654: the collector changes (gcEvent lines), which this receipt declares as a postimage.
         'single-virtual-dependency-final-checks.json',
         *(CORE87 + name for name in ('scalar-texture-descriptor-checks.json', 'fallback-descriptor-scratch-checks.json',
                                      'single-resource-binding-checks.json', 'bounded-binding-snapshot-checks.json')),
         # Core 661: adapt_safe_point_compaction changes EmbeddedMemory.cs, which the native display fixture declares.
         CORE87[:-len('historical-core87/')] + 'display-checks.json',
         # Core 727: adapt_vulkan_memory_journal adds read-only methods to the allocator's two files, which these two
         # core87 receipts declare; both are run again on the final allocator against the delivered one.
         CORE87 + 'allocator-range-update-checks.json', CORE87 + 'allocator-blocks-checks.json',
         # Core 733: adapt_host_thread_class adds the class request to KTimeManager.cs, which this core87 receipt
         # declares; it is run again on the final timer manager against the delivered one.
         CORE87 + 'kernel-timer-allocations-checks.json',
         # After IPA 767: adapt_guest_break_context adds the break context to Syscall.cs, which this core87 receipt
         # declares; its kernel wait bodies are run again on the final Syscall.cs (kernel-wait-lifetime-final).
         CORE87 + 'kernel-wait-lifetime-checks.json',
         # Core 743: adapt_submit_causes adds counters to SyncManager.Create and names the interrupt flush's cause in
         # SyncManager.cs, which this core87 receipt declares; it is run again on the final sync manager against the delivered one.
         CORE87 + 'sync-allocation-checks.json'}
# Production files that joined the prepared source with this increment (unadapted in the delivered Core).
JOINED = {CONFIG, WINDOW, TEXTURE_STORAGE, RESOURCE_ARRAY, LAYOUT_ENTRY,
          # Core 639 (adapt_pipeline_warmup_parity): pinned upstream members that join the prepared source.
          'src/Ryujinx.Graphics.GAL/ProgramPipelineState.cs', 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/BinarySerializer.cs',
          'src/Ryujinx.Graphics.Gpu/Shader/ShaderSpecializationState.cs', 'src/Ryujinx.Graphics.Gpu/Engine/Threed/StateUpdater.cs',
          # Core 644 (adapt_present_source_attribution): the GPU Window joins the prepared source.
          'src/Ryujinx.Graphics.Gpu/Window.cs',
          # Core 647 (adapt_pause_guest_threads): KProcess joins (Horizon.cs was already a prepared member).
          'src/Ryujinx.HLE/HOS/Kernel/Process/KProcess.cs',
          # Core 654 (adapt_binder_teardown): the two SurfaceFlinger files join (Library.cs was already a prepared member).
          'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/SurfaceFlinger.cs',
          'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/HOSBinderDriverServer.cs'}
# Core 654: no fresh fixture of the delivered Core is reused any more (the single-virtual-dependency receipt declares the collector).
# Core 661: upstream members its adapters edit for the first time join the prepared source.
C661_JOINED = {'src/Ryujinx.Graphics.GAL/IProgram.cs',
               'src/Ryujinx.Graphics.GAL/ITextureArray.cs',
               'src/Ryujinx.Graphics.GAL/Multithreading/Commands/Program/ProgramCheckLinkCommand.cs',
               'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedProgram.cs',
               'src/Ryujinx.Graphics.Gpu/Engine/Threed/ComputeDraw/VtgAsComputeState.cs',
               'src/Ryujinx.Graphics.Gpu/Synchronization/SynchronizationManager.cs',
               'src/Ryujinx.HLE/HOS/Kernel/KernelStatic.cs',
               'src/Ryujinx.HLE/HOS/Kernel/Threading/KWritableEvent.cs',
               'src/Ryujinx.HLE/HOS/Services/Bluetooth/BluetoothDriver/BluetoothEventManager.cs',
               'src/Ryujinx.HLE/HOS/Services/Nv/NvDrvServices/NvHostCtrl/Types/NvHostEvent.cs',
               'src/Ryujinx.HLE/HOS/Services/Time/Clock/StandardUserSystemClockCore.cs',
               'src/Ryujinx.HLE/HOS/Services/Time/Clock/SystemClockContextUpdateCallback.cs',
               'src/Ryujinx.HLE/HOS/Services/Time/TimeManager.cs',
               'src/Ryujinx.HLE/HOS/Services/Time/TimeSharedMemory.cs',
               'src/Ryujinx.HLE/PerformanceStatistics.cs'}
JOINED = JOINED | C661_JOINED
# Core 671 (adapt_nan_scrub): the two translator files join the prepared source (DiskCacheHostStorage.cs already was);
# like the Core 661 GPU joiners they are read from a control only by fragmented-reads (delivered609).
C671_JOINED = {'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/Instructions.cs', 'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/SpirvGenerator.cs'}
JOINED = JOINED | C671_JOINED
# Core 691 (adapt_released_texture_flush): ITexture.cs (GAL) and PersistentFlushBuffer.cs join the prepared source.
JOINED = JOINED | {'src/Ryujinx.Graphics.GAL/ITexture.cs', 'src/Ryujinx.Graphics.Vulkan/PersistentFlushBuffer.cs'}
# Core 693 (adapt_compute_switch_bindings): TextureBindingsManager.cs joins the prepared source.
JOINED = JOINED | {'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsManager.cs'}
# Core 701 (adapt_synced_buffer_reads): IRenderer.cs joins the prepared source (Buffer.cs already was).
JOINED = JOINED | {'src/Ryujinx.Graphics.GAL/IRenderer.cs'}
# Core 703 (adapt_layout_used_types): ShaderInfoBuilder.cs joins the prepared source.
JOINED = JOINED | {'src/Ryujinx.Graphics.Gpu/Shader/ShaderInfoBuilder.cs'}
# Core 727 (adapt_vulkan_memory_journal): MemoryAllocator.cs joins the prepared source.
JOINED = JOINED | {'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'}
# Core 733 (adapt_host_thread_class): the sleep pool (Ryujinx.Common), the kernel context (HLE) and two audio files join
# the prepared source; like the other files outside the GPU closure they are read from no control (their gate rebuilds
# its control from the final preparation).
C733_JOINED = {'src/Ryujinx.Common/PreciseSleep/NanosleepPool.cs', 'src/Ryujinx.HLE/HOS/Kernel/KernelContext.cs',
               'src/Ryujinx.Audio/Renderer/Server/AudioRendererManager.cs', 'src/Ryujinx.Audio/AudioManager.cs'}
JOINED = JOINED | C733_JOINED
# Core 737 (adapt_npad_config_snapshot): the controller manager joins the prepared source.
JOINED = JOINED | {'src/Ryujinx.Input/HLE/NpadManager.cs'}
# Core 743 (adapt_submit_causes): the helper shader's three submissions name their cause; HelperShader.cs joins.
JOINED = JOINED | {'src/Ryujinx.Graphics.Vulkan/HelperShader.cs'}
# Core 745 (adapt_nifm_network_watch): nifm's general service no longer subscribes to the runtime's network address
# event; IGeneralService.cs joins.
JOINED = JOINED | {C745_NIFM_SERVICE}
# Core 747 (adapt_wait_spin_bound): Ryujinx.Common's AsyncWorkQueue.cs (the adaptive spin event) joins the prepared source.
C747_SPIN_EVENT = 'src/Ryujinx.Common/AsyncWorkQueue.cs'
JOINED = JOINED | {C747_SPIN_EVENT}
# After IPA 821 (adapt_shader_code_table_load): the guest code tables are filled once at the end of the shader cache
# load; the two partition tables and the two shader tables join the prepared source.
C825_CODE_TABLES = {'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionedHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/ShaderCacheHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/ComputeShaderCacheHashTable.cs'}
JOINED = JOINED | C825_CODE_TABLES
# Second lot after IPA 821 (adapt_shader_cache_parallel_read): the guest storage of the disk shader cache joins the
# prepared source.
C826_GUEST_STORAGE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheGuestStorage.cs'
JOINED = JOINED | {C826_GUEST_STORAGE}
# Core 749 candidate (adapt_darwin_timed_waits): Ryujinx.Common's PreciseSleepHelper.cs joins the prepared source.
C749_TIMED_WAITS = 'src/Ryujinx.Common/PreciseSleep/PreciseSleepHelper.cs'
JOINED = JOINED | {C749_TIMED_WAITS}
# IPA 861 (adapt_descriptor_set_trim): the pipeline layout cache (the trimmer's schedule and journal) joins the prepared source.
P861_LAYOUT_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
JOINED = JOINED | {P861_LAYOUT_CACHE}
# IPA 736, second lot (adapt_partition_snapshot): Ryujinx.Cpu's AddressSpacePartitioned.cs joins the prepared source;
# fragmented-reads composes, builds and binds it (read from its control, delivered609, as upstream).
JOINED = JOINED | set(C751_PARTITION_SNAPSHOT)
# IPA 736, third lot (adapt_fence_status): FenceHolder.cs and MultiFenceHolder.cs join; fragmented-reads composes, builds
# and binds them (read from its control, delivered609, as upstream).
JOINED = JOINED | set(C752_FENCE_STATUS)
# IPA 740 lot (adapt_command_buffer_ownership): CommandBufferPool.cs joins (Auto.cs is a member since adapt_auto_ownership);
# fragmented-reads composes, builds and binds both (read from its control, delivered609, as upstream).
C753_POOL = 'src/Ryujinx.Graphics.Vulkan/CommandBufferPool.cs'
JOINED = JOINED | {C753_POOL}
# Next lot (adapt_private_span_snapshot): Ryujinx.Cpu's AddressSpacePartition.cs joins the prepared source; fragmented-reads
# composes, builds and binds it (read from its control, delivered609, as upstream). SemaphoreUpdater.cs is a member already.
JOINED = JOINED | set(C766_PRIVATE_SPAN_SNAPSHOT)
# Nextendo online lot: its five engine files join the prepared source (EmbeddedContent.cs is a member already);
# nifm-network-watch composes, builds and binds them.
JOINED = JOINED | (set(C768_NEXTENDO_ONLINE) - {'src/Ryujinx.Library/EmbeddedContent.cs'})
JOINED |= {STAGE_SOURCE, STAGE_PACK, VK_STAGE}
JOINED |= {CHEAT_MOD_LOADER, CHEAT_TAMPER, SERVICE_CREATOR, DESCRIPTOR_POOL_MANAGER, 'src/Ryujinx.Graphics.Vulkan/BitMapStruct.cs'}
REUSED_FRESH = set()


def check(ok, message):
    global checks
    assert ok, message
    checks += 1


def rejects(function, message):
    global checks
    try:
        function()
    except (AssertionError, ValueError, KeyError, TypeError, RuntimeError):
        checks += 1
        return
    raise AssertionError(message)


check(verify.liveness.value_at({'compiled': {'name.cs': 'hash'}}, ['compiled', 'name.cs']) == 'hash', 'Filename dots lost')
rejects(lambda: verify.liveness.value_at({'compiled': {}}, ['compiled', 'missing.cs']), 'Missing binding accepted')
old = {'src/Changed.cs': 'a' * 64, 'native/melonx/Changed.cs': 'b' * 64}
check(changed_dependencies({'upstreamInputs': {'src/Changed.cs': 'a' * 64}}, old) == {'src/Changed.cs'}, 'Source path overlap missing')
check(changed_dependencies({'compiled': {'Changed.cs': 'b' * 64}}, old) == {'native/melonx/Changed.cs'}, 'Basename dependency missed')
check(changed_dependencies({'unchanged': 'c' * 64}, old) == set(), 'Unchanged dependency invalidated')
for bad in ('../escape.cs', '/src/root.cs', 'src/../escape.cs', 'native/unexpected.cs'):
    raw = io.BytesIO()
    with zipfile.ZipFile(raw, 'w') as z: z.writestr(bad, 'x')
    with zipfile.ZipFile(raw) as z: rejects(lambda: verify.liveness.inventory(z), 'Unsafe prepared path accepted: ' + bad)
check(verify.CONTROL_MEMBERS == {'delivered': 'embedded-adapted-source.zip',
                                 'delivered611': 'baseline-b99e754d/embedded-adapted-source.zip',
                                 'delivered609': 'baseline-b99e754d/baseline-1f12796c/embedded-adapted-source.zip',
                                 'ada': 'baseline-ae78b4be/baseline-ada4058/embedded-adapted-source.zip'} and
      set(verify.CONTROL_MEMBERS.values()) <= set(verify.BASELINE_EVIDENCE), 'Control sources are not kept as baseline evidence')

# The payload is unchanged: the prepared collector is the native collector with the array-delta edits, the same
# 13 work rows and the same read and array counters as the delivered Core (the max-width payload bound holds).
# Core 654: the native collector also writes the gcEvent journal lines (not in the payload), so the prepared collector
# differs from the delivered Core's; the gc-events gate binds that difference to inserted lines only.
prepared = (ROOT / 'native/melonx/EmbeddedPerformanceDiagnostics.cs').read_text(encoding='utf-8-sig')
for before, after in DIAGNOSTIC_EDITS:
    check(prepared.count(before) == 1, 'Collector anchor drift')
    prepared = prepared.replace(before, after)
# Lot after IPA 748-751 (plan 748 rank 7): adapt_stall_compaction_drain_guard adds RenderDrainInFlightMs to the collector
# (after the array-delta edits; the payload rows and counters below are unchanged).
import adapt_stall_compaction_drain_guard as drain_guard  # noqa: E402
for before, after in drain_guard.FILE_PAIRS[drain_guard.DIAGNOSTICS]:
    check(prepared.count(before) == 1, 'Collector anchor drift (drain guard)')
    prepared = prepared.replace(before, after)
# Phase 10: adapt_guest_wait_attribution inserts the guestWaits section (after every other edit; the payload rows and
# counters below are unchanged).
import adapt_guest_wait_attribution as guest_waits  # noqa: E402
for before, after in guest_waits.COLLECTOR_EDITS:
    check(prepared.count(before) == 1, 'Collector anchor drift (guest waits)')
    prepared = prepared.replace(before, after)


def listed(pattern):
    match = re.search(pattern, prepared, re.S)
    check(bool(match), 'Missing collector declaration: ' + pattern)
    return match.group(1)


work_names = tuple(re.findall(r'"([^"]+)"', listed(r'WorkNames = \{([^}]*)\}')))
counter_names = tuple(re.findall(r'"([^"]+)"', listed(r'CounterNames = \{([^}]*)\}')))
check(work_names == verify.GPU_WORK == verify.arrays.GPU_WORK and len(work_names) == 13 and
      verify.GPU_WORK[-len(WORK_ROWS):] == WORK_ROWS, 'GPU work rows differ from the prepared collector')
check(verify.ARRAY_COUNTERS == COUNTERS == verify.arrays.ARRAY_COUNTERS and counter_names[-len(COUNTERS):] == COUNTERS and
      set(verify.READ_COUNTERS) <= set(counter_names) and verify.READ_COUNTERS == verify.arrays.READ_COUNTERS,
      'Read or array counters differ from the prepared collector')

managed = dict(allocatedBytesApprox=0, gcPauseMs=0.0, lastGcIndex=7, lastGcHeapBytes=62493616,
               lastGcCommittedBytes=71598080, lastGcFragmentedBytes=57056, lastGcGeneration=2, lastGcConcurrent=1,
               lastGcCompacted=0, lastGcPromotedBytes=4096, lastGcMemoryLoadBytes=7516192768,
               lastGcHighMemoryLoadThresholdBytes=8503270604, lastGcTotalAvailableMemoryBytes=8589934592,
               lastBackgroundGcIndex=7, lastFullBlockingGcIndex=3, collections=[6, 4, 3])
smoke = {'performanceDiagnosticsRequired': True, 'homebrewGuestSvcSessions': [], 'performanceDiagnosticsFinalSessions': []}
for index in (1, 2):
    generation = index + 100
    smoke['homebrewGuestSvcSessions'].append(dict(session=index, generation=generation, svcSequence=index * 10))
    payload = dict(schema=1, generation=generation, final=True, windowMs=1.5, phases={'phase': [0, 0.0, 0]},
                   counts={'counter': 0, **{name: 0 for name in verify.READ_COUNTERS + verify.ARRAY_COUNTERS}},
                   gpuWork={name: [0, 0.0, 0] for name in verify.GPU_WORK},
                   gpuWorkColumns='completedCalls,wallMs,allocatedKiB', managed=copy.deepcopy(managed))
    event = dict(sequence=index * 10 + 1, generation=generation, pid=42, timestamp='2026-11-02T00:00:00Z',
                 stage='performance', status='final', nativeStatus=0, diagnostic=json.dumps(payload))
    smoke['performanceDiagnosticsFinalSessions'].append(dict(session=index, generation=generation, event=event))
check(verify.verify_diagnostics_smoke(smoke) == 2, 'Valid actual-runtime diagnostic schema rejected')
for mutation in ('missingRequired', 'staleGeneration', 'nonfinite', 'missingWork', 'missingArrayWork', 'reorderedWork',
                 'previousRowsOnly', 'negativeWork', 'fractionalCalls', 'shortWorkRow', 'wrongColumns', 'missingReadCounter',
                 'missingArrayCounter', 'booleanArrayCounter', 'negativeArrayCounter', 'fractionalArrayCounter',
                 'missingMemoryLoad'):
    invalid = copy.deepcopy(smoke)
    event = invalid['performanceDiagnosticsFinalSessions'][1]['event']
    if mutation == 'missingRequired': invalid.pop('performanceDiagnosticsRequired')
    elif mutation == 'staleGeneration': event['generation'] = 101
    else:
        payload = json.loads(event['diagnostic'])
        if mutation == 'nonfinite': payload['managed']['allocatedBytesApprox'] = float('nan')
        elif mutation == 'missingWork': payload['gpuWork'].pop('dma')
        elif mutation == 'missingArrayWork': payload['gpuWork'].pop('arrayDelta')
        elif mutation == 'reorderedWork': payload['gpuWork'] = dict(reversed(list(payload['gpuWork'].items())))
        elif mutation == 'previousRowsOnly': payload['gpuWork'] = {name: [0, 0.0, 0] for name in verify.reads.GPU_WORK}
        elif mutation == 'negativeWork': payload['gpuWork']['dma'][1] = -1.0
        elif mutation == 'fractionalCalls': payload['gpuWork']['texFlushAction'][0] = 1.5
        elif mutation == 'shortWorkRow': payload['gpuWork']['arrayDelta'] = [0, 0.0]
        elif mutation == 'wrongColumns': payload['gpuWorkColumns'] = 'calls,ms,bytes'
        elif mutation == 'missingReadCounter': payload['counts'].pop('pooledReads')
        elif mutation == 'missingArrayCounter': payload['counts'].pop('arrDeltaElems')
        elif mutation == 'booleanArrayCounter': payload['counts']['arrBufElems'] = True
        elif mutation == 'negativeArrayCounter': payload['counts']['arrDeltaChanged'] = -4
        elif mutation == 'fractionalArrayCounter': payload['counts']['arrFullElems'] = 2.5
        else: payload['managed'].pop('lastGcMemoryLoadBytes')
        event['diagnostic'] = json.dumps(payload)
    rejects(lambda: verify.verify_diagnostics_smoke(invalid), 'Invalid actual-runtime diagnostics accepted: ' + mutation)

# The preparation runs the DMA adapter last, after the array deltas, with its Library.cs anchor checked there.
recipe = (ROOT / 'build-utils/melonx/prepare_embedded.py').read_text()
check(recipe.count('adapt_queued_syncpoints(source)') == 1 and recipe.count("'adapt_queued_syncpoints.py'") == 1 and
      recipe.index('adapt_hogwarts_dma_copies(source)') < recipe.index('adapt_queued_syncpoints(source)') <
      recipe.index('adapt_host_qos_pipeline_budget(source)'), 'queued syncpoint adapter order')
check(recipe.count('adapt_hogwarts_dma_copies(source)') == 1 and recipe.count("'adapt_hogwarts_dma_copies.py'") == 1 and
      recipe.count('adapt_host_qos_pipeline_budget(source)') == 1 and recipe.count("'adapt_host_qos_pipeline_budget.py'") == 1 and
      recipe.index('adapt_bindless_array_deltas(source)') < recipe.index('HOGWARTS_DMA_LIBRARY_ANCHOR) == 1') <
      recipe.index('adapt_hogwarts_dma_copies(source)') < recipe.index('adapt_host_qos_pipeline_budget(source)') <
      recipe.index("inputs['build-utils/melonx/prepare_embedded.py']"),
      'Hogwarts DMA adapter, then the host adapter, not last in the preparation')
check('bool querySync = EmbeddedGraphics.OcclusionQuerySync && EmbeddedIsHogwarts(options.InputPath);' in LIBRARY_OLD and
      LIBRARY in DMA_NAMES and DMA in DMA_NAMES and CONFIG in DMA_NAMES, 'Hogwarts DMA anchor is not the query-policy line')

# The Core route runs this increment's verifier only, under its marker (older markers kept), with a build-agnostic artifact name.
scope_fixture = {'gates': [{}, {}, {}], 'validationMode': 'build-smoke'}
scope = verify.validation_scope(scope_fixture)
check(scope == dict(validationMode='build-smoke', freshAppleGates=0, deferredAppleGates=3,
                    fullRegressionSuiteExecuted=False), 'Compilation scope overstates fixture execution')
check(verify.verify_validation_scope(scope, scope_fixture) == scope, 'Explicit compilation scope rejected')
for key, bad in (('validationMode', 'full'), ('freshAppleGates', 3), ('deferredAppleGates', 0),
                 ('fullRegressionSuiteExecuted', True)):
    rejects(lambda key=key, bad=bad: verify.verify_validation_scope({**scope, key: bad}, scope_fixture),
            'Misleading compilation scope accepted: ' + key)
    rejects(lambda key=key: verify.verify_validation_scope({k: v for k, v in scope.items() if k != key}, scope_fixture),
            'Missing compilation scope accepted: ' + key)
check(verify.verify_validation_scope({'freshAppleGates': 3}, {'gates': [{}, {}, {}]})['fullRegressionSuiteExecuted'],
      'Original full-suite evidence must stay readable with its original scope')
rejects(lambda: verify.validation_scope({'gates': [], 'validationMode': 'unknown'}), 'Unknown validation mode accepted')

# Exercise the real receipt writer: historical auxiliary metadata must not
# overwrite the current build's validation scope.
from unittest.mock import patch
import tempfile
with tempfile.TemporaryDirectory() as tmp:
    archive = Path(tmp) / 'history.zip'
    with zipfile.ZipFile(archive, 'w') as z:
        z.writestr('auxiliary.json', b'{}')
    fixture = dict(scope_fixture, gates=[], baselineReceipts={},
                   baselineAuxiliaryReceipts={'auxiliary.json': {'sha256': verify.sha(b'{}')}},
                   reusedAppleGates=0, retainedDisposition={}, retainedChangedDependencies={})
    written = {}
    with patch.object(verify, 'contract', return_value=fixture), \
         patch.object(verify, 'prior_archive', return_value=archive), \
         patch.object(verify.common, 'execution', return_value={'source': 'fixture'}), \
         patch.object(verify, 'read', return_value={'execution': {'source': 'fixture'}}), \
         patch.object(verify, 'copy_member', return_value=verify.sha(b'{}')), \
         patch.object(verify, 'BASELINE_EVIDENCE', ()), \
         patch.object(verify, 'write', side_effect=lambda path, value: written.update(value)):
        verify.retain_evidence()
    check(verify.verify_validation_scope(written, fixture)['freshAppleGates'] == 0,
          'Historical auxiliary evidence overwrote the fresh compilation scope')

workflow = (ROOT / '.github/workflows/melonx-core.yml').read_text()
check('verify_dma_core.py run_gates' not in workflow and 'fetch-depth: 1' in workflow,
      'Exhaustive fixtures or all-branch checkout remain in the compilation route')
for marker in ('[melonx-dma-core]', '[melonx-arrays-core]', '[melonx-reads-core]', '[melonx-liveness-core]'):
    check("contains(github.event.head_commit.message, '" + marker + "')" in workflow, 'Missing Core marker: ' + marker)
for phase in ('prepare_dependencies', 'preflight', 'retain_evidence', 'compiled', 'finalize'):
    check(workflow.count('python3 build-utils/melonx/verify_dma_core.py ' + phase + '\n') == 1, 'DMA Core phase not routed: ' + phase)
check(workflow.count('python3 test/melonx_dma_core_contract_test.py\n') == 1, 'Contract test not routed')
check(not re.search(r'python3 build-utils/melonx/verify_(arrays|reads|liveness|performance|guard)_core\.py', workflow),
      'An earlier Core verifier is still routed')
check('python3 test/melonx_runtime_smoke.py --require-performance-diagnostics\n' in workflow, 'Diagnostics smoke not required')
check(workflow.count('name: MeloNX-engine-${{ github.sha }}\n') == 1, 'Artifact name is not build-agnostic')
paths = set(re.findall(r'^    - (\S+)$', workflow.split('workflow_dispatch')[0], re.M))
route_inputs = {'build-utils/melonx/verify_dma_core.py', 'build-utils/melonx/freeze_dma_core.py',
                'build-utils/melonx/dma-core-plan.json', 'build-utils/melonx/dma-core-contract.json',
                'test/melonx_dma_core_contract_test.py', 'build-utils/melonx/adapt_hogwarts_dma_copies.py',
                'test/melonx_hogwarts_dma_copies_test.py', 'build-utils/melonx/arrays-core-pin.json',
                'build-utils/melonx/adapt_bindless_array_deltas.py', 'test/melonx_bindless_array_deltas_test.py',
                'test/melonx_bindless_array_deltas/**', 'test/melonx_binding_data_snapshots_test.py',
                'test/melonx_fragmented_reads_test.py', 'test/melonx_performance_diagnostics_test.py',
                'build-utils/melonx/prepare_embedded.py', 'build-utils/melonx/verify_arrays_core.py',
                'build-utils/melonx/arrays-core-contract.json', 'test/melonx_arrays_core_contract_test.py'}
check(route_inputs <= paths, 'DMA Core inputs do not trigger the route: ' + str(sorted(route_inputs - paths)))

if args.archive:
    before, members, gates, overlays = verify.authenticate_archive(args.archive)
    check(len(before) == 129 and len(members) == 171 and
          {name: len(value) for name, value in overlays.items()} == {'delivered': 171, 'delivered611': 171, 'delivered609': 163, 'ada': 160},
          'Wrong real 614 composition')
    check(len({**gates['receipts'], **gates['retainedReceipts']}) == verify.HISTORICAL_RECEIPTS, 'Wrong real 614 receipts')
    if not args.helpers_only:
        frozen = verify.contract()
        verify.authenticate_archive(args.archive, frozen)
        checks += 1
        with zipfile.ZipFile(args.archive) as archive:
            for name, deps in frozen['retainedChangedDependencies'].items():
                receipt = json.loads(archive.read(name[len(verify.HISTORICAL):]))
                changed = {path: frozen['baselinePreparedMembers'].get(path, frozen['baselineUnadaptedMembers'].get(path))
                           for path in frozen['productionChanges']}
                changed.update({path: frozen['baselinePreparationInputs'][path] for path in frozen['changedPreparationInputs']})
                check(sorted(changed_dependencies(receipt, changed)) == deps, 'Recorded changed dependencies differ: ' + name)
if not args.helpers_only:
    frozen = verify.contract()
    arrays_frozen, pin = verify.arrays_contract()
    check(pin['contractSha256'] == verify.BASELINE['arraysContractSha256'] and pin['artifact'] == verify.BASELINE['artifact'],
          'Baseline is not the pinned arrays Core')
    check(frozen['freshAppleGates'] == verify.FRESH_GATES and
          {gate['name']: gate['control'] for gate in frozen['gates']} == CONTROLS, 'Wrong fresh gate set or control trees')
    covered = set().union(*(set(g['requiredPostimages']) for g in frozen['gates']))
    check(set(frozen['productionChanges']) | set(frozen['productionAdditions']) <= covered, 'Uncovered changed production')
    check(not set(frozen['untouchedFixtureMembers']) & set(frozen['preparedMembers']), 'Duplicate unchanged dependency identity')
    check(frozen['reusedAppleGates'] == sum(v == 'unchanged-scoped-proof-not-reexecuted' for v in frozen['retainedDisposition'].values()), 'Wrong reuse count')
    # Core 703: 84 changed production files (ShaderInfoBuilder.cs joins). Core 725: 85 (the engine journal joins). Core 727: 87.
    # Core 733: 94 (seven of the eight files of the host thread class; SurfaceFlinger.cs was already changed).
    # Core 737: 95 (NpadManager.cs).
    # Core 743: 99 (SyncManager.cs, AutoFlushCounter.cs, StagingBuffer.cs, HelperShader.cs).
    # Core 745: 100 (IGeneralService.cs). Core 747: 101 (AsyncWorkQueue.cs). Core 749 candidate: 102 (PreciseSleepHelper.cs).
    # IPA 736 lots: 105 (AddressSpacePartitioned.cs, FenceHolder.cs, MultiFenceHolder.cs). IPA 740 lot: 107 (Auto.cs,
    # CommandBufferPool.cs). Next lot: 109 (AddressSpacePartition.cs, SemaphoreUpdater.cs).
    # Nextendo online lot: 115 (its six files) and one production addition, src/Ryujinx.HLE/EmbeddedOnline.cs.
    # After IPA 759: 116 (Ryujinx.Library.csproj) and a second addition, src/Ryujinx.Library/RewindBoxRuntimeYield.c.
    # After IPA 767: 117 (Syscall.cs, the game's own break journaled: adapt_guest_break_context).
    # After IPA 771: 118 (ParallelDiskCacheLoader.cs: adapt_shader_load_binary_release).
    CHANGES.update({'src/Ryujinx.Library/EmbeddedAddonSelection.cs', 'src/Ryujinx.Library/GameInfo.cs',
                    'src/Ryujinx.HLE/HOS/Services/Account/Acc/AccountService/IManagerForApplication.cs',
                    'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'})
    from adapt_fifo_channel_retirement import CHANNEL, MEMORY, NV_CHANNEL, PROCESSOR
    from adapt_hogwarts_steady_render import TEXTURE as THREADED_TEXTURE
    CHANGES.update({CHANNEL, MEMORY, NV_CHANNEL, PROCESSOR, THREADED_TEXTURE})
    # After IPA 821: the guest's first thread waits for the loader's start only (adapt_guest_start_during_shader_load),
    # the guest code tables are filled once at the end of the load (adapt_shader_code_table_load).
    CHANGES.update({'src/Ryujinx.HLE/HOS/ArmProcessContext.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionedHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/ShaderCacheHashTable.cs',
                    'src/Ryujinx.Graphics.Gpu/Shader/ComputeShaderCacheHashTable.cs'})
    # Second lot after IPA 821: the JIT arena's three files (adapt_jit_arena_usage_journal) and the disk cache's guest
    # storage (adapt_shader_cache_parallel_read).
    CHANGES.update({'src/Ryujinx.Cpu/LightningJit/Translator.cs', 'src/Ryujinx.Cpu/LightningJit/Cache/DualMappedNoWxCache.cs',
                    'src/Ryujinx.Memory/DualMappedJitAllocator.cs', C826_GUEST_STORAGE})
    # IPA 854 phase 2: the three array set commands, the memory tracker and the texture group handle (156).
    CHANGES.update({'src/Ryujinx.Graphics.Gpu/Image/TextureGroupHandle.cs', 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/ImageArray/ImageArraySetImagesCommand.cs', 'src/Ryujinx.Memory/Tracking/MemoryTracking.cs', 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/TextureArray/TextureArraySetTexturesCommand.cs', 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/TextureArray/TextureArraySetSamplersCommand.cs'})
    # IPA 856 (phase 4): BufferModifiedRangeList.cs (adapt_guest_flush_wait_attribution) (157). IPA 861: PipelineLayoutCache.cs
    # (adapt_descriptor_set_trim) (158). ThreadedHelpers.cs (adapt_render_wake_batching) (159). Campaign 12: Pool.cs
    # (adapt_pool_pages) (160). Option 1: DonatedMemory.cs (adapt_uma_donor_and_diskcache_p20) and VertexBufferUpdater.cs
    # (adapt_clean_correctness_fixes) (162). After IPA 895: PrivateMemoryAllocator.cs (adapt_donor_kernel_zero) (163);
    # CompatLayerHardwareDeviceSession.cs and AudioDeviceSession.cs (adapt_audio_output_reuse) (165);
    # HardwareOpusDecoder.cs (adapt_native_opus) (166); Syncpoint.cs and CounterQueueEvent.cs
    # (adapt_gpu_residual_allocations) (168); IndexBufferState.cs (adapt_index_draw_range) (169);
    # Ryujinx.Graphics.Gpu/Memory/BufferManager.cs (adapt_descriptor_cache_image_pools_and_gpu_paths) (170);
    # Ryujinx.Graphics.Vulkan/SamplerHolder.cs (adapt_inline_helper_and_sampler_leases) (171);
    # Ryujinx.Graphics.Texture/OffsetCalculator.cs (adapt_buffer_array_handles_dma_simd_and_fence_mask) (172);
    # Ryujinx.Graphics.Gpu/Image/PoolCache.cs
    # (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths) (173);
    # ThreadedPipeline.cs, BufferMap.cs, BufferUsageBitmap.cs, VertexBufferState.cs and RenderPassCacheKey.cs
    # (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks) (178);
    # CircularSpanPool.cs, NsoExecutable.cs and IFile.cs (adapt_native_loh_image_pools_and_ram_trims) (181);
    # MemoryBlock.cs, IVirtualMemoryManager.cs, RegionHandle.cs, MultiRegionHandle.cs, MemoryManagerHostTracked.cs,
    # CreateHostBufferCommand.cs, ConstantBufferUpdater.cs and HostMemoryAllocator.cs
    # (adapt_unified_memory_zero_copy) (189);
    # MemoryStreamManager.cs (adapt_shader_lookup_loh_pool_and_hot_allocs) (190);
    # 10 Ryujinx.Graphics.Shader upstream files + BindlessElimination.cs (adapt_nxnative_hogwarts_shader_fixes) (201);
    # RenderPassHolder.cs (adapt_lazy_loadop_clear_and_tbdr_pass_reuse) (202);
    # DiskCacheCommon.cs (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io) (203);
    # CachedShaderBindings.cs and ShaderProgramInfo.cs (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims) (205);
    # IExecutable.cs, KipExecutable.cs, NroExecutable.cs, FileSystemExtensions.cs and ProcessLoader.cs
    # (adapt_lifecycle_pause_ram_stability_and_unified_retention) (210);
    # BufferedQuery.cs and CounterQueue.cs (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable) (212);
    # HorizonStatic.cs and PrepoService.cs (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable) (214);
    # TextureBuffer.cs and SyncMap.cs (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap) (216).
    # LightningJit ARM64 quasi-native Option 1 (adapt_lightningjit_arm64_quasinative) (+17 files -> 233).
    # HostMemoryBudget.cs (adapt_memory_budget_cache_and_array_lru) (+1 file -> 234).
    check(set(frozen["productionChanges"]) == CHANGES and len(CHANGES) == 234 and
          set(frozen["productionAdditions"]) == {C768_ONLINE_ADDITION, C770_RUNTIME_YIELD_ADDITION, 'src/Ryujinx.Horizon/EmbeddedDeliveryCache.cs', 'src/Ryujinx.HLE/EmbeddedCheatReport.cs',
              'src/Ryujinx.Library/EmbeddedNsz.cs', 'src/Ryujinx.Graphics.Gpu/EmbeddedShaderMetadataReader.cs',
              'src/Ryujinx.Library/Metal/MetalBuffer.cs', 'src/Ryujinx.Library/Metal/MetalCapabilities.cs',
              'src/Ryujinx.Library/Metal/MetalCounterEvent.cs', 'src/Ryujinx.Library/Metal/MetalFormatTable.cs',
              'src/Ryujinx.Library/Metal/MetalMemoryAllocator.cs', 'src/Ryujinx.Library/Metal/MetalPipeline.cs',
              'src/Ryujinx.Library/Metal/MetalRenderer.cs', 'src/Ryujinx.Library/Metal/MetalRendererFoundation.cs',
              'src/Ryujinx.Library/Metal/MetalResourceArrays.cs', 'src/Ryujinx.Library/Metal/MetalRhiNative.cs',
              'src/Ryujinx.Library/Metal/MetalSampler.cs', 'src/Ryujinx.Library/Metal/MetalShaderProgram.cs',
              'src/Ryujinx.Library/Metal/MetalTexture.cs', 'src/Ryujinx.Library/Metal/MetalWindow.cs'}, "Unexpected production scope")
    check(set(frozen['addedPreparationInputs']) == {'build-utils/melonx/adapt_hogwarts_dma_copies.py',
                                                     'build-utils/melonx/adapt_host_qos_pipeline_budget.py',
                                                     'build-utils/melonx/adapt_queued_syncpoints.py',
                                                     'build-utils/melonx/adapt_pipeline_warmup_parity.py',
                                                     'build-utils/melonx/adapt_device_short_trim.py',
                                                     'build-utils/melonx/adapt_moltenvk_barrier_ordering.py',
                                                     'build-utils/melonx/adapt_descriptor_scratch_all_titles.py',
                                                     'build-utils/melonx/adapt_readback_occupied_attribution.py',
                                                     'build-utils/melonx/adapt_pipeline_miss_context.py',
                                                     'build-utils/melonx/adapt_readback_receivers.py',
                                                     'build-utils/melonx/adapt_present_source_attribution.py',
                                                     'build-utils/melonx/adapt_teardown_compile_cancel.py',
                                                     'build-utils/melonx/adapt_pause_guest_threads.py',
                                                     'build-utils/melonx/adapt_teardown_phase_marks.py',
                                                     'build-utils/melonx/adapt_binder_teardown.py',
                                                     'build-utils/melonx/adapt_artifact_counters.py',
                                                     'build-utils/melonx/adapt_array_rebuild_allocations.py',
                                                     'build-utils/melonx/adapt_present_pacing.py',
                                                     'build-utils/melonx/adapt_present_drawable_residency.py',
                                                     'build-utils/melonx/adapt_present_pacer_fixes.py',
                                                     'build-utils/melonx/adapt_shader_save_poll.py',
                                                     'build-utils/melonx/adapt_warmup_key_parity.py',
                                                     'build-utils/melonx/adapt_setprogram_warmup.py',
                                                     'build-utils/melonx/adapt_teardown_cache.py',
                                                     'build-utils/melonx/adapt_forced_syncpoint_wait.py',
                                                     'build-utils/melonx/adapt_session_retention.py',
                                                     'build-utils/melonx/adapt_memory_inventory.py',
                                                     'build-utils/melonx/adapt_guest_fault_context.py',
                                                     'build-utils/melonx/adapt_host_warning_trim.py',
                                                     'build-utils/melonx/adapt_safe_point_compaction.py',
                                                     'build-utils/melonx/adapt_cold_texture_release.py',
                                                     'build-utils/melonx/adapt_bindless_retention.py',
                                                     'build-utils/melonx/adapt_moltenvk_stage_ordering.py',
                                                     'build-utils/melonx/adapt_buffer_array_barriers.py',
                                                     'build-utils/melonx/adapt_hogwarts_precise_math.py',
                                                     'build-utils/melonx/adapt_shader_save_journal.py',
                                                     'build-utils/melonx/adapt_nan_scrub.py',
                                                     'build-utils/melonx/adapt_main_cache_checkpoint.py',
                                                     'build-utils/melonx/adapt_checkpoint_side_cache.py',
                                                     'build-utils/melonx/adapt_evicted_buffer_recreate.py',
                                                     'build-utils/melonx/adapt_audio_start_deferred.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_room.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_persist.py',
                                                     'build-utils/melonx/adapt_pipeline_build_journal.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_growth.py',
                                                     'build-utils/melonx/adapt_occupied_readback_buffers.py',
                                                     'build-utils/melonx/adapt_async_regenerated_targets.py',
                                                     'build-utils/melonx/adapt_released_texture_flush.py',
                                                     'build-utils/melonx/adapt_pipeline_failure_identity.py',
                                                     'build-utils/melonx/adapt_worker_main_cache_lookup.py',
                                                     'build-utils/melonx/adapt_compute_switch_bindings.py',
                                                     'build-utils/melonx/adapt_bgc_keepalive.py',
                                                     'build-utils/melonx/adapt_array_delta_invalidated.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_background.py',
                                                     'build-utils/melonx/adapt_sync_wait_attribution.py',
                                                     'build-utils/melonx/adapt_synced_buffer_reads.py',
                                                     'build-utils/melonx/adapt_layout_used_types.py',
                                                     'build-utils/melonx/adapt_same_program_descriptors.py',
                                                     'build-utils/melonx/adapt_retention_chain.py',
                                                     'build-utils/melonx/adapt_short_cache_reuse.py',
                                                     'build-utils/melonx/adapt_pipeline_variant_replay.py',
                                                     'build-utils/melonx/adapt_pipeline_snapshot_retire.py',
                                                     'build-utils/melonx/adapt_extra_set_binds.py',
                                                     'build-utils/melonx/adapt_array_reference_deltas.py',
                                                     'build-utils/melonx/adapt_worker_library_share.py',
                                                     'build-utils/melonx/adapt_bgc_fragmentation_guard.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_mapped_data.py',
                                                     'build-utils/melonx/adapt_gc_keepalive_dormant.py',
                                                     'build-utils/melonx/adapt_gc_pause_journal.py',
                                                     'build-utils/melonx/adapt_extra_array_dirty.py',
                                                     'build-utils/melonx/adapt_array_barrier_epoch.py',
                                                     'build-utils/melonx/adapt_variant_replay_all.py',
                                                     'build-utils/melonx/adapt_pause_checkpoint_growth.py',
                                                     'build-utils/melonx/adapt_vulkan_memory_journal.py',
                                                     'build-utils/melonx/adapt_pipeline_cache_compact.py',
                                                     'build-utils/melonx/adapt_cold_buffer_trim.py',
                                                     'build-utils/melonx/adapt_host_thread_class.py',
                                                     'build-utils/melonx/adapt_remap_sweep_range.py',
                                                     'build-utils/melonx/adapt_npad_config_snapshot.py',
                                                     'build-utils/melonx/adapt_playtime_warmup_all_titles.py',
                                                     'build-utils/melonx/adapt_array_storage_counts.py',
                                                     'build-utils/melonx/adapt_submit_causes.py',
                                                     'build-utils/melonx/adapt_build_journal_load_wait.py',
                                                     'build-utils/melonx/adapt_nifm_network_watch.py',
                                                     'build-utils/melonx/adapt_paced_strict_syncs.py',
                                                     'build-utils/melonx/adapt_sibling_pipelines.py',
                                                     'build-utils/melonx/adapt_array_sync_epochs.py',
                                                     'build-utils/melonx/adapt_collection_class.py',
                                                     'build-utils/melonx/adapt_stall_compaction.py',
                                                     'build-utils/melonx/adapt_wait_spin_bound.py',
                                                     'build-utils/melonx/adapt_darwin_timed_waits.py',
                                                     'build-utils/melonx/adapt_timer_earliest_wake.py',
                                                     'build-utils/melonx/adapt_keepalive_memory_hold.py',
                                                     'build-utils/melonx/adapt_buffer_last_hit.py',
                                                     'build-utils/melonx/adapt_partition_snapshot.py',
                                                     'build-utils/melonx/adapt_array_dirty_log.py',
                                                     'build-utils/melonx/adapt_fence_status.py',
                                                     'build-utils/melonx/adapt_command_buffer_ownership.py',
                                                     'build-utils/melonx/adapt_signalled_fence_release.py',
                                                     'build-utils/melonx/adapt_buffer_hit_sets.py',
                                                     'build-utils/melonx/adapt_array_log_membership.py',
                                                     'build-utils/melonx/adapt_partition_dispose_order.py',
                                                     'build-utils/melonx/adapt_keepalive_hold_off.py',
                                                     'build-utils/melonx/adapt_darwin_spin_yield.py',
                                                     'build-utils/melonx/adapt_pool_slot_copy.py',
                                                     # Next lot.
                                                     'build-utils/melonx/adapt_texture_play_clock.py',
                                                     'build-utils/melonx/adapt_private_span_snapshot.py',
                                                     'build-utils/melonx/adapt_query_prereset.py',
                                                     'build-utils/melonx/adapt_merged_buffer_order.py',
                                                     'build-utils/melonx/adapt_queued_3d_syncpoints.py',
                                                     # IPA 740 compute freeze.
                                                     'build-utils/melonx/adapt_compute_warmup_demand.py',
                                                     # Variant journal lot.
                                                     'build-utils/melonx/adapt_variant_journal_room.py',
                                                     'build-utils/melonx/adapt_queued_variant_record.py',
                                                     # Lot after IPA 748-751, plan 748 rank 16.
                                                     'build-utils/melonx/adapt_private_span_lazy.py',
                                                     # Lot after IPA 748-751, plan 748 ranks 17 and 14.
                                                     'build-utils/melonx/adapt_pinned_command_queue.py',
                                                     'build-utils/melonx/adapt_array_membership_filter.py',
                                                     'build-utils/melonx/adapt_render_command_clock.py',
                                                     # Lot after IPA 748-751, plan 748 rank 18.
                                                     'build-utils/melonx/adapt_replay_integer_mask.py',
                                                     # Lot after IPA 748-751, plan 748 ranks 2, 7, 10 and 11.
                                                     'build-utils/melonx/adapt_keepalive_after_ephemeral.py',
                                                     'build-utils/melonx/adapt_stall_compaction_drain_guard.py',
                                                     'build-utils/melonx/adapt_pacer_margin_decay.py',
                                                     'build-utils/melonx/adapt_device_critical_trim.py',
                                                     # Nextendo online lot: its adapter and the engine class it adds.
                                                     'build-utils/melonx/adapt_nextendo_online.py',
                                                     'native/melonx/EmbeddedOnline.cs',
                                                     # After IPA 759: the Core's own sched_yield.
                                                     'build-utils/melonx/adapt_runtime_yield.py',
                                                     # After IPA 760: the draw's wait for a compile, and the mirror copy journal.
                                                     'build-utils/melonx/adapt_draw_wait_lanes.py',
                                                     'build-utils/melonx/adapt_mirror_copy_journal.py',
                                                     # After IPA 764: the texture array barrier members, the command buffer release
                                                     # passes, the empty worker snapshot, the bindless array walk size.
                                                     'build-utils/melonx/adapt_array_attachment_members.py',
                                                     'build-utils/melonx/adapt_release_passes.py',
                                                     'build-utils/melonx/adapt_empty_worker_snapshot.py',
                                                     'build-utils/melonx/adapt_array_walk_size.py',
                                                     # After IPA 767: the large object heap compaction request.
                                                     'build-utils/melonx/adapt_loh_compaction_request.py',
                                                     # After IPA 767: the game's own break in the Core journal.
                                                     'build-utils/melonx/adapt_guest_break_context.py',
                                                     # After IPA 771: the shader cache load keeps no host code of cached programs.
                                                     'build-utils/melonx/adapt_shader_load_binary_release.py',
                                                     'build-utils/melonx/adapt_streaming_memory.py',
                                                     'build-utils/melonx/adapt_nextendo_data.py',
                                                     'build-utils/melonx/adapt_buffer_mirror_windows.py',
                                                     'build-utils/melonx/adapt_descriptor_pool_lifetime.py',
                                                     'build-utils/melonx/adapt_descriptor_and_block_usage.py',
                                                     'build-utils/melonx/adapt_cached_shader_stages.py',
                                                     'build-utils/melonx/adapt_cheat_report.py',
                                                     'native/melonx/EmbeddedCheatReport.cs',
                                                     'native/melonx/EmbeddedDeliveryCache.cs',
                                                     'native/melonx/EmbeddedShaderMetadataReader.cs', 'native/melonx/EmbeddedNsz.cs',
                                                     'build-utils/melonx/adapt_account_cache_import.py',
                                                     'build-utils/melonx/adapt_xci_update_identity.py',
                                                     'build-utils/melonx/adapt_hogwarts_frame_budget.py',
                                                     'build-utils/melonx/adapt_fifo_channel_retirement.py',
                                                     'build-utils/melonx/adapt_hogwarts_steady_render.py',
                                                     'build-utils/melonx/adapt_hogwarts_pipeline_replay.py',
                                                     # After IPA 820: the close and the session retention.
                                                     'build-utils/melonx/adapt_guest_stop_compile_cancel.py',
                                                     'build-utils/melonx/adapt_deferred_release_roots.py',
                                                     # After IPA 821: stutter and launch time.
                                                     'build-utils/melonx/adapt_render_thread_compile_relief.py',
                                                     'build-utils/melonx/adapt_guest_start_during_shader_load.py',
                                                     'build-utils/melonx/adapt_shader_code_table_load.py',
                                                     # Second lot after IPA 821: collection pauses, launch, variant journal.
                                                     'build-utils/melonx/adapt_variant_journal_capacity.py',
                                                     'build-utils/melonx/adapt_jit_arena_usage_journal.py',
                                                     'build-utils/melonx/adapt_bgc_suspension_pending.py',
                                                     'build-utils/melonx/adapt_shader_cache_parallel_read.py',
                                                     'build-utils/melonx/adapt_descriptor_pool_capacity.py',
                                                     'build-utils/melonx/adapt_pipeline_probe_contention.py',
                                                     'build-utils/melonx/adapt_hogwarts_steady_path.py',
                                                     'build-utils/melonx/adapt_cache_fence_efficiency.py',
                                                     'build-utils/melonx/adapt_restore_hogwarts_warmup.py',
                                                     'build-utils/melonx/adapt_hogwarts_853_stability.py',
                                                     # IPA 854: replay of drawn programs, audio catch-up bounds.
                                                     'build-utils/melonx/adapt_replay_active_programs.py',
                                                     'build-utils/melonx/adapt_audio_catchup_bounds.py',
                                                     # IPA 854 phase 2: delta run slabs, tracking delegates, replay accounting,
                                                     # the experimental second compile worker.
                                                     'build-utils/melonx/adapt_array_snapshot_classes.py',
                                                     'build-utils/melonx/adapt_tracking_delegates.py',
                                                     'build-utils/melonx/adapt_replay_budget_accounting.py',
                                                     'build-utils/melonx/adapt_adaptive_compile_worker.py',
                                                     # IPA 855: attribution of the texture flushes the GPU thread waits for
                                                     # (adapt_readback_fence_queue, delivered with it, withdrawn on IPA 856).
                                                     'build-utils/melonx/adapt_gpu_flush_attribution.py',
                                                     # IPA 856: attribution of the waits made before reading back what the
                                                     # GPU wrote (buffers and textures, per thread; page sharing).
                                                     'build-utils/melonx/adapt_guest_flush_wait_attribution.py',
                                                     # IPA 856 (phase 5): the demand thread waits for a busy main pipeline
                                                     # cache lock instead of compiling again what main holds.
                                                     'build-utils/melonx/adapt_demand_main_lock_wait.py',
                                                     # IPA 857: the host render and GPU threads take a Mach time constraint
                                                     # at Nominal or Fair (Hogwarts Legacy).
                                                     'build-utils/melonx/adapt_host_frame_constraint.py',
                                                     # IPA 857: a command buffer holds one lease per texture array instead
                                                     # of a reference to each distinct view (Hogwarts Legacy).
                                                     'build-utils/melonx/adapt_array_reference_leases.py',
                                                     # IPA 858: cull, front face, depth and stencil test as dynamic states,
                                                     # and the compile a draw waits for runs next (Hogwarts Legacy).
                                                     'build-utils/melonx/adapt_extended_dynamic_state.py',
                                                     'build-utils/melonx/adapt_draw_wait_priority.py',
                                                     # IPA 858: the guest flush wait line tells reads from writes (every
                                                     # title, diagnostics only).
                                                     'build-utils/melonx/adapt_guest_flush_access_kind.py',
                                                     # IPA 861: cached descriptor sets trimmed (every title), the queue at
                                                     # high global priority (every title), the released threads' priority
                                                     # (Hogwarts Legacy).
                                                     'build-utils/melonx/adapt_descriptor_set_trim.py',
                                                     'build-utils/melonx/adapt_queue_global_priority.py',
                                                     'build-utils/melonx/adapt_constraint_release_priority.py',
                                                     # IPA 861 campaign 2: bindless array re-sends (every title), the first
                                                     # descriptor pool sized for eight sets (every title on MoltenVK),
                                                     # render-thread wakes per batch of commands (every title).
                                                     'build-utils/melonx/adapt_array_bind_dedup.py',
                                                     'build-utils/melonx/adapt_descriptor_first_pool.py',
                                                     'build-utils/melonx/adapt_render_wake_batching.py',
                                                     # IPA 866 campaign 3: GetMappedSize one second-level
                                                     # table at a time (every title).
                                                     'build-utils/melonx/adapt_mapped_size_scan.py',
                                                     # Phase 10: the host frame constraint held while the GPU
                                                     # thread is saturated (every title), and the game's waits by
                                                     # cause (every title, diagnostics only).
                                                     'build-utils/melonx/adapt_host_constraint_adaptive.py',
                                                     'build-utils/melonx/adapt_guest_wait_attribution.py',
                                                     # Phase 11: the bindless arrays' delta state in pages
                                                     # (every title).
                                                     'build-utils/melonx/adapt_bindless_delta_pages.py',
                                                     # Phase 11: the texture pools' id occupancy (diagnostics only)
                                                     'build-utils/melonx/adapt_pool_id_occupancy.py',
                                                     # Campaign 12: the texture and sampler pools' items and descriptor copies in pages (every title)
                                                     'build-utils/melonx/adapt_pool_pages.py',
                                                     # Option 1 clean reset on Phase 12 (f32131dc1): UMA RAM Donor + DiskCache LOH,
                                                     # SOH TextureArray/ImageArray pagination, and 5 standalone correctness fixes.
                                                     'build-utils/melonx/adapt_uma_donor_and_diskcache_p20.py',
                                                     'build-utils/melonx/adapt_paged_texture_array.py',
                                                     'build-utils/melonx/adapt_paged_image_array.py',
                                                     'build-utils/melonx/adapt_clean_correctness_fixes.py',
                                                     # After IPA 895: freed donated guest memory zeroed by the
                                                     # kernel (every title).
                                                     'build-utils/melonx/adapt_donor_kernel_zero.py',
                                                     # After IPA 895: small Vulkan buffers share blocks of mapped
                                                     # memory (every title).
                                                     'build-utils/melonx/adapt_small_buffer_pools.py',
                                                     # After IPA 895: a layout's command buffer slots share their
                                                     # free descriptor sets (every title).
                                                     'build-utils/melonx/adapt_descriptor_set_sharing.py',
                                                     # After IPA 895: fewer host wake-ups and kernel lock holds
                                                     # (every title).
                                                     'build-utils/melonx/adapt_apple_period_waits.py',
                                                     'build-utils/melonx/adapt_kernel_schedule_path.py',
                                                     # After IPA 895: the collector's thread kept by its flag, no
                                                     # background gen2 requested by the keep-alive (every title).
                                                     'build-utils/melonx/adapt_bgc_thread_kept.py',
                                                     'build-utils/melonx/adapt_keepalive_no_collection.py',
                                                     # After IPA 895: pending mirror ranges no command buffer uses
                                                     # any more go to the buffer itself (every title).
                                                     'build-utils/melonx/adapt_mirror_settle.py',
                                                     # After IPA 895: a write to a vertex buffer bound by handle
                                                     # rebinds it (every title).
                                                     'build-utils/melonx/adapt_vertex_handle_rebind.py',
                                                     # After IPA 895: a set written with the same bytes in the
                                                     # command buffer recording is bound again (every title).
                                                     'build-utils/melonx/adapt_descriptor_set_reuse.py',
                                                     # After IPA 895: the audio output reuses its converted
                                                     # samples and snapshots (every title).
                                                     'build-utils/melonx/adapt_audio_output_reuse.py',
                                                     # After IPA 895: small pooled arrays of a pooled length are kept
                                                     # as spares (every title).
                                                     'build-utils/melonx/adapt_small_array_spares.py',
                                                     # After IPA 895: the hardware Opus service decodes with libopus
                                                     # compiled into the Core (every title).
                                                     'build-utils/melonx/adapt_native_opus.py',
                                                     # After IPA 895: counter reports, the cached shader code check and
                                                     # syncpoint increments without per-call allocations (every title).
                                                     'build-utils/melonx/adapt_gpu_residual_allocations.py',
                                                     # After IPA 895: an indexed draw binds only the indices it draws
                                                     # (every title).
                                                     'build-utils/melonx/adapt_index_draw_range.py',
                                                     # After IPA 895: every free occlusion query of the pool is reset
                                                     # ahead (every title with occlusion queries).
                                                     'build-utils/melonx/adapt_query_prereset_pool.py',
                                                     # After IPA 898 (lot 15): paged SOH mirror pending data,
                                                     # incremental texture-array attachments, compute binding
                                                     # persistence, and pass-preserving buffer ops (every title).
                                                     'build-utils/melonx/adapt_mirror_pages_and_pass_paths.py',
                                                     # IPA 898 lot 16: associative descriptor cache, small compressed
                                                     # image pools on iOS, precise semaphore tracking, pooled CB reads,
                                                     # and targeted compute buffer dirtying (every title).
                                                     'build-utils/melonx/adapt_descriptor_cache_image_pools_and_gpu_paths.py',
                                                     # IPA 898 lot 17: inline HelperShader Blit/Clear and leased
                                                     # TextureArray samplers (every title).
                                                     'build-utils/melonx/adapt_inline_helper_and_sampler_leases.py',
                                                     # IPA 898 lot 18: handle-only buffer-array cache, SIMD block-linear
                                                     # DMA copy + full-overwrite ReadInto elision, and bitmask fence
                                                     # wait (every title).
                                                     'build-utils/melonx/adapt_buffer_array_handles_dma_simd_and_fence_mask.py',
                                                     # IPA 899 lot 19: PoolCache Touch + pool retention, content-addressed
                                                     # + incremental buffer-array cache & tight TextureArray SetRange, and
                                                     # O(1) 2-way descriptor cache + Reserve<T> + CmdBindDescriptorSets
                                                     # dedup (every title).
                                                     'build-utils/melonx/adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths.py',
                                                     # IPA 899 lot 20: full render-target reuse, zero-alloc
                                                     # RenderPassCacheKey, GPU BufferManager dirty checks + active VB
                                                     # slice, ThreadedPipeline UBO/SSBO delta filter, BufferMap Null fast
                                                     # paths, in-place VertexBufferState reuse, and bitmask/shift
                                                     # BufferUsageBitmap (every title).
                                                     'build-utils/melonx/adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks.py',
                                                     # IPA 899 lot 21: off-LOH NativeMemory MemoryOwner/CircularSpanPool,
                                                     # zero-LOH NSO RO scan, pooled IFile.Write, iOS 2 MiB image pools &
                                                     # 128 KiB buffer pools, 8 MiB texture staging, 1 MiB flush cap,
                                                     # descriptor peak decay & idle manual DS cleanup, BufferCache cold
                                                     # & read-only MultiRangeBuffer trim, GpuContext escalation, and
                                                     # LightningJit _oldFuncs guard (every title).
                                                     'build-utils/melonx/adapt_native_loh_image_pools_and_ram_trims.py',
                                                     # IPA 899 lot 22: true UMA zero-copy unified memory on Apple
                                                     # Silicon / MoltenVK v1.4.2+ (live-probed host import, unified GPU
                                                     # buffers with pinning & write-pre-action demotion, zero-copy
                                                     # texture uploads, smaller iOS staging rings, extended MTLHeap
                                                     # placement pools; every title).
                                                     'build-utils/melonx/adapt_unified_memory_zero_copy.py',
                                                     # IPA 900 lot 23 (mid-commit unified rebind fix, fallback/tracking
                                                     # hardening, universal policy promotion; every title).
                                                     'build-utils/melonx/adapt_unified_rebind_and_universal_policies.py',
                                                     # IPA 900 lot 24 (zero-alloc ShaderLookup + specialization MRU,
                                                     # bounded 64 KiB SOH MemoryStreamManager, TBDR draw auto-flush,
                                                     # idle BufferHolder fence check, stackalloc GPFifo & Syscall).
                                                     'build-utils/melonx/adapt_shader_lookup_loh_pool_and_hot_allocs.py',
                                                     # Lot 25 (Hogwarts Legacy / Apple Silicon shader fixes adapted
                                                     # from seedds/nxnative MIT: SampleMask SAM/RAM, spilled bindless
                                                     # local handles, c[1] GlobalToStorage, FP32 .FMZ/.FTZ, NMin/NMax/
                                                     # NClamp, EarlyZ guard, CodeGenVersion bump).
                                                     'build-utils/melonx/adapt_nxnative_hogwarts_shader_fixes.py',
                                                     # Lot 26 (native TBDR AttachmentLoadOp.Clear / MTLLoadActionClear
                                                     # lazy-clear folding + pass preservation across SetBufferData/
                                                     # ClearBuffer/CopyBuffer/BeginQuery; inspired by seedds/nxnative MIT).
                                                     'build-utils/melonx/adapt_lazy_loadop_clear_and_tbdr_pass_reuse.py',
                                                     # Lot 27 (SampleMask NRE fix, ImageStore spilled handles, remove
                                                     # .FMZ/.FTZ IR bloat, compute draw-wait priority, SkippableDrawWait
                                                     # trim, lock-free CheckProgramLink + Vulkan cache load & workers).
                                                     'build-utils/melonx/adapt_shader_fixes_lean_compute_priority_and_launch_speed.py',
                                                     # Lot 28 (MoltenVK canonical vertex input keys, inline Auto<T>.Get
                                                     # fast path, reusable GPU BufferManager/BufferCache scratch).
                                                     'build-utils/melonx/adapt_vertex_canonical_key_inline_auto_and_gpu_allocs.py',
                                                     # Lot 29 (lazy secondary Vulkan TextureViews, 1.5 MiB compressed
                                                     # iOS image placement pool, BufferHolder/MultiFenceHolder/
                                                     # BufferUsageBitmap hot paths, 64 KiB DiskCacheCommon I/O,
                                                     # O(N log N) ParallelDiskCacheLoader).
                                                     'build-utils/melonx/adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io.py',
                                                     # Lot 30 (lean ShaderSpecializationState, ReadOnlyCollection.Empty
                                                     # in ShaderProgramInfo, zero-LINQ CachedShaderBindings, lazy Buffer
                                                     # Lock/delegates, lazy Texture._views).
                                                     'build-utils/melonx/adapt_shader_spec_lean_bindings_and_buffer_alloc_trims.py',
                                                     # Lot 31 (inline single-slot Texture._poolOwners, active-stage
                                                     # bitmasks in TextureBindingsManager, inlined BufferCache hit/range
                                                     # lookups and TextureView usage hot paths).
                                                     'build-utils/melonx/adapt_inline_texture_binding_buffer_hits_and_inline_pool_owner.py',
                                                     # Lot 32 (inline 3-slot RegionHandle + lazy Lock, zero-LINQ
                                                     # MultiRegionHandle, lazy TextureCache/TextureGroup/
                                                     # TextureGroupHandle lists, 256 MiB unified buffer cap,
                                                     # lazy BufferHolder._flushLock, empty ShaderInfoBuilder sets).
                                                     'build-utils/melonx/adapt_inline_region_handles_lazy_texture_group_and_unified_cap.py',
                                                     # Lot 33 (Axis A3 pause GPU drain + idle input loop, Axis B1
                                                     # 30 s escalation trim removal, Axis B2 thresholded unified
                                                     # buffer demotion + UBO redundancy skip, Axis B3 512 KiB image
                                                     # pool cap + pressure-aware pooled free ceiling, Axis B4
                                                     # off-LOH NativeMemory NsoExecutable).
                                                     'build-utils/melonx/adapt_lifecycle_pause_ram_stability_and_unified_retention.py',
                                                     # Lot 34 (Axis C1 SPIR-V vertex-input location mask pruning,
                                                     # Axis C2 graphics queue wrapper promotion, Axis C3 unblock
                                                     # replays & ShareWithMain + HighWarmupBurst=1, Axis C4 100 ms
                                                     # worker main-lock retry, Axis C5 ProgramQueue=32 +
                                                     # PeekLinkStatus launch, Axis B5 off-LOH UploadPendingData).
                                                     'build-utils/melonx/adapt_vertex_attr_mask_replay_priority_and_cache_launch.py',
                                                     # Lot 35 (Axis D1 MoltenVK aligned VB fast path, Axis D2
                                                     # deferred compute EndRenderPass + 256 KiB mirror cap,
                                                     # Axis D3 cross-CB persistent Sets 1/2/3 with epoch/trim,
                                                     # Axis D4 prefix-compatible pipeline layout set retention,
                                                     # Axis D5 same-view texture/image fast path & skip GC write
                                                     # barriers, Axis D6 StrictSyncPacer forced-submit update,
                                                     # Axis E1 thermal throttle for speculative pipeline compiles).
                                                     'build-utils/melonx/adapt_descriptor_persistence_aligned_vb_and_sync_pacing.py',
                                                     # Lot 36 (Axis C6 concurrent MainCache Flags=0 + ReaderWriterLockSlim,
                                                     # Axis C7 detached play-time SetProgram warm-up & compute promotion,
                                                     # Axis C8 non-blocking PeekLinkStatus disk-cache validation drain,
                                                     # Axis D7 64-bucket handle-hashed DescriptorResourceEpoch seqlock ring
                                                     # + 32-set rollover descriptor pools, Axis D8 query-safe inline
                                                     # HelperShader Clear/Blit, Axis B6 VulkanRenderer/HostMemoryAllocator
                                                     # teardown ordering, Axis B8 128 MiB LOH CompactOnce threshold).
                                                     'build-utils/melonx/adapt_concurrent_main_cache_setprogram_epoch_and_teardown.py',
                                                     # Lot 37 (Axis D9 CounterQueue _lock fix + 256 pool + idempotent
                                                     # PoolReset + opportunistic pass-end pre-reset, Axis D10 4 ms TBDR
                                                     # attachment auto-flush pacing, Axis B9 ArrayPool<byte>.Shared
                                                     # Vulkan hostCode pooling, Axis C9 parallel stage IdCache AddRange).
                                                     'build-utils/melonx/adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable.py',
                                                     # Lot 38 (Axis D11 exact-handle 4096-entry block-indexed
                                                     # DescriptorResourceEpoch, Axis D12 non-mirrored Set 0 Uniform
                                                     # persistence + expanded PersistentSetSlotCapacity, Axis C10/C11
                                                     # universal guarded 2nd compile worker + 2-thread Normal _shaderQueue
                                                     # + 64-slot window, Axis D13 CounterQueue 384 pool + batch-32 growth
                                                     # + accurate unreset scan, Axis B10 load-scoped HostCodePool).
                                                     'build-utils/melonx/adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries.py',
                                                     # Lot 39 (Axis C12 opt-in 2nd compile worker, Axis C13 cached
                                                     # compute below replays + PrebuildBurst=8, Axis C14 250 ms
                                                     # post-demand cooldown + <=8% low-RAM speculative pause, Axis D14
                                                     # severe-only descriptor trim hysteresis, Axis D15 32 KiB SOH
                                                     # PersistentSetSlotCapacity + uniform/storage local handle cache,
                                                     # Axis B11 O(1) BindlessArrayMembershipCount eliminating 1 Hz walk).
                                                     'build-utils/melonx/adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync.py',
                                                     # Lot 40 (Axis C15 unblock _shaderQueue & replays + <=3%/<768 MiB
                                                     # severe-only _pipelineQueue low-RAM pause, Axis C16 size-scaled
                                                     # main cache checkpoints, Axis B12 per-set PersistentSetSlotCapacity
                                                     # + <=8 KiB WrittenSetSlotCapacity + lazy Data + streaming Uniform
                                                     # bypass, Axis D16 inlined QueueWriteToReadBarrier hot check).
                                                     'build-utils/melonx/adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath.py',
                                                     # Lot 41 (Axis C17 prebuild promotion of recorded initial warm-ups,
                                                     # Axis D18 zero-sleep SkippableDrawWait, Axis B13 <=3%/<768 MiB
                                                     # severePressure & paced active _slotPeak decay, Axis D17 lazy
                                                     # WrittenSetCache.Data & adaptive streaming Uniform Set 0 bypass).
                                                     'build-utils/melonx/adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass.py',
                                                     # Lot 42 (Axis A1 safe unified buffer demotion on unmapped VA,
                                                     # Axis C18/B14 inline pre-compiled SPIR-V + HostCodePool=32,
                                                     # Axis B15/C19 flat-chained PartitionHashTable<T>, Axis D19
                                                     # HorizonStatic/PrepoService PlayReport stderr/thread trim).
                                                     'build-utils/melonx/adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable.py',
                                                     # Lot 43 (Axis C20/B16 lazy deduplicated DescriptorSetTemplate,
                                                     # Axis C21 3 read-ahead threads & Window=16, Axis D20/C22 4-way
                                                     # PersistentSetCache + lazy ComputeBucketMask + direct streaming
                                                     # Uniform + SetProgram fast path, Axis D21 VertexBufferUpdater
                                                     # bind elision, Axis D22 page-hoisted TextureArray.SetRange).
                                                     'build-utils/melonx/adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead.py',
                                                     # Lot 44 (Axis D23 compact Set 2 TextureArray keying,
                                                     # Axis D24/B17 cross-CB working-set trim + 2-hit Set 0 admission
                                                     # + <=128/<=512 pools, Axis D25 lazy Rebind + O(1) mirror bounds,
                                                     # Axis D26 TextureBuffer view cache + StorageVersion elision,
                                                     # Axis D27 multi-segment Set 0 stackalloc + waiter-gated SyncMap).
                                                     'build-utils/melonx/adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap.py',
                                                     # Lot 45 (P0 split BufferView version, Axis B18 dynamic
                                                     # PersistentSetCache + adaptive rollover pools + 25s idle trim,
                                                     # Axis D28 UsedMask O(1) elision + stage-only no-dirty,
                                                     # Axis D29 same-array stage fast path + PipelineBase state elision).
                                                     'build-utils/melonx/adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision.py',
                                                     # Lot 46 (Seg 19 / IPA 912: Axis B19 pool restore + Set 1/2
                                                     # persistent cap + TBAC bounded LRU; Axis D30 VB/ColorMask
                                                     # pipeline elision; Axis D31 texture/UBO/SSBO fast paths).
                                                     'build-utils/melonx/adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath.py',
                                                     # Lot 47 (Seg 20 / IPA 913: Axis V1 P0 R11G11B10F/FP16 HDR
                                                     # scrub + bitcast IsNan + targeted zero-compare FTZ + Hogwarts
                                                     # cache bump; Axis D32 SetImage dirty fix + Set 2 compact +
                                                     # Set 0 mirrored fast path; Axis D33 dynamic-stride pipeline
                                                     # elision + BufferHolder/MultiFenceHolder wait elimination).
                                                     'build-utils/melonx/adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths.py',
                                                     # Lot 48 (Seg 21 / IPA 914: Axis D34 single-barrier epoch +
                                                     # devirtualized Auto<T> + interned layout compat IDs + 4-lane
                                                     # ILP hash + RDNA3-only hazards + ConvertStageFast + 48-UBO
                                                     # stackalloc; Axis D35 identical-RT no-flush + IB/VB delta
                                                     # filters + sparse VB dirty; Axis D36 PressureDevicePercent 14).
                                                     'build-utils/melonx/adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths.py',
                                                     # Lot 49 (Seg 22 / IPA 915: Axis F1 async main checkpoint +
                                                     # active-play VM storm guard + demand lane isolation +
                                                     # PreferWarmup routing & PrebuildBurst=2; Axis M1 BufferCache
                                                     # 9-10% cold trim + tight-RAM bindless LRU + boot HostCodePool;
                                                     # Axis C1 voluntary paced auto-flush 10/16 ms).
                                                     'build-utils/melonx/adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing.py',
                                                     # Metal RHI Phases 0-4 (adapt_metal_rhi_foundation).
                                                     'build-utils/melonx/adapt_metal_rhi_foundation.py',
                                                     # Option 1 ARM64 quasi-native LightningJit (adapt_lightningjit_arm64_quasinative).
                                                     'build-utils/melonx/adapt_lightningjit_arm64_quasinative.py',
                                                     # Segment 52 crash fix (adapt_short_cache_duplicate_key_fix).
                                                     'build-utils/melonx/adapt_short_cache_duplicate_key_fix.py',
                                                     # Segment 58 RAM/trim backoff (adapt_memory_pressure_backoff).
                                                     'build-utils/melonx/adapt_memory_pressure_backoff.py',
                                                     # Segments 59-62 Metal binding separation & pool slab trim (adapt_metal_separate_stage_bindings_and_alloc_trims).
                                                     'build-utils/melonx/adapt_metal_separate_stage_bindings_and_alloc_trims.py',
                                                     # Post-IPA 965 RAM consolidation (adapt_ram_consolidation_gc_and_teardown).
                                                     'build-utils/melonx/adapt_ram_consolidation_gc_and_teardown.py',
                                                     # Segment 68 Viaduc sysctlbyname cache & array LRU (adapt_memory_budget_cache_and_array_lru).
                                                     'build-utils/melonx/adapt_memory_budget_cache_and_array_lru.py',
                                                     # Segment 73 Viaduc cold bindless array & pool-only release (adapt_cold_bindless_array_and_pool_release).
                                                     'build-utils/melonx/adapt_cold_bindless_array_and_pool_release.py',
                                                     # Segment 77 valid-only PrivateSpanSnapshot bounds fast-reject (adapt_private_span_valid_bounds).
                                                     'build-utils/melonx/adapt_private_span_valid_bounds.py',
                                                     # Per-title TXM JIT arena sizing (adapt_txm_jit_arena_per_title).
                                                     'build-utils/melonx/adapt_txm_jit_arena_per_title.py',
                                                     # Chunked 24 KiB SOH PartitionHashTable storage (adapt_chunked_partition_hashtable).
                                                     'build-utils/melonx/adapt_chunked_partition_hashtable.py',
                                                     'native/melonx_metal/managed/MetalBuffer.cs',
                                                     'native/melonx_metal/managed/MetalCapabilities.cs',
                                                     'native/melonx_metal/managed/MetalCounterEvent.cs',
                                                     'native/melonx_metal/managed/MetalFormatTable.cs',
                                                     'native/melonx_metal/managed/MetalMemoryAllocator.cs',
                                                     'native/melonx_metal/managed/MetalPipeline.cs',
                                                     'native/melonx_metal/managed/MetalRenderer.cs',
                                                     'native/melonx_metal/managed/MetalRendererFoundation.cs',
                                                     'native/melonx_metal/managed/MetalResourceArrays.cs',
                                                     'native/melonx_metal/managed/MetalRhiNative.cs',
                                                     'native/melonx_metal/managed/MetalSampler.cs',
                                                     'native/melonx_metal/managed/MetalShaderProgram.cs',
                                                     'native/melonx_metal/managed/MetalTexture.cs',
                                                     'native/melonx_metal/managed/MetalWindow.cs'} and
          set(frozen['changedPreparationInputs']) == {'build-utils/melonx/prepare_embedded.py', 'build-utils/melonx/adapt_bindless_array_deltas.py',
                                                       # Core 654: the collector's gcEvent lines.
                                                       'native/melonx/EmbeddedPerformanceDiagnostics.cs',
                                                       # Core 661: the guest fault context handler.
                                                       'native/melonx/EmbeddedRuntime.cs',
                                                       # Core 667: the launch title's note (arena choice, math mode).
                                                       'native/melonx/EmbeddedLaunchPreflight.cs',
                                                       # Core 725: a process starts with room for its whole journal.
                                                       'native/melonx/EmbeddedLaunchDiagnostics.cs',
                                                       'native/melonx/EmbeddedSessionCoordinator.cs', 'native/melonx/EmbeddedAddons.cs', 'native/melonx/EmbeddedGraphicsSettings.cs',
                                                       'native/melonx/EmbeddedAddonSelection.cs'},
          'Unexpected preparation scope')
    check(set(frozen['baselineUnadaptedMembers']) == JOINED | {
        'src/Ryujinx.HLE/HOS/Services/Account/Acc/AccountService/IManagerForApplication.cs',
        'src/Ryujinx.Library/GameInfo.cs',
        'src/Ryujinx.Graphics.Vulkan/BufferManager.cs',
        CHANNEL, NV_CHANNEL, PROCESSOR,
        # Option 1 clean reset on Phase 12 (f32131dc1): 1 upstream member joining prepared source (DonatedMemory.cs is already in baselinePreparedMembers).
        'src/Ryujinx.Graphics.Vulkan/VertexBufferUpdater.cs',
        # After IPA 895: the private allocator's blocks of donated memory (adapt_donor_kernel_zero).
        'src/Ryujinx.Cpu/PrivateMemoryAllocator.cs',
        # After IPA 895: the audio output's compatibility session and device session (adapt_audio_output_reuse).
        *P895_AUDIO_OUTPUT_REUSE,
        # After IPA 895: the hardware Opus decoder (adapt_native_opus).
        P895_NATIVE_OPUS_DECODER,
        # After IPA 895: the GPU syncpoint (adapt_gpu_residual_allocations).
        P895_GPU_RESIDUAL_SYNCPOINT,
        # After IPA 895: the Vulkan index buffer state (adapt_index_draw_range).
        P895_INDEX_DRAW_RANGE_STATE,
        # IPA 898 lot 16: the GPU BufferManager (adapt_descriptor_cache_image_pools_and_gpu_paths).
        P898_LOT16_BUFFER_MANAGER,
        # IPA 898 lot 17: the Vulkan SamplerHolder (adapt_inline_helper_and_sampler_leases).
        P898_LOT17_SAMPLER_HOLDER,
        # IPA 898 lot 18: the texture OffsetCalculator (adapt_buffer_array_handles_dma_simd_and_fence_mask).
        P898_LOT18_OFFSET_CALC,
        # IPA 899 lot 19: PoolCache (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths).
        P899_LOT19_POOL_CACHE,
        # IPA 899 lot 20: VertexBufferState and RenderPassCacheKey (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks).
        P899_LOT20_VBS,
        P899_LOT20_RPK,
        # IPA 899 lot 21: NsoExecutable and IFile (adapt_native_loh_image_pools_and_ram_trims).
        P899_LOT21_NSO,
        P899_LOT21_IFILE,
        # IPA 899 lot 22: MemoryBlock, MultiRegionHandle, CreateHostBufferCommand, HostMemoryAllocator (adapt_unified_memory_zero_copy).
        *P899_LOT22_NEW_UPSTREAM,
        # IPA 900 lot 24: MemoryStreamManager (adapt_shader_lookup_loh_pool_and_hot_allocs).
        P900_LOT24_MSM,
        # Lot 25: 10 Ryujinx.Graphics.Shader upstream files (adapt_nxnative_hogwarts_shader_fixes).
        *P900_LOT25_NEW_UPSTREAM,
        # Lot 29: DiskCacheCommon.cs (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io).
        *P902_LOT29_NEW_UPSTREAM,
        # Lot 30: CachedShaderBindings.cs and ShaderProgramInfo.cs (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims).
        *P902_LOT30_NEW_UPSTREAM,
        # Lot 33: IExecutable.cs, KipExecutable.cs, NroExecutable.cs and FileSystemExtensions.cs (adapt_lifecycle_pause_ram_stability_and_unified_retention).
        *P903_LOT33_NEW_UPSTREAM,
        # Lot 42: HorizonStatic.cs and PrepoService.cs (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable).
        *P908_LOT42_NEW_UPSTREAM,
        # Option 1 LightningJit ARM64 quasi-native: 13 upstream CPU files joining the prepared tree.
        *LIGHTNINGJIT_OPT1_NEW_UPSTREAM,
    }, 'Unexpected upstream members joining the prepared source')
    # The prepared members that differ from the delivered source are exactly the reviewed changes.
    baseline = {**frozen['baselinePreparedMembers'], **frozen['baselineUnadaptedMembers']}
    # The Nextendo online lot's declared addition (EmbeddedOnline.cs) is a prepared member the delivered source never had.
    added = set(frozen['productionAdditions'])
    check(set(frozen['preparedMembers']) - added == set(baseline) and
          {path for path, value in frozen['preparedMembers'].items() if path not in added and baseline[path] != value} == CHANGES,
          'Prepared source differs from the delivered one outside the reviewed changes')
    collector = hashlib.sha256(prepared.encode('utf-8')).hexdigest()
    check(collector == frozen['preparedMembers'][DIAGNOSTICS] and collector != arrays_frozen['preparedMembers'][DIAGNOSTICS],
          'The prepared collector is not the checked-in native collector (gcEvent lines) plus the array-delta edits')
    check(frozen['baselinePreparationInputs'] == arrays_frozen['preparationInputs'] and
          frozen['baselinePreparedMembers'] == arrays_frozen['preparedMembers'] and
          frozen['readsControlMembers'] == arrays_frozen['baselinePreparedMembers'] and
          frozen['livenessControlMembers'] == arrays_frozen['livenessControlMembers'] and
          frozen['adaControlMembers'] == arrays_frozen['adaControlMembers'],
          'Control trees differ from the arrays contract')
    # Core 719: 195 preparation inputs (adapt_bgc_fragmentation_guard.py added), the same 206 prepared members.
    # Core 721: 196 (adapt_pipeline_cache_mapped_data.py added), the same 206 prepared members.
    # Core 723: 200 (the four lot 9 adapters added), the same 206 prepared members.
    # Core 727: MemoryAllocator.cs joins; Core 729: adapt_pipeline_cache_compact.py joins the preparation inputs.
    # Core 731: adapt_cold_buffer_trim.py joins them; the same 207 prepared members.
    # Core 733: adapt_host_thread_class.py joins them; four files join the prepared members (211).
    # Core 735: adapt_remap_sweep_range.py joins them; the same 211 prepared members.
    # Core 737: adapt_npad_config_snapshot.py joins them; NpadManager.cs joins the prepared members (212).
    # Core 739: adapt_playtime_warmup_all_titles.py joins them; the same 212 prepared members (Library.cs already one).
    # Core 741: adapt_array_storage_counts.py joins them; the same 212 prepared members (TextureArray.cs already one).
    # Core 743: adapt_submit_causes.py and adapt_build_journal_load_wait.py join them; HelperShader.cs joins the prepared
    # members (213).
    # Core 745: adapt_nifm_network_watch.py, adapt_paced_strict_syncs.py, adapt_sibling_pipelines.py and
    # adapt_array_sync_epochs.py join them; IGeneralService.cs joins the prepared members (214). adapt_collection_class.py
    # and adapt_stall_compaction.py join them too (their files are members already).
    # Core 747: adapt_wait_spin_bound.py joins them; AsyncWorkQueue.cs joins the prepared members (215).
    # Core 749 candidate: adapt_darwin_timed_waits.py joins them; PreciseSleepHelper.cs joins the prepared members (216).
    # IPA 736 lot: adapt_timer_earliest_wake.py, adapt_keepalive_memory_hold.py and adapt_buffer_last_hit.py join them
    # (their files are members already).
    # IPA 736, second lot: adapt_partition_snapshot.py joins them; AddressSpacePartitioned.cs joins the prepared members (217).
    # adapt_array_dirty_log.py joins them too (Texture.cs and TextureBindingsArrayCache.cs are members already).
    # IPA 736, third lot: adapt_fence_status.py joins them; FenceHolder.cs and MultiFenceHolder.cs join the members (219).
    # IPA 740 lot: eight adapters join them; CommandBufferPool.cs joins the members (220; Auto.cs is one already).
    # Next lot: five adapters join them (239); AddressSpacePartition.cs joins the members (221; the other eight files of
    # the lot are members already).
    # IPA 740 compute freeze and variant journal lot: their three adapters join them (242); their four files are members
    # already (221).
    # Nextendo online lot: its adapter and native/melonx/EmbeddedOnline.cs join them (244); five engine files and the added
    # EmbeddedOnline.cs join the members (227).
    # Lot after IPA 748-751 (plan 748 ranks 2, 7, 10, 11, 14, 16, 17 and 18): nine adapters join them (253); every file they
    # edit is a member already.
    # After IPA 759: adapt_runtime_yield.py joins them (254); its C file is a prepared member (228) and
    # Ryujinx.Library.csproj is a member already.
    # After IPA 760: adapt_draw_wait_lanes.py and adapt_mirror_copy_journal.py join them (256); their six files are members
    # already.
    # After IPA 764: four adapters join them (260); their six files are members already (228).
    # After IPA 767: adapt_loh_compaction_request.py and adapt_guest_break_context.py join them (262); Switch.cs and
    # Syscall.cs are members already (228).
    # After IPA 771: adapt_shader_load_binary_release.py joins them (263); its two disk cache files are members already.
    # After IPA 821, launch and stutter lot: three adapters join them (285); the four code table files join the members
    # (249), the nine other files they edit are members already.
    # Second lot after IPA 821: four adapters join them (289); DiskCacheGuestStorage.cs joins the members (250), the
    # seven other files they edit are members already.
    # After IPA 854: two adapters join them (297); the two files they edit are members already.
    # IPA 854 phase 2: two adapters join them (299); the ten files they edit are members already.
    # IPA 855 (phase 3): two adapters join them (303). IPA 856 (phase 4): adapt_readback_fence_queue leaves them, its ten
    # files back to the bytes the adapters before it leave (still members: other adapters edit them), and
    # adapt_guest_flush_wait_attribution joins them (303); its four files are members already. Phase 5:
    # adapt_demand_main_lock_wait joins them (304); its two files are members already. IPA 857: adapt_host_frame_constraint
    # joins them (305); its three files are members already. adapt_array_reference_leases joins them (306); its five files
    # are members already. adapt_extended_dynamic_state and adapt_draw_wait_priority join them (308); their files are
    # members already. adapt_guest_flush_access_kind joins them (309); its files are members already. IPA 861:
    # adapt_descriptor_set_trim, adapt_queue_global_priority and adapt_constraint_release_priority join them (312);
    # PipelineLayoutCache.cs joins the members (251). Campaign 2: adapt_array_bind_dedup, adapt_descriptor_first_pool and
    # adapt_render_wake_batching join them (315); their files are members already.
    # Campaign 3: adapt_mapped_size_scan joins them (316); MemoryManager.cs is a member already.
    # Phase 10: adapt_host_constraint_adaptive and adapt_guest_wait_attribution join them (318); their six files are
    # members already.
    # Phase 11: adapt_bindless_delta_pages joins them (319); its file is a member already.
    # Phase 11: the texture pools' id occupancy (diagnostics only): adapt_pool_id_occupancy joins them (320).
    # Campaign 12: the texture and sampler pools' items and descriptor copies in pages (every title): adapt_pool_pages joins them (321).
    # Option 1 clean reset on Phase 12 (f32131dc1): 4 standalone adapters join them (325); VertexBufferUpdater.cs joins prepared members (252).
    # After IPA 895: adapt_donor_kernel_zero joins them (326); PrivateMemoryAllocator.cs joins the prepared members (253).
    # adapt_small_buffer_pools joins them (327); its three files are members already.
    # adapt_descriptor_set_sharing joins them (328); its file is a member already.
    # adapt_apple_period_waits and adapt_kernel_schedule_path join them (330); their five files are members already.
    # adapt_bgc_thread_kept and adapt_keepalive_no_collection join them (332); their two files are members already.
    # adapt_mirror_settle joins them (333); BufferHolder.cs is a member already.
    # adapt_vertex_handle_rebind joins them (334); PipelineBase.cs is a member already.
    # adapt_descriptor_set_reuse joins them (335); its three files are members already.
    # adapt_audio_output_reuse joins them (336); CompatLayerHardwareDeviceSession.cs and AudioDeviceSession.cs join the
    # prepared members (255).
    # adapt_small_array_spares joins them (337); MemoryOwner.cs is a member already.
    # adapt_native_opus joins them (338); HardwareOpusDecoder.cs joins the prepared members (256), Ryujinx.Library.csproj
    # is a member already.
    # adapt_gpu_residual_allocations joins them (339); Syncpoint.cs joins the prepared members (257), its five other
    # files are members already.
    # adapt_index_draw_range joins them (340); IndexBufferState.cs joins the prepared members (258), PipelineBase.cs is
    # a member already.
    # adapt_query_prereset_pool joins them (341); PipelineFull.cs is a member already.
    # adapt_mirror_pages_and_pass_paths joins them (342); all seven files are members already.
    # adapt_descriptor_cache_image_pools_and_gpu_paths joins them (343); Ryujinx.Graphics.Gpu/Memory/BufferManager.cs
    # joins the prepared members (259), its ten other files are members already.
    # adapt_inline_helper_and_sampler_leases joins them (344); SamplerHolder.cs joins the prepared members (260),
    # its three other files are members already.
    # adapt_buffer_array_handles_dma_simd_and_fence_mask joins them (345); OffsetCalculator.cs joins the prepared
    # members (261), its three other files are members already.
    # adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths joins them (346); PoolCache.cs joins the
    # prepared members (262), its five other files are members already.
    # adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks joins them (347); VertexBufferState.cs and
    # RenderPassCacheKey.cs join the prepared members (264), its seven other files are members already.
    # adapt_native_loh_image_pools_and_ram_trims joins them (348); NsoExecutable.cs and IFile.cs join the prepared
    # members (266), its seventeen other files are members already.
    # adapt_unified_memory_zero_copy joins them (349); MemoryBlock.cs, MultiRegionHandle.cs,
    # CreateHostBufferCommand.cs and HostMemoryAllocator.cs join the prepared members (270), its twenty other files
    # are members already.
    # adapt_unified_rebind_and_universal_policies joins them (350); its five files are members already (270).
    # adapt_shader_lookup_loh_pool_and_hot_allocs joins them (351); MemoryStreamManager.cs joins the prepared
    # members (271), its thirteen other files are members already.
    # adapt_nxnative_hogwarts_shader_fixes joins them (352); 10 Ryujinx.Graphics.Shader files join the prepared
    # members (281), its three other files are members already.
    # adapt_lazy_loadop_clear_and_tbdr_pass_reuse joins them (353); all six files are members already (281).
    # adapt_shader_fixes_lean_compute_priority_and_launch_speed joins them (354); all nine files are members already (281).
    # adapt_vertex_canonical_key_inline_auto_and_gpu_allocs joins them (355); all six files are members already (281).
    # adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io joins them (356); DiskCacheCommon.cs joins the
    # prepared members (282), its six other files are members already.
    # adapt_shader_spec_lean_bindings_and_buffer_alloc_trims joins them (357); CachedShaderBindings.cs and
    # ShaderProgramInfo.cs join the prepared members (284), its three other files are members already.
    # adapt_inline_texture_binding_buffer_hits_and_inline_pool_owner joins them (358); all four files are members already (284).
    # adapt_inline_region_handles_lazy_texture_group_and_unified_cap joins them (359); all eight files are members already (284).
    # adapt_lifecycle_pause_ram_stability_and_unified_retention joins them (360); four HLE files join the prepared members (288).
    # adapt_vertex_attr_mask_replay_priority_and_cache_launch joins them (361); all eight files are members already (288).
    # adapt_descriptor_persistence_aligned_vb_and_sync_pacing joins them (362); all nine files are members already (288).
    # adapt_concurrent_main_cache_setprogram_epoch_and_teardown joins them (363); all eleven files are members already (288).
    # adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable joins them (364); all eight files are members already (288).
    # adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries joins them (365); all ten files are members already (288).
    # adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync joins them (366); all ten files are members already (288).
    # adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath joins them (367); all six files are members already (288).
    # adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass joins them (368); all five files are members already (288).
    # adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable joins them (369); HorizonStatic.cs and PrepoService.cs join the prepared members (290).
    # adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead joins them (370); all eight files are members already (290).
    # adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap joins them (371); all ten files are members already (290).
    # adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision joins them (372); all six files are members already (290).
    # adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath joins them (373); all eleven files are members already (290).
    # adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths joins them (374); all eleven files are members already (290).
    # adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths joins them (375); all nine files are members already (290).
    # adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing joins them (376); all eight files are members already (290).
    # adapt_metal_rhi_foundation + 14 managed Metal RHI files + adapt_lightningjit_arm64_quasinative (13 new upstream)
    # + adapt_short_cache_duplicate_key_fix (AutoDeleteCache.cs already a member)
    # + adapt_memory_pressure_backoff (GpuContext.cs already a member)
    # + adapt_metal_separate_stage_bindings_and_alloc_trims (all 5 files already members)
    # + adapt_ram_consolidation_gc_and_teardown (all 5 files already members)
    # + adapt_memory_budget_cache_and_array_lru (both files already members)
    # + adapt_cold_bindless_array_and_pool_release (both files already members)
    # + adapt_private_span_valid_bounds (AddressSpacePartition.cs already a member)
    # + adapt_txm_jit_arena_per_title (EmbeddedRuntime.cs already a member)
    # + adapt_chunked_partition_hashtable (PartitionHashTable.cs already a member) join them (401, 317).
    check(len(frozen['preparationInputs']) == 401 and len(frozen['preparedMembers']) == 317, 'Wrong final composition')
    for gate in frozen['gates']:
        check(gate['arguments'] == ARGS, 'Gate does not compile final source: ' + gate['name'])
        check(bool(gate['assertions']) and bool(gate['requiredPostimages']) and gate['assertions'].get('physicalDeviceTested', False) is False and
              gate['assertions'].get('result', gate['assertions'].get('resultDetails.result')) == 'passed', 'Empty gate proof: ' + gate['name'])
        for binding in gate.get('compiledBindings', []):
            check(isinstance(binding['reportPath'], list) and binding['productionPath'] in {**frozen['preparedMembers'], **frozen['untouchedFixtureMembers']}, 'Unbound compiled source')
    gate = {gate['name']: gate for gate in frozen['gates']}
    capacity = gate['descriptor-pool-capacity']
    check(set(capacity['requiredPostimages']) == {DESCRIPTOR_POOL_MANAGER, 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'} and
          capacity['assertions']['controlPools'] == 65 and capacity['assertions']['candidatePools'] == 9,
          'Descriptor pool sizing must run the production manager on both preparations')
    check(set(gate['bindless-array-deltas']['requiredPostimages']) == set(ARRAY_NAMES) and
          set(gate['hogwarts-dma-copies']['requiredPostimages']) == set(DMA_NAMES) | set(HOST_NAMES),
          'A changed adapter gate does not bind every change')
    # Library-assembly files (Library.cs, WindowBase.cs) and the HLE files (KProcess, Horizon, the two SurfaceFlinger
    # files of Core 654) are outside the GPU/Vulkan closure.
    OUTSIDE_GPU = set(PAUSE_BASELINE) | {'src/Ryujinx.Library/Window/WindowBase.cs'} | set(BINDER_BASELINE)
    # Core 661: its HLE and Library-assembly files (bound by their own gates).
    OUTSIDE_GPU |= {'src/Ryujinx.HLE/HOS/Horizon.cs', 'src/Ryujinx.HLE/HOS/Kernel/KernelStatic.cs', 'src/Ryujinx.HLE/HOS/Kernel/Process/KProcess.cs', 'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs', 'src/Ryujinx.HLE/HOS/Kernel/Threading/KWritableEvent.cs', 'src/Ryujinx.HLE/HOS/Services/Bluetooth/BluetoothDriver/BluetoothEventManager.cs', 'src/Ryujinx.HLE/HOS/Services/Nv/NvDrvServices/NvHostCtrl/Types/NvHostEvent.cs', 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/HOSBinderDriverServer.cs', 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/SurfaceFlinger.cs', 'src/Ryujinx.HLE/HOS/Services/Time/Clock/StandardUserSystemClockCore.cs', 'src/Ryujinx.HLE/HOS/Services/Time/Clock/SystemClockContextUpdateCallback.cs', 'src/Ryujinx.HLE/HOS/Services/Time/TimeManager.cs', 'src/Ryujinx.HLE/HOS/Services/Time/TimeSharedMemory.cs', 'src/Ryujinx.HLE/PerformanceStatistics.cs', 'src/Ryujinx.HLE/Switch.cs', 'src/Ryujinx.Library/EmbeddedMemory.cs', 'src/Ryujinx.Library/EmbeddedRuntime.cs', 'src/Ryujinx.Library/Library.cs', 'src/Ryujinx.Library/Ryujinx.Library.csproj', 'src/Ryujinx.Library/Window/WindowBase.cs'}
    # Core 667: the native launch preflight (Library assembly) is bound by the Core 667 gate.
    OUTSIDE_GPU |= {'src/Ryujinx.Library/EmbeddedLaunchPreflight.cs'}
    # Core 679: the Apple audio session (Ryujinx.Audio.Backends.Apple assembly) is bound by the audio-start-deferred gate.
    OUTSIDE_GPU |= set(C679_AUDIO_START_DEFERRED)
    # Core 693: the session file (Library assembly) is bound by the bgc-keepalive gate.
    OUTSIDE_GPU |= set(C693_BGC_KEEPALIVE)
    # Core 725: the engine journal (Ryujinx.Common) is bound by the performance-diagnostics gate, which requires its final
    # postimage and the digest of the journal its fixture compiled.
    JOURNAL_FILE = 'src/Ryujinx.Common/EmbeddedLaunchDiagnostics.cs'
    check(JOURNAL_FILE in gate['performance-diagnostics']['requiredPostimages'] and
          JOURNAL_FILE in {b['productionPath'] for b in gate['performance-diagnostics']['compiledBindings']},
          'The engine journal is not bound by the performance-diagnostics gate')
    OUTSIDE_GPU |= {JOURNAL_FILE}
    # Core 727: the allocator's two files are bound by vulkan-memory-journal (both) and the allocator gates (block list).
    ALLOCATOR_FILES = {'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs', 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'}
    check(ALLOCATOR_FILES <= set(gate['vulkan-memory-journal']['requiredPostimages']) and
          'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs' in set(gate['allocator-blocks']['requiredPostimages']) &
          set(gate['allocator-range-update']['requiredPostimages']), 'The allocator files are not bound by their gates')
    OUTSIDE_GPU |= ALLOCATOR_FILES
    # Core 733: the eight files of the host thread class (Ryujinx.Common, HLE and Ryujinx.Audio) are bound by its gate,
    # which builds the production HLE closure from the final preparation; the journal and the export of the diagnostics
    # snapshot by theirs. After IPA 895: the two Ryujinx.Audio files of adapt_audio_output_reuse are bound by the same
    # gate, whose production Ryujinx.Audio compiles their final source; likewise the Ryujinx.Horizon decoder of
    # adapt_native_opus, which its production HLE closure compiles (Ryujinx.Library.csproj stays bound by runtime-yield).
    check(set(C733_HOST_THREAD_CLASS) | set(P895_AUDIO_OUTPUT_REUSE) | {P895_NATIVE_OPUS_DECODER, P899_LOT21_NSO, P899_LOT21_IFILE, P900_LOT24_MSM} | set(P903_LOT33_HLE_POSTIMAGES) | set(P908_LOT42_HORIZON_POSTIMAGES) ==
          set(gate['host-thread-class']['requiredPostimages']) and
          gate['host-thread-class']['assertions'].get('productionHleBuilt') is True and
          set(gate['diagnostics-snapshot-reuse']['requiredPostimages']) == {JOURNAL_FILE, 'src/Ryujinx.Library/EmbeddedRuntime.cs'},
          'The Core 733 changes are not bound by their gates')
    OUTSIDE_GPU |= set(C733_HOST_THREAD_CLASS) | set(P895_AUDIO_OUTPUT_REUSE) | {P895_NATIVE_OPUS_DECODER, P899_LOT21_NSO, P899_LOT21_IFILE, P900_LOT24_MSM} | set(P903_LOT33_HLE_POSTIMAGES) | set(P908_LOT42_HORIZON_POSTIMAGES)
    # Core 737: NpadManager.cs (Ryujinx.Input) is bound by its gate, which builds the production Ryujinx.Input from the final
    # preparation.
    check(set(C737_NPAD_CONFIG_SNAPSHOT) == set(gate['npad-config-snapshot']['requiredPostimages']) and
          gate['npad-config-snapshot']['assertions'].get('productionInputAssemblyBuilt') is True,
          'The Core 737 change is not bound by its gate')
    OUTSIDE_GPU |= set(C737_NPAD_CONFIG_SNAPSHOT)
    # Core 745: IGeneralService.cs (Ryujinx.HLE) and Library.cs are bound by the nifm gate, which builds the production
    # Ryujinx.HLE and Ryujinx.Library from the final preparation; the paced syncs' three files by theirs, which builds
    # the production Vulkan, Gpu and Library assemblies (GpuContext.cs and AutoFlushCounter.cs stay in the GPU closure).
    check(set(C745_NIFM_NETWORK_WATCH) | set(C768_NEXTENDO_ONLINE) | {C768_ONLINE_ADDITION} == set(gate['nifm-network-watch']['requiredPostimages']) and
          gate['nifm-network-watch']['assertions'].get('productionHleAssemblyBuilt') is True and
          gate['nifm-network-watch']['assertions'].get('productionLibraryAssemblyBuilt') is True and
          gate['nifm-network-watch']['assertions'].get('candidateSwitchesKeptOfEleven') == 0 and
          set(C745_PACED_STRICT_SYNCS) == set(gate['paced-strict-syncs']['requiredPostimages']) and
          gate['paced-strict-syncs']['assertions'].get('productionVulkanAssemblyBuilt') is True and
          gate['paced-strict-syncs']['assertions'].get('productionGpuAssemblyBuilt') is True and
          gate['paced-strict-syncs']['assertions'].get('policyOffEqualsControl') is True and
          set(C745_SIBLING_PIPELINES) == set(gate['sibling-pipelines']['requiredPostimages']) and
          gate['sibling-pipelines']['assertions'].get('productionVulkanAssemblyBuilt') is True and
          gate['sibling-pipelines']['assertions'].get('candidateCreationsOfOneSharedState') == 1 and
          gate['sibling-pipelines']['assertions'].get('candidateDestroyedTwice') == 0 and
          set(C745_ARRAY_SYNC_EPOCHS) == set(gate['array-sync-epochs']['requiredPostimages']) and
          gate['array-sync-epochs']['assertions'].get('productionGpuAssemblyBuilt') is True and
          gate['array-sync-epochs']['assertions'].get('scenariosWithIdenticalStates') == 122 and
          gate['array-sync-epochs']['assertions'].get('quietUpdateSyncCallsCandidate') == 0 and
          set(C745_COLLECTION_CLASS) == set(gate['collection-class']['requiredPostimages']) and
          gate['collection-class']['assertions'].get('productionLibraryAssemblyBuilt') is True and
          gate['collection-class']['assertions'].get('bytesAllocatedInsideCollections') == 0 and
          gate['collection-class']['assertions'].get('mostOverridesAtOnce') == 1 and
          # Plan 748 rank 7: the drain guard's accessor in the collector joins the stall-compaction gate's scope.
          set(C745_STALL_COMPACTION) | {drain_guard.DIAGNOSTICS} == set(gate['stall-compaction']['requiredPostimages']) and
          gate['stall-compaction']['assertions'].get('productionLibraryAssemblyBuilt') is True and
          gate['stall-compaction']['assertions'].get('compactionsDuringPresentedFrames') == 0 and
          gate['stall-compaction']['assertions'].get('replay729FiredInPlay') == 0 and
          set(C747_WAIT_SPIN_BOUND) == set(gate['wait-spin-bound']['requiredPostimages']) and
          gate['wait-spin-bound']['assertions'].get('productionAssembliesBuilt') is True and
          gate['wait-spin-bound']['assertions'].get('ringNoLostWakeup') is True and
          set(C749_DARWIN_TIMED_WAITS) == set(gate['darwin-timed-waits']['requiredPostimages']) and
          gate['darwin-timed-waits']['assertions'].get('productionAssembliesBuilt') is True and
          gate['darwin-timed-waits']['assertions'].get('noLostSignal') is True and
          gate['darwin-timed-waits']['assertions'].get('signalAfterDisposeSafe') is True and
          set(C753_DARWIN_SPIN_YIELD) == set(gate['darwin-spin-yield']['requiredPostimages']) and
          gate['darwin-spin-yield']['assertions'].get('productionAssembliesBuilt') is True and
          gate['darwin-spin-yield']['assertions'].get('ringNoLostWakeup') is True and
          gate['darwin-spin-yield']['assertions'].get('unboundExportFallsBack') is True,
          'The Core 745 changes are not bound by their gates')
    # Next lot: the queued 3D increments are executed on the final source (not only compiled by fragmented-reads), and
    # the private spans of AddressSpacePartition.cs are compared with the locked walk in the receipt that is frozen.
    check(set(C766_QUEUED_3D_SYNCPOINTS) <= set(gate['queued-3d-syncpoints']['requiredPostimages']) and
          gate['queued-3d-syncpoints']['assertions'].get('inputMode') == 'preparedSource' and
          gate['queued-3d-syncpoints']['assertions'].get('finalPreparationBound') is True and
          gate['queued-3d-syncpoints']['assertions'].get('scenarios') == 38 and
          gate['fragmented-reads']['assertions'].get('privateRemapsChecked') is True and
          set(C766_PRIVATE_SPAN_SNAPSHOT) <= set(gate['fragmented-reads']['requiredPostimages']),
          'The next lot\'s changes are not bound by their gates')
    # Lot after IPA 748-751, plan 748 rank 16: fragmented-reads executes the lazy private spans on the final source (the
    # spans withdrawn after every Map and Unmap, rebuilt by the first lookup, each rebuild equal to the published spans,
    # lookups racing Updates exact and every copy they published equal to the tree).
    check(set(NEXT_PRIVATE_SPAN_LAZY) <= set(gate['fragmented-reads']['requiredPostimages']) and
          all(gate['fragmented-reads']['assertions'].get('lazyPrivateSpans.' + name) is True
              for name in ('executed', 'withdrawnAfterEveryUpdate', 'rebuiltByFirstLookup', 'rebuildsIdenticalToPublished',
                           'concurrentStableReadsExact', 'concurrentPublicationsMatchTree')),
          'The lazy private spans are not executed on the final source by fragmented-reads')
    # Lot after IPA 747: pipeline-variant-replay runs the three adapters' behaviour on the final source (Lot.cs): the
    # journal's eviction order, load trim and compaction, the states built for skipped draws and their counters, and the
    # demand-queue rule of the final scheduler, whose file it now binds.
    replay = gate['pipeline-variant-replay']
    check(set(C766_COMPUTE_WARMUP_DEMAND) | set(C766_VARIANT_JOURNAL_ROOM) | set(C766_QUEUED_VARIANT_RECORD) <=
          set(replay['requiredPostimages']) and
          all(replay['assertions'].get(name) is True for name in ('journalRoomExecuted', 'queuedVariantRecordExecuted',
                                                                  'demandQueueRuleExecuted', 'laterLot.queuedRecord.stageLineSplit')) and
          replay['assertions'].get('laterLot.journalRoom.givenUpAtLoad') == 300 and
          replay['assertions'].get('laterLot.journalRoom.compactionLinesNotWritten') == 0 and
          replay['assertions'].get('laterLot.queuedRecord.builtForSkipped') == 2 and
          replay['assertions'].get('laterLot.demandQueue.idleOnDemandThread') == 30 and
          replay['assertions'].get('laterLot.demandQueue.highBeforeSecondDemanded') == 0,
          'The lot after IPA 747 is not executed by its gate')
    # Lot after IPA 748-751, plan 748 rank 18: pipeline-variant-replay runs the final read of a variant (every GAL format's
    # IsInt from its Vulkan format, draws' states read back uncounted, other masks read as the draw's and counted once) and
    # the journal's count per session on the final source (Lot.cs).
    check(set(NEXT_REPLAY_INTEGER_MASK) <= set(replay['requiredPostimages']) and
          replay['assertions'].get('integerMaskExecuted') is True and
          replay['assertions'].get('laterLot.integerMask.galFormats') == 152 and
          replay['assertions'].get('laterLot.integerMask.drawStatesUncounted') == 2000 and
          replay['assertions'].get('laterLot.integerMask.otherMaskReadAsDrawn') == 1000 and
          replay['assertions'].get('laterLot.integerMask.journalRecomputed') == 3 and
          replay['assertions'].get('laterLot.integerMask.nextSession') == 0,
          'The replay\'s integer-format mask is not executed on the final source by its gate')
    # Lot after IPA 747 (review): setprogram-warmup builds and runs its fixture on the final source too; a compute program
    # translated during play has its warm-up demanded by its constructor, built on the demand thread and bound, once.
    warm = gate['setprogram-warmup']
    check(set(C766_COMPUTE_WARMUP_DEMAND) <= set(warm['requiredPostimages']) and
          warm['assertions'].get('finalPreparationExecuted') is True and
          warm['assertions'].get('finalCompute.demandedAtCreation') is True and
          warm['assertions'].get('finalCompute.warmUpThread') == 'Vulkan Pipeline Demand Compile' and
          warm['assertions'].get('finalCompute.dispatchBoundWarmUp') is True and
          warm['assertions'].get('finalCompute.compiles') == 1,
          'The compute warm-up demanded at creation is not executed on the final source by its gate')
    # Lot after IPA 748-751, plan 748 ranks 14 and 17: array-sync-epochs runs the final cache's membership filter (the same
    # report with the filter answering yes, fewer lookups keyed by a texture; a filter answering no is caught), and
    # sync-wait-attribution runs the final ThreadedRenderer.cs (the queue pinned, left in place by a compacting collection;
    # NoteRenderCommand's return chained as the next start; the same lines and attribution).
    epochs, waits = gate['array-sync-epochs'], gate['sync-wait-attribution']
    check(set(NEXT_ARRAY_MEMBERSHIP_FILTER) <= set(epochs['requiredPostimages']) and
          all(epochs['assertions'].get(name) is True for name in ('membershipStatesIdentical', 'membershipFilter.executed',
                                                                  'membershipFilter.unfilteredIdentical', 'membershipFilter.alwaysSkipCaught')) and
          set(NEXT_PINNED_COMMAND_QUEUE) | set(NEXT_RENDER_COMMAND_CLOCK) <= set(waits['requiredPostimages']) and
          all(waits['assertions'].get(name) is True for name in ('finalRenderer.queuePinned', 'finalRenderer.noteReturnsNextStart',
                                                                 'finalRenderer.chainedCommandsTelescoped',
                                                                 'finalRenderer.linesAndAttributionAsCandidate')) and
          waits['assertions'].get('finalRenderer.queueMovedInFinal') is False,
          'The lot after IPA 748-751 is not executed on the final source by its gates')
    OUTSIDE_GPU |= {C745_NIFM_SERVICE}
    # Core 747: Ryujinx.Common's AsyncWorkQueue.cs is outside the GPU closure; its gate (wait-spin-bound) builds it.
    OUTSIDE_GPU |= {C747_SPIN_EVENT}
    # Core 749 candidate: PreciseSleepHelper.cs likewise; its gate (darwin-timed-waits) builds Ryujinx.Common and HLE.
    OUTSIDE_GPU |= {C749_TIMED_WAITS}
    # Nextendo online lot: its five HLE files and EmbeddedContent.cs are outside the GPU closure; nifm-network-watch builds them.
    OUTSIDE_GPU |= set(C768_NEXTENDO_ONLINE)
    # After IPA 759: Ryujinx.Library.csproj is outside the GPU closure; runtime-yield binds it and the C file.
    OUTSIDE_GPU |= set(C770_RUNTIME_YIELD)
    OUTSIDE_GPU |= set(CHEAT_REPORT) | {'src/Ryujinx.Library/EmbeddedGraphicsSettings.cs'}
    OUTSIDE_GPU |= {'src/Ryujinx.Library/EmbeddedAddonSelection.cs', 'src/Ryujinx.Library/GameInfo.cs',
                    'src/Ryujinx.HLE/HOS/Services/Account/Acc/AccountService/IManagerForApplication.cs'}
    OUTSIDE_GPU |= {SERVICE_CREATOR, 'src/Ryujinx.Library/EmbeddedAddons.cs', 'src/Ryujinx.Library/EmbeddedSessionCoordinator.cs'}
    OUTSIDE_GPU.add(NV_CHANNEL)
    # After IPA 821: ArmProcessContext.cs (Ryujinx.HLE) is outside the GPU closure; guest-start-during-shader-load builds it.
    OUTSIDE_GPU.add('src/Ryujinx.HLE/HOS/ArmProcessContext.cs')
    # After IPA 895: PrivateMemoryAllocator.cs (Ryujinx.Cpu) is bound by the donor-kernel-zero gate, which compiles it and
    # DonatedMemory.cs from the final preparation, against their reversed control, with a double of the kernel.
    check(set(gate['donor-kernel-zero']['requiredPostimages']) == set(P895_DONOR_KERNEL_ZERO) and
          gate['donor-kernel-zero']['assertions'].get('finalPreparationBound') is True and
          gate['donor-kernel-zero']['assertions'].get('kernel') == 'double',
          'The donated memory change is not bound by its gate')
    OUTSIDE_GPU.add('src/Ryujinx.Cpu/PrivateMemoryAllocator.cs')
    OUTSIDE_GPU.add('src/Ryujinx.Memory/HostMemoryBudget.cs')
    OUTSIDE_GPU |= set(LIGHTNINGJIT_OPT1) - {'src/Ryujinx.Cpu/LightningJit/Translator.cs', 'src/Ryujinx.Cpu/LightningJit/Cache/DualMappedNoWxCache.cs'}
    check(CHANGES - OUTSIDE_GPU <= set(gate['fragmented-reads']['requiredPostimages']) and
          # Library.cs and the two HLE files (Core 647) are outside the GPU/Vulkan closure; their own gates bind them.
          CHANGES - {LIBRARY} - OUTSIDE_GPU <= {b['productionPath'] for b in gate['fragmented-reads']['compiledBindings']},
          'The final GPU assembly build does not bind every changed GPU file')
    check(set(PAUSE_BASELINE) <= set(gate['pause-guest-threads']['requiredPostimages']) and
          set(MARKS_BASELINE) <= set(gate['teardown-phase-marks']['requiredPostimages']) and
          set(BINDER_BASELINE) <= set(gate['binder-teardown']['requiredPostimages']), 'The HLE and Library changes are bound by their own gates')
    # Core 654: the counters' three Vulkan files and the collector are bound by their own gates besides the GPU assembly build.
    check(set(COUNTERS_BASELINE) <= set(gate['artifact-counters']['requiredPostimages']) and
          gate['gc-events']['requiredPostimages'] == [DIAGNOSTICS] and
          {b['productionPath'] for b in gate['gc-events']['compiledBindings']} == {DIAGNOSTICS} and
          gate['gc-events']['assertions'].get('backgroundGcObserved') is True and gate['gc-events']['assertions'].get('serverGc') is False,
          'The Core 654 counters and collector are bound by their own gates')
    check(all(gate[name]['assertions'].get('sourceKind') in ('deliveredPreparedWithFinalCandidate', 'finalPrepared',
                                                             'baselinePreparedWithFinalInstrumentedCandidate',
                                                             # Core 639 and 642: the final preparation, its exact pinned control rebuilt
                                                             'finalPreparationWithReversedControl',
                                                             # Core 654 gc-events: the final preparation's collector against the Core 649 one
                                                             'finalPreparation') for name in gate),
          'A gate ran without the final prepared source')
    # Every file a gate reads from its control is frozen, so a delivery can recheck every receipt completely.
    unadapted = frozen['controlUnadaptedMembers']
    graphics = {path: frozen['baselineUnadaptedMembers'][path] for path in JOINED}
    # The four warm-up parity members are read from a control only by fragmented-reads (delivered609); no gate on the
    # delivered 614 control reads them (the PR #153 fixtures rebuild their own Core 631 control).
    # The GPU Window (Core 644) is likewise read from a control only by fragmented-reads.
    warmup_members = set(JOINED) - {CONFIG, WINDOW, TEXTURE_STORAGE, RESOURCE_ARRAY, LAYOUT_ENTRY} - C661_JOINED - C671_JOINED
    # Core 661: GAL ITextureArray.cs (adapt_bindless_retention) is read from the delivered and delivered611 controls by the
    # array-descriptor and bindless-array gates; its other GPU joiners only by fragmented-reads (delivered609); its HLE
    # joiners from no control (their own gates read the final preparation).
    TEXTURE_ARRAY_GAL = 'src/Ryujinx.Graphics.GAL/ITextureArray.cs'
    c661_hle = {path for path in C661_JOINED if not path.startswith('src/Ryujinx.Graphics.')}
    delivered_graphics = {path: digest for path, digest in graphics.items() if path not in warmup_members and path not in C661_JOINED and path not in C671_JOINED}
    delivered_graphics[TEXTURE_ARRAY_GAL] = graphics[TEXTURE_ARRAY_GAL]
    # IPA 740 lot: CommandBufferPool.cs is also read from the delivered control, by auto-ownership (the core87 proof run
    # again on the final command-buffer ownership); fragmented-reads reads it from delivered609.
    delivered_graphics[C753_POOL] = graphics[C753_POOL]
    delivered_graphics['src/Ryujinx.Graphics.Vulkan/BitMapStruct.cs'] = graphics['src/Ryujinx.Graphics.Vulkan/BitMapStruct.cs']
    # Core 727: the allocator gates, run again on the final allocator against the delivered one, also read the upstream
    # MemoryAllocation.cs from the delivered control (unchanged upstream file, its pinned digest).
    ALLOCATION = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocation.cs'
    check(unadapted['delivered'].get(ALLOCATION) == '8e871eedcbc45750022c45a497fc4c1a482ea908f1c04e3ae7cd5a8ab8e022b2',
          'MemoryAllocation.cs is the upstream file')
    delivered_graphics[ALLOCATION] = unadapted['delivered'][ALLOCATION]
    # After IPA 767: kernel-wait-lifetime-final, the historical kernel wait gate run again on the final Syscall.cs, reads
    # the harness's support files (unchanged upstream files) from the delivered control, as the historical gate read them
    # from pristine upstream (the freeze checks each against pristine upstream and the materialized control).
    KERNEL_WAIT_SUPPORT = ['src/Ryujinx.HLE/HOS/Kernel/Common/KAutoObject.cs', 'src/Ryujinx.HLE/HOS/Kernel/Threading/ThreadSchedState.cs',
                           'src/Ryujinx.Common/Pools/ObjectPool.cs',
                           *['src/Ryujinx.Horizon.Common/' + name for name in ['Result.cs', 'KernelResult.cs', 'ResultNames.cs',
                                                                              'InvalidResultException.cs', 'ThreadTerminatedException.cs']]]
    check(all(path in unadapted['delivered'] for path in KERNEL_WAIT_SUPPORT), 'The kernel wait support files are in the delivered control\'s inventory')
    delivered_graphics.update({path: unadapted['delivered'][path] for path in KERNEL_WAIT_SUPPORT})
    check(unadapted == {'delivered': delivered_graphics,
                        'delivered611': {**arrays_frozen['controlUnadaptedMembers']['delivered'], TEXTURE_ARRAY_GAL: graphics[TEXTURE_ARRAY_GAL]},
                        # KProcess (Core 647) and the two SurfaceFlinger files (Core 654) are read from no control: only their own
                        # gates read them, from the final preparation.
                        'delivered609': {**arrays_frozen['controlUnadaptedMembers']['delivered609'],
                                         **{path: frozen['baselineUnadaptedMembers'][path] for path in (CHANNEL, PROCESSOR)},
                                         **{path: digest for path, digest in graphics.items()
                                            if path not in PAUSE_BASELINE and path not in BINDER_BASELINE and path not in c661_hle and
                                            # Core 727: MemoryAllocator.cs joins, read only by its own gates (delivered control).
                                            path != 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs' and
                                            # Core 733: the four files outside the GPU closure are read from no control.
                                            path not in C733_JOINED and
                                            # Core 737: NpadManager.cs likewise (its gate rebuilds its control).
                                            path not in C737_NPAD_CONFIG_SNAPSHOT and
                                            # Core 745: IGeneralService.cs likewise (its gate rebuilds its control).
                                            path != C745_NIFM_SERVICE and
                                            # Core 747: AsyncWorkQueue.cs likewise (its gate rebuilds its control).
                                            path != C747_SPIN_EVENT and
                                            # Core 749 candidate: PreciseSleepHelper.cs likewise.
                                            path != C749_TIMED_WAITS and
                                            # Nextendo online lot: its five HLE files likewise (nifm-network-watch).
                                            path not in C768_NEXTENDO_ONLINE and path not in {SERVICE_CREATOR, CHEAT_MOD_LOADER, CHEAT_TAMPER} and
                                            # After IPA 759: Ryujinx.Library.csproj likewise (runtime-yield reverses it).
                                            path not in C770_RUNTIME_YIELD}},
                        'ada': arrays_frozen['controlUnadaptedMembers']['ada']},
          'Control-only upstream inventories differ from the arrays contract plus the files joining the prepared source')
    rejects(lambda: verify.check_control_inventories({**frozen, 'controlUnadaptedMembers': {k: v for k, v in unadapted.items() if k != 'ada'}}),
            'Missing control inventory accepted')
    overlapping = copy.deepcopy(frozen)
    overlapping['controlUnadaptedMembers']['ada'].update(dict([next(iter(frozen['adaControlMembers'].items()))]))
    rejects(lambda: verify.check_control_inventories(overlapping), 'Overlay file accepted as control-only upstream')
    fragmented_gate = gate['fragmented-reads']
    read_upstream = dict(unadapted['delivered609'])
    verify.require_control_coverage({'preimages': read_upstream, 'upstreamInputs': read_upstream}, fragmented_gate, frozen)
    checks += 1
    name = sorted(read_upstream)[0]
    dropped = copy.deepcopy(frozen)
    dropped['controlUnadaptedMembers']['delivered609'].pop(name)
    rejects(lambda: verify.require_control_coverage({'preimages': read_upstream}, fragmented_gate, dropped), 'Uninventoried control file accepted')
    rejects(lambda: verify.require_control_coverage({'upstreamInputs': {name: '0' * 64}}, fragmented_gate, frozen), 'Wrong control digest accepted')
    rejects(lambda: verify.require_control_coverage({'preimages': {'src/Unlisted.cs': 'a' * 64}}, fragmented_gate, frozen), 'Unlisted control file accepted')
    # The delivered control holds the 614 Texture.cs, not the 609 one: control inventories cannot be swapped.
    rejects(lambda: verify.require_control_coverage({'preimages': {TEXTURE: frozen['livenessControlMembers'][TEXTURE]}},
                                                    gate['hogwarts-dma-copies'], frozen), 'Another control tree inventory accepted')
    # A receipt that was a current proof and declares a changed production file is rerun, never reused.
    reports = {g['report'] for g in frozen['gates']}
    for name, deps in frozen['retainedChangedDependencies'].items():
        disposition = frozen['retainedDisposition'][name]
        if disposition == 'unchanged-scoped-proof-not-reexecuted':
            check(not deps, 'Reused receipt declares a changed dependency: ' + name)
        elif disposition == 'historical-only-changed-declared-dependency' and set(deps) & CHANGES:
            check(Path(name).name in reports, 'Changed production dependency without a rerun: ' + name)
        if set(deps) & {DMA, CONFIG, LIBRARY, TEXTURE, DESCRIPTOR_UPDATER, TEXTURE_ARRAY}:
            check(disposition.startswith('historical-only'), 'A receipt on a changed DMA, texture or descriptor file stays current: ' + name)
    newly = {name[len(verify.HISTORICAL):] for name, value in frozen['retainedDisposition'].items()
             if value == 'historical-only-changed-declared-dependency'}
    check(newly == RERUN and {Path(name).name for name in RERUN} <= reports, 'Wrong newly historical-only receipts')
    check(all(frozen['retainedDisposition'][verify.HISTORICAL + name] == 'unchanged-scoped-proof-not-reexecuted' for name in REUSED_FRESH),
          'Unchanged collector fixtures are not reused')
    check(len(frozen['retainedDisposition']) == len(frozen['baselineReceipts']) == verify.HISTORICAL_RECEIPTS, 'Wrong historical disposition inventory')
    changed = copy.deepcopy(frozen)
    name = next(iter(changed['preparationInputs']))
    changed['preparationInputs'][name] = '0' * 64
    rejects(lambda: verify.common.inputs_match(changed['preparationInputs']), 'Changed prepared input accepted')
print(json.dumps(dict(result='passed', checks=checks, helpersOnly=args.helpers_only,
    currentContractVerified=not args.helpers_only, actualBaselineArchiveVerified=bool(args.archive),
    historicalSuitesReexecuted=False, physicalDeviceTested=False)))
