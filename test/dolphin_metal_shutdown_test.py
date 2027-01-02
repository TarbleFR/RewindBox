"""Exercise the shipped Metal teardown against asynchronous completion callbacks.

The C++ harness executes the production patch's methods. Its command-buffer
stand-in runs real worker threads, but this is not an iPhone/Metal GPU test.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

# Relevant methods from pinned Dolphin 7cac54161659421ed95c2cd1c0b0746539a4cd38.
# SPDX-License-Identifier: GPL-2.0-or-later
PINNED_BACKEND = """void Metal::VideoBackend::Shutdown()
{
  ShutdownShared();

  g_state_tracker.reset();
  ObjectCache::Shutdown();
}
"""
PINNED_TRACKER = """Metal::StateTracker::~StateTracker()
{
  FlushEncoders();
  std::lock_guard<std::mutex> lock(m_backref->mtx);
  m_backref->state_tracker = nullptr;
}

void Metal::StateTracker::WaitForFlushedEncoders()
{
  [m_last_render_cmdbuf waitUntilCompleted];
}
"""


def method(source: str, signature: str) -> str:
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2]


def patch_fixture(directory: Path):
    folder = directory / 'Source/Core/VideoBackends/Metal'
    folder.mkdir(parents=True)
    (folder / 'MTLMain.mm').write_text(PINNED_BACKEND)
    (folder / 'MTLStateTracker.h').write_text('  void WaitForFlushedEncoders();\n')
    (folder / 'MTLStateTracker.mm').write_text(PINNED_TRACKER)
    spec = importlib.util.spec_from_file_location(
        'dolphin_metal_patch', ROOT / 'build-utils/patch_dolphin_internal_core_v2.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.patch_metal_shutdown(directory)
    return folder, module


HARNESS = r'''
#include <atomic>
#include <cassert>
#include <future>
#include <memory>
#include <mutex>
#include <thread>

std::atomic<bool> owners_alive{false};
std::atomic<int> calls{0};
bool inject_late_callback = false;
bool inject_active_older_callback = false;
std::promise<void> older_callback_entered;
std::promise<void> release_older_callback;
auto older_callback_entered_future = older_callback_entered.get_future().share();
std::thread older_worker;

namespace Metal {
class StateTracker;
struct Backref { std::mutex mtx; StateTracker* state_tracker; };
void Complete(const std::shared_ptr<Backref>&);
class StateTracker {
public:
  StateTracker() : m_backref(std::make_shared<Backref>()) {
    m_backref->state_tracker = this;
  }
  ~StateTracker();
  void PrepareForShutdown();
  void FlushEncoders() {
    if (!queued) return;
    queued = false;
    // A completion enters while the GPU drain is running. Holding the backref
    // mutex across WaitForFlushedEncoders would deadlock this actual worker.
    worker = std::thread([ref = m_backref] { Complete(ref); });
  }
  void WaitForFlushedEncoders() {
    if (worker.joinable()) worker.join();
    // Models another older completion queued just as the GPU wait returns.
    older_completion = m_backref;
    if (inject_active_older_callback) {
      older_worker = std::thread([ref = m_backref] {
        std::lock_guard<std::mutex> lock(ref->mtx);
        assert(ref->state_tracker && owners_alive.load());
        older_callback_entered.set_value();
        release_older_callback.get_future().wait();
        assert(owners_alive.load());
        ++calls;
      });
      older_callback_entered_future.wait();
    }
  }
  bool queued = false;
  std::thread worker;
  std::shared_ptr<Backref> m_backref;
  std::shared_ptr<Backref> older_completion;
};
std::unique_ptr<StateTracker> g_state_tracker;
std::shared_ptr<Backref> previous_backref;

void Complete(const std::shared_ptr<Backref>& ref) {
  if (!ref) return;
  std::lock_guard<std::mutex> lock(ref->mtx);
  if (ref->state_tracker) {
    // The real callback accesses PerfQuery::ReturnResults and its framebuffer.
    assert(owners_alive.load());
    ++calls;
  }
}

class VideoBackend {
public:
  void Shutdown();
  void ShutdownShared() {
    owners_alive = false;
    if (inject_late_callback) {
      // Force the exact old interleaving: query/framebuffer destroyed while
      // an older completion is entering and the tracker still exists.
      Complete(previous_backref);
    }
  }
};
struct ObjectCache {
  static void Shutdown() { assert(!g_state_tracker && !owners_alive.load()); }
};
}
'''

EXERCISE = r'''
int main() {
  Metal::VideoBackend backend;
  for (int console = 0; console < 40; ++console) {
    owners_alive = true;
    Metal::g_state_tracker = std::make_unique<Metal::StateTracker>();
    auto ref = Metal::g_state_tracker->m_backref;
    Metal::previous_backref = ref;
    Metal::g_state_tracker->queued = true;
    inject_late_callback = true;
    int before = calls.load();
    backend.Shutdown();
    assert(calls.load() == before + 1);
    assert(!Metal::g_state_tracker && !ref->state_tracker);
    // A callback from the previous console must not touch the next session's
    // query objects, even when their globals are populated again.
    owners_alive = true;
    Metal::Complete(ref);
    assert(calls.load() == before + 1);
    owners_alive = false;
  }
  // A partial initialization can have no tracker at all.
  inject_late_callback = false;
  backend.Shutdown();
  // A callback from an older buffer can already hold the backref when the
  // final buffer's wait returns. Teardown must wait for that callback too.
  owners_alive = true;
  Metal::g_state_tracker = std::make_unique<Metal::StateTracker>();
  inject_active_older_callback = true;
  int before = calls.load();
  auto shutdown = std::async(std::launch::async, [&] { backend.Shutdown(); });
  // WaitForFlushedEncoders signals only after the older callback holds the
  // mutex. Its owner cannot be destroyed until we let that callback finish.
  older_callback_entered_future.wait();
  assert(owners_alive.load());
  assert(shutdown.wait_for(std::chrono::seconds(0)) != std::future_status::ready);
  release_older_callback.set_value();
  shutdown.get();
  older_worker.join();
  assert(calls.load() == before + 1 && !owners_alive.load());
}
'''


class DolphinMetalShutdownTests(unittest.TestCase):
    def test_patch_is_idempotent_for_the_pinned_backend(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            folder, module = patch_fixture(directory)
            expected = {p.name: p.read_text() for p in folder.iterdir()}
            module.patch_metal_shutdown(directory)
            self.assertEqual(expected, {p.name: p.read_text() for p in folder.iterdir()})

    def test_callbacks_finish_before_owner_destruction_and_late_callbacks_are_ignored(self):
        compiler = shutil.which('c++') or shutil.which('clang++')
        if not compiler:
            self.skipTest('C++ compiler required')
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            folder, _ = patch_fixture(directory)
            tracker = (folder / 'MTLStateTracker.mm').read_text()
            shutdown = (folder / 'MTLMain.mm').read_text()
            common = HARNESS + '\n' + method(tracker, 'Metal::StateTracker::~StateTracker()')
            common += '\n' + method(tracker, 'void Metal::StateTracker::PrepareForShutdown()')
            for name, implementation in (('patched', shutdown), ('old', PINNED_BACKEND)):
                cpp = directory / f'{name}.cpp'
                executable = directory / name
                cpp.write_text(common + '\n' + implementation + EXERCISE)
                result = subprocess.run(
                    [compiler, '-std=c++17', '-pthread', str(cpp), '-o', str(executable)],
                    capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
                result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=10)
                if name == 'patched':
                    self.assertEqual(result.returncode, 0, result.stderr)
                else:
                    # The unpatched backend must fail this same controlled
                    # interleaving, so the test demonstrates the actual race.
                    self.assertNotEqual(result.returncode, 0)

    def test_framegen_completion_block_is_outside_capture_by_ref_lambda(self):
        modern = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationMetalModern.inc').read_text(
            encoding='utf-8')
        # Regression guard for Segment 12 launch crash (f3af01aa3 / IPA 925):
        # Completed handlers capturing std::shared_ptr must live in dedicated static
        # helpers outside any C++ [&] lambda so Clang emits copy/destroy block helpers.
        self.assertIn('struct FGWorkCompletedState', modern)
        self.assertIn('Metal::MetalFXFrameInterpolator::AttachFGWorkCompletedHandler(', modern)
        self.assertIn('Metal::MetalFXFrameInterpolator::AttachFGWorkFeedbackHandler4(', modern)
        self.assertNotIn('[c addCompletedHandler:^(id<MTLCommandBuffer> cb)', modern)
        # Idle shader-compilation screens report native_speed <= 0.05 and must never
        # trigger FrameGen resource allocation or offscreen rendering.
        self.assertIn('native_speed <= 0.05 || !std::isfinite(native_fps)', modern)
        self.assertNotIn('(native_speed <= 0.05) || (native_speed >= 0.96', modern)

    def test_native_metal4_contract_and_xcode26_workflow(self):
        modern = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationMetalModern.inc').read_text(
            encoding='utf-8')
        perf = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationPerformance.inc').read_text(
            encoding='utf-8')
        workflow = (ROOT / '.github/workflows/achievement-translation-dolphin.yml').read_text(
            encoding='utf-8')
        for token in (
            'DOL_HAS_METAL4_SDK',
            'MTLGPUFamilyMetal4',
            'newMTL4CommandQueue',
            'MTLResidencySetDescriptor',
            'MTL4ArgumentTableDescriptor',
            'MTL4RenderPassDescriptor',
            'MTL4CommitOptions',
            'MTL4FXSpatialScaler',
            'MTL4FXFrameInterpolator',
            'neostation_dolphin_is_metal4_active',
        ):
            self.assertIn(token, modern)
        self.assertIn('metalApi', perf)
        self.assertIn('dualCore', perf)
        self.assertIn('m4RenderPasses', perf)
        self.assertIn('m4Barriers', perf)
        self.assertIn('raGameId', perf)
        self.assertIn("xcode-version: '26.3'", workflow)
        self.assertIn('-DDEPLOYMENT_TARGET=17.4', workflow)
        self.assertIn('Dolphin/2609.0', workflow)
        # Ensure Metal 4 render/compute end-of-pass producer barriers were removed (consumer-only).
        patch_src = (ROOT / 'build-utils/patch_dolphin_internal_core_v2.py').read_text(encoding='utf-8')
        self.assertNotIn('beforeQueueStages:MTLStageAll', patch_src)
        self.assertIn('ConsumeMetal4FragmentBarrierStages()', patch_src)
        self.assertIn('PollLastFinishedDraw4()', patch_src)
        self.assertIn('NOT DOLPHIN_WC_DESCRIBE MATCHES "^[0-9]{4}"', patch_src)
        self.assertIn('m_m4_fs_tex_ids', patch_src)
        self.assertIn('AchievementManager::MemoryPeeker', patch_src)
        self.assertIn('cached_rp_desc', modern)
        self.assertIn('MTLSharedEventListener', modern)
        self.assertIn('kSlotCount = 12', modern)
        self.assertIn('kInlineRingSize = 4u * 1024u * 1024u', modern)
        self.assertIn('setFramebufferOnly:YES', modern)
        self.assertIn('d4.renderTargetWidth', modern)
        self.assertIn('residency_add_dirty', modern)
        self.assertIn('residency_work_pending', modern)
        self.assertIn('if (++m_consec_healthy < 60)', modern)
        self.assertIn('ConsumeMetal4RenderPassBarrierStages(', patch_src)
        self.assertIn('ConsumeMetal4ComputeBarrierFor(', patch_src)
        self.assertIn('RotateDepthFreeLearningFrame()', patch_src)
        self.assertIn('m_efb_slot_max_r_prev', patch_src)
        self.assertIn('-mcpu=apple-a12', patch_src)
        self.assertIn('const u32 flush_to_zero_bits = (non_ieee_mode ? FZ : 0);', patch_src)
        self.assertNotIn('hw.optional.arm.FEAT_AFP', patch_src)
        self.assertIn('GetHash64_ARMv8_CRC32(src, len, samples)', patch_src)
        self.assertIn('vqmovn_s32', patch_src)
        self.assertIn('MTLMathModeFast', patch_src)
        self.assertIn('GetSampler4WithID(', patch_src)
        self.assertIn('m_state_indices_gpu_addr', patch_src)
        self.assertIn('kSmallPoolBudgetBytes', patch_src)
        self.assertIn('ClearCodeSpaceUpTo(', patch_src)
        self.assertIn('if (need_depth_free && !Core::IsCPUThread()', patch_src)
        self.assertIn('last_window_ms', perf)
        self.assertIn('neostation_dolphin_last_frame_sample', perf)
        for token in (
            'm4GpuMs',
            'gpuOffscreenMs',
            'gpuPresentMs',
            'gpuFrameMaxMs',
            'm4NextDrawableMs',
            'cpuEncodeMs',
            'cpuGpuSyncWaitMs',
            'cpuGpuSyncCount',
            'm4BlitTexCopies',
            'm4BlitDownloads',
            'm4BlitUploads',
            'm4ComputeDispatches',
            'rpEfb3D',
            'rpEfbCopy',
            'rpUtilityOther',
            'rpPresent',
            'dcFbfetch',
            'dcAlphaDiscard',
            'm4DepthFreePasses',
            'm4SubRectPasses',
            'm4SubRectSavedPct',
            'm4ClearPasses',
            'm4SelfHealSplits',
        ):
            self.assertIn(token, perf)
        self.assertIn('neostation_dolphin_metal4_xray_snapshot', modern)
        self.assertIn('neostation_dolphin_metal4_breakdown_snapshot', modern)
        self.assertIn('Metal4RecordPassTraits', modern)
        self.assertIn('Metal4RecordSelfHealSplit', modern)
        self.assertIn('kMaxEfbSlots = 128u', patch_src)
        self.assertIn('has_clear_rect', patch_src)
        self.assertIn('m_has_enqueued', patch_src)
        self.assertIn('template <typename InputCallback>', patch_src)
        self.assertIn('Branchless ARM64 CSET/CSEL', patch_src)
        self.assertIn('u16vec4 src8', patch_src)
        self.assertNotIn('cand_w) * cand_h * 4ULL <= static_cast<u64>(fb_w) * fb_h * 3ULL', patch_src)
        # Regression guards for Segment 25 IPA 939 crashes & TBDR split regression:
        # 1) FrameGen must defer ReleaseResources on mid-present backoff and drain m_present_queue + queue4.
        self.assertIn('EnterBackoffCooldown(true)', modern)
        self.assertIn('m_pending_release', modern)
        self.assertIn('dispatch_sync(m_present_queue, ^{', modern)
        self.assertIn('const u64 main_tick = Metal::Metal4LastSubmittedTick();', modern)
        # 2) Metal4 inline ring must not straddle half boundary and must stamp commit ticks; residency +3.
        self.assertIn('if (off < half && off + size > half)', modern)
        self.assertIn('inline_dirty_halves', modern)
        self.assertIn('timeline_seq.load(std::memory_order_acquire) + 3', modern)
        self.assertIn('if (drawable && valid > 1)', modern)
        # 3) ObjectCache::GetOrCreatePipeline must re-lookup pid after wait/unlock against ShaderDestroyed.
        self.assertIn('it = m_pipelines.find(pid);', patch_src)
        # 4) No strict_clear_rect (caused 2-3 self-heal splits/frame); offscreen EFB/XFB decoupling enabled safely.
        self.assertNotIn('strict_clear_rect', patch_src)
        self.assertIn('FlushEncodersOffscreen4', patch_src)
        self.assertNotIn('CopyTexture4(', patch_src)
        self.assertIn('kSmallPoolKillThreshold = 3600', patch_src)
        self.assertIn('kInitialTexUpload = 4 * 1024 * 1024', patch_src)
        self.assertIn('kRemovalCommitCadence = 360u', modern)
        self.assertIn('Metal4RecordDrawCalls', modern)
        self.assertIn('RefreshMetal4HotCache', patch_src)
        self.assertIn('CacheMetal4RenderEncoderImps', patch_src)
        self.assertIn('m_render_used_mru', patch_src)
        # 5) Segment 26 EFB slot associativity + deferred clear learning + SubRect shrink hold + PerfQuery depth tracking.
        self.assertIn('m_efb_slot_sr_hold', patch_src)
        self.assertIn('bool is_clear = false', patch_src)
        self.assertIn('const u32 home_base = ((tag ^ (tag >> 11)) & 15u) * 8u;', patch_src)
        self.assertIn('RecordEfbFrameExtent', patch_src)
        self.assertIn('ApplyEfbSubRectHint', patch_src)
        self.assertIn('track_clear_slot', patch_src)
        self.assertIn('(draw_wants_depth || m_current_perf_query || !pipe->GetDepthFree())', patch_src)
        self.assertIn('bool WritesColor() const', patch_src)
        self.assertNotIn('m_current_pass_has_unknown_color_store', patch_src)
        self.assertNotIn('m_current_pass_wrote_depth', patch_src)
        self.assertNotIn('CurrentPassFitsInOriginRect', patch_src)
        self.assertIn('const bool discard_depth = m_discard_depth_on_end;', patch_src)
        self.assertNotIn('if (!m_suppress_valid_bounds && saved_slot < kMaxEfbSlots)', patch_src)
        self.assertIn('const bool allow_frame_extent = !m_suppress_valid_bounds || req_r < fb_w || req_b < fb_h;', patch_src)
        self.assertIn('u32 rec_r = std::max(req_r, old_rt_w);', patch_src)
        self.assertIn('offscreen_end_ns', modern)
        # 6) Segment 39/41 reverts & 1/16 sampled Metal 4 GPU timestamps + one-shot race trace (zero always-on overhead).
        self.assertNotIn('single_src_8bit_alpha', patch_src)
        self.assertNotIn('split_depth_then_color_pending', patch_src)
        for forbidden in (
            'efb.menu3d_frame_trace',
            'dispatch_sync(m_archive_queue',
        ):
            self.assertNotIn(forbidden, modern)
        for token in (
            'kTsSampleMask = 15u',
            'MTL4CounterHeapTypeTimestamp',
            'MTL4TimestampHeapEntry',
            'Metal4BeginPassTimestamp',
            'Metal4EndPassTimestamp',
            'Metal4RaceTraceLogPass',
            'EmitRaceTraceAndClear',
            'efb.race_frame_trace',
            'GetBinaryArchiveIoQueue',
            'BinaryArchiveTmpSeq',
            'struct Metal::PipelineBinaryArchive::ArchiveState',
        ):
            self.assertIn(token, modern)
        for forbidden in (
            'ScopedFifoCpuTimer',
            'ScopedVtxFlushTimer',
            'ScopedRaDoFrameTimer',
            'neostation_dolphin_menu_trace_active',
            'copy_data.half_scale || copy_data.is_intensity_format',
            'if ((m_m4_tex_writes[i].fs_after & read_stages) != 0)',
        ):
            self.assertNotIn(forbidden, patch_src)
        for token in (
            'Metal4BeginPassTimestamp',
            'Metal4EndPassTimestamp',
            'Metal4RaceTraceLogPass',
            'RecordRaceTraceDrawBounds',
            'neostation_dolphin_race_trace_active',
        ):
            self.assertIn(token, patch_src)
        for token in (
            'neostation_dolphin_metal4_prof_snapshot',
            'neostation_dolphin_efb_tex_info',
            'Metal4RecordUberDraws',
            'Metal4RecordEfbTextureInfo',
            'stats_barriers_dev_vis',
            'last_gpu_wall_end_ns',
        ):
            self.assertIn(token, modern)
        for token in (
            'gpuWallMs',
            'gpuPassTsAvail',
            'gpuEfb3DDiscardMs',
            'gpuEfb3DOpaqueMs',
            'gpuEfbCopyMs',
            'gpuUtilityMs',
            'gpuBlitMs',
            'gpuPresentPassMs',
            'cpuFifoMs',
            'cpuVtxMs',
            'cpuRaMs',
            'dcAlphaDiscardTex',
            'dcAlphaDiscardRas',
            'dcAlphaDiscardOther',
            'dcUberShader',
            'm4BarriersDeviceVis',
            'neostation_dolphin_record_cpu_stage_us',
        ):
            self.assertIn(token, perf)
        for token in (
            'neostation_dolphin_log_diagnostic',
            'metal.active_config',
            'AlphaDiscardKind()',
            'Metal::Metal4RecordBarrier(blit_device_vis);',
            'g_shader_cache->RetrieveAsyncShaders();',
            'GXPipelineUidHash',
            'SetVertexShaderUidChanged',
            'SetPixelShaderUidChanged',
            'm_last_vs_components',
            'm_last_ps_bbox_enabled',
            'FlushPendingReinterpret',
            'ExecuteReinterpretPixelData',
            'm_pending_reinterpret',
            'covers_all_valid_color',
            'GetTextureValidBounds(m_efb_color_texture.get(), &valid_bounds)',
            'RaFrameFastPeekContext',
            's_ra_fast_peek',
        ):
            self.assertIn(token, patch_src)
        netplay = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationNetPlay.inc').read_text(
            encoding='utf-8')
        self.assertIn('neostation_dolphin_netplay_is_active', netplay)
        cir = (ROOT / 'packages/dolphin_internal_bridge/core/iCubeCachedInterpreter.cpp.inc').read_text(
            encoding='utf-8')
        self.assertNotIn('CI_Helper_Carry(a, carry - 1)', cir)
        self.assertEqual(cir.count('ppc_state.SetCarry(carry != 0 || a != 0);'), 2)
        self.assertEqual(cir.count('while (rt == rs && jj < code_block.m_num_instructions &&'), 4)
        self.assertIn('if (!load_store_fast && !s_specialized_fp_arith && !s_dead_fprf_elim)', cir)
        self.assertEqual(cir.count('bulk_count > (0x3FFFFFFFu / per_iter_cycles)'), 3)
        self.assertIn('jit->InvalidateICacheLines(base, bulk_count);', cir)
        self.assertEqual(cir.count('!loop_prefix_has_skip'), 2)
        for cir_flag in (
            'MAIN_CIR_SPECIALIZED_FP_LS{{System::Main, "Core", "CIRSpecializedFpLs"}, true}',
            'MAIN_CIR_SPECIALIZED_PSQ{{System::Main, "Core", "CIRSpecializedPsq"}, true}',
            'MAIN_CIR_SPECIALIZED_FP_ARITH{{System::Main, "Core", "CIRSpecializedFpArith"}, true}',
            'MAIN_CIR_DYN_TARGET_CACHE{{System::Main, "Core", "CIRDynTargetCache"}, true}',
            'MAIN_CIR_GP_COPY_FUSION{{System::Main, "Core", "CIRGatherPipeCopyFusion"}, true}',
            'MAIN_CIR_DEAD_FLAG_ELIM{{System::Main, "Core", "CIRDeadFlagElim"}, true}',
            'MAIN_CIR_DEAD_FPRF_ELIM{{System::Main, "Core", "CIRDeadFprfElim"}, true}',
            'MAIN_CIR_PSQ_FASTPATH{{System::Main, "Core", "CIRPsqFastPath"}, true}',
            'MAIN_CIR_CACHE_LOOP_FF{{System::Main, "Core", "CIRCacheLoopFF"}, true}',
            'MAIN_CIR_STORE_LOOP_FF{{System::Main, "Core", "CIRStoreLoopFF"}, true}',
        ):
            self.assertIn(cir_flag, patch_src)
        # Dual Core default (Softcore RA preserved, Hardcore single-core) + internal settings + CIR+ HUD badge.
        ra_session = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationAchievementSession.inc').read_text(
            encoding='utf-8')
        self.assertNotIn('if (session.enabled)\n  {\n    // RA\'s Dolphin support requires single-core', ra_session)
        self.assertIn('if (session.hardcore)\n  {\n    // Hardcore enforces deterministic single-core', ra_session)
        session_inc = (ROOT / 'packages/dolphin_internal_bridge/core/NeoStationSession.inc').read_text(
            encoding='utf-8')
        self.assertIn('void ApplyCorePreferences()', session_inc)
        self.assertIn('Config::MAIN_AUDIO_FILL_GAPS', session_inc)
        self.assertIn('Config::GFX_SHADER_COMPILATION_MODE', session_inc)
        self.assertIn('ApplyCorePreferences();', patch_src)
        self.assertIn('__asm__ volatile("isb" ::: "memory");', patch_src)
        self.assertIn('for (int spin = 0; spin < 32; ++spin)', patch_src)
        self.assertNotIn('for (int spin = 0; spin < 4096; ++spin)', patch_src)
        self.assertIn('void FifoManager::RunGpuFromGatherPipe(', patch_src)
        self.assertNotIn('void FifoManager::RunGpuFromUnlinkedGatherPipe()', patch_src)
        self.assertIn('void FifoManager::WakeGpuIfPending()', patch_src)
        self.assertIn('bool IsSleeping() const', patch_src)
        self.assertIn('pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);', patch_src)
        self.assertIn('bulk contiguous FIFO copy for multi-chunk GX commands in Dual-Core RunGpuLoop', patch_src)
        self.assertIn('@"internal": internal_info,', patch_src)
        self.assertIn('const bool restarted = ((flags & 0x6) == 0x6) && ((flags & 0x9) != 0);', patch_src)
        self.assertIn('inline PairedSingle double accessors in PowerPC.h', patch_src)
        self.assertIn('inline UpdateFPRFDouble and UpdateFPRFSingle with dead-FPRF early-return in PowerPC.h', patch_src)
        self.assertIn('inline ClassifyDouble and ClassifyFloat in Common/FloatUtils.h', patch_src)
        ps_paired = (ROOT / 'packages/dolphin_internal_bridge/core/iCubeInterpreter_Paired.cpp.inc').read_text(
            encoding='utf-8')
        ps_mode_lines = [l for l in ps_paired.splitlines() if 'if (PsNeonModeOk(' in l]
        self.assertEqual(len(ps_mode_lines), 11)
        self.assertTrue(all('[[likely]]' in l and '[[unlikely]]' not in l for l in ps_mode_lines))
        self.assertIn('vld1q_u64(&p.ps0)', ps_paired)
        self.assertIn('StoreSinglesToPS(', ps_paired)
        self.assertIn('vminvq_u32(', ps_paired)
        self.assertIn('CIR_MAX_LINKED_HOPS = 4096;', cir)
        self.assertIn('struct alignas(64) CIRTargetCacheSet', cir)
        self.assertIn('static bool s_accurate_fprf = false;', cir)
        self.assertIn('CIR_ReadHostCounter(', cir)
        self.assertIn('BuildSliceSampleReport(', cir)
        self.assertIn('Log("cir.hot_blocks", hot_report);', perf)
        self.assertIn('RecognizeCopyLoop(', cir)
        self.assertIn('CachedInterpreter::CopyLoopFast(', cir)
        self.assertIn('elem_size == 4 && (fill_start & 3u) != 0', cir)
        self.assertIn('CI_MakePsqDForm(', cir)
        self.assertIn('struct GpPairInfo', cir)
        cir_h = (ROOT / 'packages/dolphin_internal_bridge/core/iCubeCachedInterpreter.h.inc').read_text(
            encoding='utf-8')
        self.assertIn('CI_PsqLoadHost(', cir)
        self.assertIn('CI_PsqStoreHost(', cir)
        self.assertIn('struct CompactInstOperands', cir_h)
        self.assertIn('struct FastFpHandlers;', cir_h)
        self.assertIn('struct CachedInterpreter::FastFpHandlers', cir)
        self.assertIn('CI_SLOW_DISPATCH(', cir)
        self.assertIn('u8 counter_reg;', cir_h)
        self.assertIn('LoadStoreFastPsqQuantized(', cir)
        self.assertIn('InterpretDirectDisasm(', cir)
        self.assertIn('struct CmpBranchLinkOperands', cir_h)
        self.assertIn('struct CondBranchLinkOperands', cir_h)
        self.assertIn('CachedInterpreter::LinkBlockDynMiss(', cir)
        self.assertIn('GetCmpBranchLinkCallbacks()', cir)
        self.assertIn('GetBranchCondLinkCallbacks()', cir)
        cir_disasm = (
            ROOT / 'packages/dolphin_internal_bridge/core/iCubeCachedInterpreter_Disassembler.cpp.inc'
        ).read_text(encoding='utf-8')
        self.assertIn('GetCmpBranchLinkCallbacks()', cir_disasm)
        self.assertIn('GetBranchCondLinkCallbacks()', cir_disasm)
        self.assertIn('struct BctrLinkOperands', cir_h)
        self.assertIn('AnyCallback{BctrLink<true>}', cir_disasm)
        self.assertIn('AnyCallback{InterpretFPRFElimChained}', cir_disasm)
        self.assertIn('struct MtmsrLinkOperands', cir_h)
        self.assertIn('CachedInterpreter::MfmsrFast(', cir)
        self.assertIn('CachedInterpreter::MtmsrLink(', cir)
        self.assertIn('CachedInterpreter::MtmsrCold(', cir)
        self.assertIn('ppc_state.pagetable_update_pending', cir)
        self.assertIn('AnyCallback{MtmsrLink}', cir_disasm)
        self.assertIn('struct PairInstOperands', cir_h)
        self.assertIn('FastFpHandlers::ClassifyPairOp(', cir)
        self.assertIn('FastFpHandlers::PickPair(', cir)
        self.assertIn('GetFastFpPairCallbacks()', cir)
        self.assertIn('GetFastFpPairCallbacks()', cir_disasm)
        self.assertIn('skip directly to next event gap in CoreTimingManager::Idle', patch_src)
        overlay = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinPerformanceOverlay.mm').read_text(
            encoding='utf-8')
        self.assertIn('hud.cpuModeText = @"CIR+";', overlay)
        menu = (ROOT / 'packages/dolphin_internal_bridge/ios/Classes/DolphinSessionMenu.mm').read_text(
            encoding='utf-8')
        self.assertIn('DOLMenuInternalSettings', menu)
        self.assertIn('DOLInternalSettingsText(', menu)
        # Segment 57 Metal 4 16-bit TEV ALU + half4 sample conversion contract
        self.assertIn('def patch_metal_16bit_tev_shaders(root: Path) -> None:', patch_src)
        self.assertIn('patch_metal_16bit_tev_shaders(root)', patch_src)
        self.assertIn('tevLerp16(i16vec3 a, i16vec3 b, i16vec3 c, uint16_t bias)', patch_src)
        self.assertIn('tevLerp16Scale(i16vec3 a, i16vec3 b, i16vec3 c, uint shift, uint bias)', patch_src)
        self.assertIn('i16vec4(round(f16vec4(texture(tex, coords, lod_bias)) * float16_t(255.0)))', patch_src)
        self.assertIn('ocol0.rgb = float3(prev.rgb >> i16vec3(int16_t(2))) / 63.0;', patch_src)
        self.assertIn('ocol0.rgb = float3(f16vec3(prev.rgb) * float16_t(1.0 / 255.0));', patch_src)
        self.assertIn('NEOSTATION_HALF_TEX_SAMPLERS', patch_src)
        self.assertIn('texture2d_array<half>', patch_src)
        self.assertIn('if (half_lib)', patch_src)
        self.assertNotIn('if (half_lib && !half_err)', patch_src)
        self.assertIn('Metal4RecordHalfTexShaderCompile', modern)
        self.assertIn('-m4shv12', patch_src)
        self.assertIn('Metal-BinArchive-v13-', modern)
        self.assertIn('metal_rcp_texdims[8]', patch_src)
        self.assertIn('metal_uv_scale[4]', patch_src)
        self.assertIn('metal_lod_bias[2]', patch_src)
        self.assertIn('metal_fog_aux;', patch_src)
        self.assertIn('metal_aux_flags;', patch_src)
        self.assertIn('sizeof(PixelShaderConstants) == 1536', patch_src)
        self.assertIn('sizeof(MetalPsUniformAux) == 256', patch_src)
        self.assertIn('TevStageCanUseDirectFloatUV', patch_src)
        self.assertIn('sampleTextureFloatWrapper', patch_src)
        self.assertIn('tev_fog_funcs_table16', patch_src)
        self.assertIn('WriteBlend(out, uid_data, use_metal_16bit_tev && !uid_data->rgba6_format)', patch_src)
        self.assertIn('uint16_t y_acc = raw.r * uint16_t(66) + raw.g * uint16_t(129) + raw.b * uint16_t(25) + uint16_t(4096);', patch_src)
        self.assertIn('tevMul16(i16vec3 v, i16vec3 c, uint16_t bias)', patch_src)
        self.assertIn('TevRegular16CanSkipClamp', patch_src)
        self.assertIn('TevStageNeedsSample', patch_src)
        self.assertIn('kMaxShards = 16', modern)
        self.assertIn('kShardBatchCount = 128', modern)
        self.assertIn('kMaxPendingAdds = 512', modern)
        self.assertIn('read_archives_ns', modern)
        self.assertIn('Metal4TrimIdleCompilerResources', modern)
        self.assertNotIn('[wdesc setUrl:url]', modern)
        # Segment 57 Metal 4 early discard return + uniform subgroupAll alpha-test early-out contract
        # (restored after Seg 68 vs Seg 69 clock-normalized A/B proved +1.39..1.87 ms regression)
        self.assertIn('def patch_metal_early_discard_shaders(root: Path) -> None:', patch_src)
        self.assertIn('patch_metal_early_discard_shaders(root)', patch_src)
        self.assertIn('#extension GL_KHR_shader_subgroup_vote : enable', patch_src)
        self.assertIn('#define SUPPORTS_SUBGROUP_VOTE 1', patch_src)
        self.assertIn('if (api_type == APIType::Metal && !uid_data->bounding_box)', patch_src)
        self.assertIn('FindEarlyAlphaTestStage(uid_data, &early_alpha_reg)', patch_src)
        self.assertIn('if (subgroupAll(!( ', patch_src)
        # Segment 58 CIR+ NONCHAIN_TAG, 16-entry L1D RAS, 1/64 slice sampler, hardware fcvt, and stack-frame fusion
        cir_emit_h = (
            ROOT / 'packages/dolphin_internal_bridge/core/iCubeCachedInterpreterEmitter.h.inc'
        ).read_text(encoding='utf-8')
        cir_emit_cpp = (
            ROOT / 'packages/dolphin_internal_bridge/core/iCubeCachedInterpreterEmitter.cpp.inc'
        ).read_text(encoding='utf-8')
        self.assertIn('NONCHAIN_TAG = 1;', cir_emit_h)
        self.assertNotIn(' CHAIN_TAG', cir_emit_h)
        self.assertIn('WriteRaw(chained, operands, size);', cir_emit_cpp)
        self.assertIn('SetChainBreakCallback(', cir_emit_h)
        self.assertIn('FlushChainBreak();', cir_emit_h)
        self.assertIn('CachedInterpreter::ChainBreak(', cir)
        self.assertIn('AnyCallback{ChainBreak}', cir_disasm)
        self.assertIn('struct CIRStaticEdge', cir_h)
        self.assertIn('PatchStaticEdge(', cir)
        self.assertIn('FEATURE_FLAG_MSR_FP', cir)
        self.assertIn('SetTrackMsrFpFeatureFlag(true)', cir)
        self.assertIn('CI_FOLLOW_COND_STATIC(', cir)
        self.assertIn('CI_FOLLOW_MID_COND_STATIC(', cir)
        self.assertIn('GetBranchCondMidLinkCallbacks()', cir_disasm)
        self.assertIn('GetCmpBranchMidLinkCallbacks()', cir_disasm)
        self.assertIn('GetCondBlrLinkCallbacks()', cir_disasm)
        self.assertIn('struct CIRRasEntry', cir)
        self.assertIn('CIR_TryPopRas(', cir)
        self.assertIn('kCIRSliceSampleStride = 64;', cir)
        self.assertIn('CI_FastConvertToDouble(', cir)
        self.assertIn('CI_LoadPsqFloatPairHost(', cir)
        self.assertIn('CI_ScalarBitsStrictNormalOk(', cir)
        self.assertIn('s_accurate_nans', cir)
        self.assertIn('CI_LoadPsqS16Host(', cir)
        self.assertIn('CI_LoadPsqFloatFastHost(', cir)
        self.assertIn('PairOpNeedsRNE(', cir)
        self.assertIn('struct StackFrameOpOperands', cir_h)
        self.assertIn('CachedInterpreter::PrologueStwuMflrStw(', cir)
        self.assertIn('CachedInterpreter::EpilogueLwzMtlrAddi(', cir)
        self.assertIn('GetStackFrameOpCallbacks()', cir_disasm)
        # Segment 69 region-tracked lazy EFB RGB8<->RGBA6 reinterpret contract
        self.assertIn('virtual bool GetCurrentScissorRect(MathUtil::Rectangle<int>* out_rect) const', patch_src)
        self.assertIn('const MathUtil::Rectangle<int>& GetScissorRect() const { return m_state.scissor_rect; }', patch_src)
        self.assertIn('bool Metal::Gfx::GetCurrentScissorRect(MathUtil::Rectangle<int>* out_rect) const', patch_src)
        self.assertIn('void EnsureReinterpreted(const MathUtil::Rectangle<int>& rect);', patch_src)
        self.assertIn('MathUtil::Rectangle<int> m_reinterpret_done_rect{0, 0, 0, 0};', patch_src)
        self.assertIn('bool FramebufferManager::CanUsePartialInPlaceReinterpret(', patch_src)
        self.assertIn('path=fbfetch_rect', patch_src)
        self.assertIn('if (color_tex && !color_tex->ValidBoundsContainedIn(pc.clear_rect))', patch_src)
        # Segment 76 CIR+ P0 fixes: probe removed, leaf GP paths, QuadMemGp, LinkBlockDynMiss/BctrLink, HID2/GQR & isync
        self.assertNotIn('s_seg75_', cir)
        self.assertIn('static s32 MEM_STW_GP(', cir)
        self.assertIn('static s32 MEM_STH_GP(', cir)
        self.assertIn('static s32 MEM_STB_GP(', cir)
        self.assertIn('GetMicroOpGpCallbacks()', cir_disasm)
        self.assertIn('CachedInterpreter::LoadStoreFastGp(', cir)
        self.assertIn('GetLoadStoreFastGpCallbacks()', cir_disasm)
        self.assertIn('CachedInterpreter::QuadMemGp(', cir)
        self.assertIn('GetQuadMemGpCallbacks()', cir_disasm)
        self.assertNotIn('[[gnu::cold, gnu::noinline]] static s32 PairColdBoth(', cir)
        self.assertIn('CachedInterpreter::MfsprPrivFast(', cir)
        self.assertIn('CachedInterpreter::MtsprHid2Fast(', cir)
        self.assertIn('CachedInterpreter::MtsprGqrFast(', cir)
        self.assertIn('0xF0FF0000u', cir)
        self.assertIn('op.inst.SUBOP10 == 150', cir)
        # Segment 90/92/97 GPU batch: revert 23e71959d, revert OPQ_AT, revert dead BTCH (0 flushes across 4 IPAs),
        # keep disjoint utility DepthFree, exact FP16 UNORM input for RGB8<->RGBA6 reinterpret, OP trace & m4.summary
        self.assertNotIn('Metal4ShouldFlushBeforeDrawable()', patch_src)
        self.assertNotIn('def patch_metal_opaque_alpha_test(root: Path)', patch_src)
        self.assertNotIn('TryProveTevAlphaTestAlwaysPass(', patch_src)
        self.assertNotIn('IsRawTextureLevelAllAlpha255(', patch_src)
        self.assertNotIn('def patch_metal_additive_quad_batch(root: Path)', patch_src)
        self.assertNotIn('TryBatchAdditiveTexQuad(', patch_src)
        self.assertNotIn('FlushAdditiveQuadBatch(', patch_src)
        self.assertNotIn('Metal4RecordBtchFlush', patch_src)
        self.assertNotIn('neostation_dolphin_record_btch_rej', modern)
        self.assertIn('m_m4_trace_op_logged < 20u', patch_src)
        self.assertIn('"OP i=%u', patch_src)
        self.assertIn('neostation_dolphin_metal4_summary_line', modern)
        self.assertIn('neostation_dolphin_race_trace_gen', modern)
        self.assertIn('race_trace_cooldown_frames', modern)
        self.assertIn('"m4.summary"', perf)
        self.assertIn('(disjoint_from_pending_clear && pipe->Usage() == AbstractPipelineUsage::Utility)', patch_src)
        self.assertIn('u16vec4(round(f16vec4(val) * float16_t(255.0)))', patch_src)
        self.assertIn('u16vec4(round(f16vec4(val) * float16_t(63.0)))', patch_src)
        self.assertIn('u16vec4 dst8 = (dst6 * u16vec4(uint16_t(259)) + u16vec4(uint16_t(33))) >> u16vec4(uint16_t(6));', patch_src)
        # Segment 97 GPU fix #1: 1x filtering across all 8 sampler slots on 2D orthographic single-mip draws
        self.assertNotIn('m_m4_slot0_no_aniso', patch_src)
        self.assertIn('u8 m_m4_no_aniso_mask = 0;', patch_src)
        self.assertIn('#include "VideoCommon/XFMemory.h"', patch_src)
        self.assertIn('xfmem.projection.type == ProjectionType::Orthographic', patch_src)
        # Segment 97 GPU fix #2: separate sub-rect (< full) vs full-EFB extent buckets in LookupOrAllocEfbSlot
        self.assertIn('(req_r < fb_w) ? 2u : 3u', patch_src)
        self.assertIn('(req_b < fb_h) ? 2u : 3u', patch_src)
        # Segment 99 anti-regression guard: keep 51580a66e PS-UID fragmentation permanently out (0 new PS-UID bits).
        self.assertNotIn('u32 no_lod_bias : 1;', patch_src)
        self.assertNotIn('old_tmi.texgentype != new_tmi.texgentype', patch_src)
        # Segment 104/105/106 GPU v11->v13: native half4 [[color(0)]] output (single + dual-source
        # index(0)/index(1)) & fbfetch input (0 new PS-UID bits), bit-exact 16-bit 6b/5b->8b UNORM
        # (259/33 & 527/23), TBDR half4 1:1 EFB/XFB copies (no Metal 4 compute blit), uniform
        # metal_aux_flags non-projective UV fast-path, and untracked Metal 4 private textures.
        self.assertIn('for (u32 ver = 1; ver <= 14; ++ver)', modern)
        self.assertIn('if (ver == 13)', modern)
        self.assertIn('Metal4RecordHalfColorShaderCompile', modern)
        self.assertIn('Metal4RecordHalfFbfetchShaderCompile', modern)
        self.assertIn('halfCol[ok=%llu skip=%llu fail=%llu] halfFbf[ok=%llu fail=%llu]', modern)
        self.assertIn('rewrite_half_color0', patch_src)
        self.assertIn('struct ColorOutField', patch_src)
        self.assertIn('rewrite_half_fbfetch_in', patch_src)
        self.assertIn('if (want_half_fbf && applied_col)', patch_src)
        self.assertIn('NEOSTATION_HALF_COLOR0', patch_src)
        self.assertIn('NEOSTATION_HALF_FBFETCH_IN', patch_src)
        self.assertIn('const bool metal_half_color0 =', patch_src)
        self.assertIn('setMutability:MTLMutabilityImmutable', patch_src)
        self.assertIn('setHazardTrackingMode:MTLHazardTrackingModeUntracked', patch_src)
        self.assertIn('g_backend_info.api_type != APIType::Metal &&', patch_src)
        self.assertIn('u32 cur_proj_mask = 0u;', patch_src)
        self.assertIn('metal_aux_flags.x &', patch_src)
        self.assertIn('const bool use_half_color_varyings =', patch_src)
        self.assertIn('ras_col0 = i16vec4(round(', patch_src)
        self.assertIn('direct_tex_s{} = rawtextemp;', patch_src)
        self.assertIn('ComputeFinalPrevU8Flags(', patch_src)
        self.assertIn('ocol0 = float4(f16vec4(prev) * float16_t(1.0 / 255.0));', patch_src)
        self.assertIn('u8* reg_c_u8_mask = nullptr, u8* reg_a_u8_mask = nullptr', patch_src)
        self.assertIn('uint16_t(527), uint16_t(259), uint16_t(527)', patch_src)
        self.assertNotIn('std::strlen(cast_fn)', patch_src)
        # Segment 99 GPU fix #1: independent FS/CS Metal 4 hazard tables (cap 256) + completed-tick pruning
        self.assertIn('static constexpr size_t kM4HazardTableCap = 256;', patch_src)
        self.assertIn('M4TexWriteFsHazard m_m4_tex_writes_fs[kM4HazardTableCap]{};', patch_src)
        self.assertIn('M4TexStageHazard m_m4_tex_writes_cs[kM4HazardTableCap]{};', patch_src)
        self.assertIn('void Metal::StateTracker::StampAndPruneMetal4Hazards(u64 committed_tick)', patch_src)
        self.assertIn('m_m4_prev_frame_upload_war_tick <= done_tick', patch_src)
        self.assertNotIn('m_m4_tex_write_count', patch_src)
        self.assertNotIn('m_m4_tex_read_count', patch_src)
        # Segment 100 anti-regression revert: remove regressive MTLSamplerMipFilterNotMipmapped (4e615492f)
        self.assertNotIn('MTLSamplerMipFilterNotMipmapped', patch_src)
        # Segment 103 anti-regression partial revert of bd729b8cc (tested across IPA 1009 & 1010):
        # restore Dual-Core Video RunGpuLoop (QOS_CLASS_USER_INITIATED) and Metal 4 timeline queue
        # (QOS_CLASS_USER_INTERACTIVE) to Golden Baseline Seg 98 while keeping AsyncShaderCompiler
        # background workers on E-cores (QOS_CLASS_UTILITY, -8).
        self.assertNotIn('pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);', patch_src)
        self.assertIn('pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, -8);', patch_src)
        # Segment 101 GPU fix #2: per-EFB-slot mid-pass DeviceVis barrier promotion
        self.assertIn('m_efb_slot_mid_dev_prev', patch_src)
        self.assertIn('m_efb_slot_mid_dev_hold', patch_src)
        self.assertIn('m_next_pass_promote_dev_fs', patch_src)
        self.assertIn('pending_non_target_fs', patch_src)
        self.assertIn('DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);\n      ctx.event_queue4 = dispatch_queue_create("dolphin.metal4.timeline"', modern)


if __name__ == '__main__':
    unittest.main()
