#!/usr/bin/env python3
"""Run actual collector/journal and bind observers to the final prepared source.

The complete Common production classes execute, including their native append
calls. Other hook files are source-composition checked, not claimed as compiled
by this fixture; the full NativeAOT build is a separate mandatory CI step.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

LOCAL = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('source', type=Path, help='Prepared delivered Ada baseline')
parser.add_argument('--candidate-source', type=Path, help='Actual final prepared source')
parser.add_argument('--repository-root', type=Path, default=LOCAL, help='Only for staged local reconstruction; CI uses the checkout')
args = parser.parse_args()
ROOT = args.repository_root.resolve()
SOURCE = args.source.resolve()
CANDIDATE = args.candidate_source.resolve() if args.candidate_source else None
optimization_root = Path(os.environ.get('MELONX_OPTIMIZATION_ADAPTERS', str(ROOT / 'build-utils/melonx')))
sys.path[:0] = [str(LOCAL / 'build-utils/melonx'), str(optimization_root)]
from adapt_performance_diagnostics import apply, NAMES
from adapt_pipeline_checkpoint_pacing import apply as pacing
from adapt_counter_report_compaction import apply as compact
from adapt_single_virtual_dependency import apply as single, CONSUMERS
from adapt_fragmented_reads import apply as fragmented, NAMES as FRAGMENTED
from adapt_gpu_work_diagnostics import apply as gpu_work, NAMES as GPU_WORK
from adapt_bindless_array_deltas import apply as array_deltas, NAMES as ARRAY_DELTAS
from adapt_queued_syncpoints import apply as queued, GPFIFO_DEVICE, COUNTER_CACHE
sys.path.insert(0, str(ROOT / 'test'))
from melonx_adapter_control import ORDER, apply_present  # noqa: E402
from adapt_host_qos_pipeline_budget import (apply_threaded, apply_pipeline_budget, apply_hunks, THREADED, PIPELINE_CACHE,
                                            PIPELINE_BASE, PIPELINE_BASE_HUNKS, BUFFER_HOLDER, BUFFER_HOLDER_HUNKS)


def local(relative):
    path = LOCAL / relative
    return path if path.exists() else ROOT / relative


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


native = {
    'native/melonx/EmbeddedPerformanceDiagnostics.cs': 'src/Ryujinx.Common/EmbeddedPerformanceDiagnostics.cs',
    'native/melonx/EmbeddedLaunchDiagnostics.cs': 'src/Ryujinx.Common/EmbeddedLaunchDiagnostics.cs',
    'native/melonx/EmbeddedSession.cs': 'src/Ryujinx.Library/EmbeddedSession.cs',
}
unchanged = 'src/Ryujinx.Library/EmbeddedPerformance.cs'
existing = [*NAMES, *CONSUMERS, native['native/melonx/EmbeddedLaunchDiagnostics.cs'],
            native['native/melonx/EmbeddedSession.cs'], unchanged]
upstream = {path: sha(SOURCE / path) for path in existing}
postimages = {}
source_checks = 0
with tempfile.TemporaryDirectory(prefix='melonx-performance-diagnostics-') as temporary:
    work = Path(temporary)
    expected = work / 'prepared'
    for relative in existing:
        target = expected / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(SOURCE / relative, target)
    pacing(expected); compact(expected); single(expected)
    original = {path: (expected / path).read_bytes() for path in NAMES}
    apply(expected)
    for relative, target in native.items():
        destination = expected / target
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(local(relative), destination)
    # Later adapters, in prepare_embedded order, also edit some observed files.
    for relative in [*FRAGMENTED, *GPU_WORK, *ARRAY_DELTAS]:
        target = expected / relative
        if not target.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(SOURCE / relative, target)
    fragmented(expected); gpu_work(expected)
    # Runs after the collector copy above: it appends its work rows and counters to the collector.
    array_deltas(expected)
    # Then the syncpoint increments queued behind occlusion reports (Core 631): their hunks in two observed files.
    queued(expected, names=[GPFIFO_DEVICE, COUNTER_CACHE])
    # Last in prepare_embedded order: the render and GPU threads' QoS, the pipeline cache budget and the Vulkan render
    # stages' timing (PipelineBase and BufferHolder are observed files).
    for relative, host_hunk in ((THREADED, apply_threaded), (PIPELINE_CACHE, apply_pipeline_budget),
                                (PIPELINE_BASE, lambda path: apply_hunks(path, PIPELINE_BASE_HUNKS)),
                                (BUFFER_HOLDER, lambda path: apply_hunks(path, BUFFER_HOLDER_HUNKS))):
        if (expected / relative).exists():
            host_hunk(expected / relative)
    # Then the PR #153 lot (Core 639) and the PR #154 lot (Core 642) on the observed files they edit.
    paths = list(dict.fromkeys([*existing, *native.values()]))
    for name in ORDER:
        apply_present(expected, name, only=set(paths))
    for path in paths:
        if CANDIDATE:
            assert (expected / path).read_bytes() == (CANDIDATE / path).read_bytes(), 'Final prepared source differs: ' + path
        postimages[path] = sha((CANDIDATE or expected) / path)
        source_checks += 1
    # Observer drift and repeat application reject without partial file writes.
    before = {path: sha(expected / path) for path in NAMES}
    try:
        apply(expected)
    except RuntimeError:
        pass
    else:
        raise AssertionError('Repeated observer application accepted')
    assert {path: sha(expected / path) for path in NAMES} == before
    source_checks += 1
    drift = work / 'drift'
    for path, data in original.items():
        target = drift / path; target.parent.mkdir(parents=True, exist_ok=True); target.write_bytes(data)
    broken = drift / NAMES[0]
    broken.write_text(broken.read_text().replace('public void DispatchCalls()', 'public void ChangedDispatchCalls()'))
    before = {path: sha(drift / path) for path in NAMES}
    try:
        apply(drift)
    except RuntimeError:
        pass
    else:
        raise AssertionError('Missing observer anchor accepted')
    assert {path: sha(drift / path) for path in NAMES} == before
    source_checks += 1
    # Accepted-run ownership and finally are unchanged except observer calls.
    session_before = (SOURCE / native['native/melonx/EmbeddedSession.cs']).read_text()
    session_after = (expected / native['native/melonx/EmbeddedSession.cs']).read_text()
    # Core 693: adapt_bgc_keepalive's own replacements in the session file (keep-alive start/stop and its class) are
    # undone before the comparison; its gate (bgc-keepalive) binds them.
    import adapt_bgc_keepalive as _bgc
    import adapt_bgc_fragmentation_guard as _guard
    session_core = session_after
    # Core 723: adapt_gc_pause_journal's, then adapt_gc_keepalive_dormant's replacements inside that class are undone first
    # (applied after the guard, latest first); their gates (gc-pause-journal, gc-keepalive-dormant) bind them.
    import adapt_gc_keepalive_dormant as _dormant
    import adapt_gc_pause_journal as _pause
    # Core 745: adapt_collection_class's replacements (the class at the file's end, the keep-alive's registration, poll
    # and journal line) are undone before those (applied last); its gate (collection-class) binds them.
    import adapt_collection_class as _collection
    # Core 745: then adapt_stall_compaction's two lines in this file (the poll and the stop request), applied after it.
    import adapt_stall_compaction as _stall
    # IPA 736 lot: then adapt_keepalive_memory_hold's replacements (its class, the keep-alive's decision and summary
    # line), applied after it and undone first.
    import adapt_keepalive_memory_hold as _hold
    # IPA 740 lot: adapt_keepalive_hold_off's line (the keep-alive's own decision again), applied after the hold and
    # undone before it.
    import adapt_keepalive_hold_off as _hold_off
    # Plan 748 rank 2: adapt_keepalive_after_ephemeral's replacements in the keep-alive (the instant of its request and two
    # summary counts), applied last and undone first; the bgc-keepalive gate executes them.
    import adapt_keepalive_after_ephemeral as _after
    # IPA 892 (live capture): adapt_device_pressure_compaction's call at the top of the keep-alive's loop, applied last and
    # undone first; its own test (melonx_device_pressure_compaction_test.py) executes it.
    import adapt_device_pressure_compaction as _device_pressure
    assert session_core.count(_device_pressure.POLL_NEW) <= 1
    session_core = session_core.replace(_device_pressure.POLL_NEW, _device_pressure.POLL_OLD)
    for _old, _new in reversed(_after.PAIRS):
        assert session_core.count(_new) <= 1
        session_core = session_core.replace(_new, _old)
    assert session_core.count(_hold_off.LOOP_NEW) <= 1
    session_core = session_core.replace(_hold_off.LOOP_NEW, _hold_off.LOOP_OLD)
    for _old, _new in reversed(_hold.PAIRS):
        assert session_core.count(_new) <= 1
        session_core = session_core.replace(_new, _old)
    for _old, _new in reversed(_stall.FILE_PAIRS[_stall.SESSION]):
        assert session_core.count(_new) <= 1
        session_core = session_core.replace(_new, _old)
    for _module in (_collection, _pause, _dormant):
        for _old, _new in reversed(_module.PAIRS):
            assert session_core.count(_new) <= 1
            session_core = session_core.replace(_new, _old)
    # Core 719: adapt_bgc_fragmentation_guard's replacements inside that class are undone first (applied after it); its
    # gate (bgc-fragmentation-guard) binds them.
    for _old, _new in reversed(((_guard.ENUM_OLD, _guard.ENUM_NEW), (_guard.RUN_OLD, _guard.RUN_NEW), (_guard.SEAMS_OLD, _guard.SEAMS_NEW),
                                (_guard.SUMMARY_OLD, _guard.SUMMARY_NEW), (_guard.LOOP_OLD, _guard.LOOP_NEW))):
        assert session_core.count(_new) <= 1
        session_core = session_core.replace(_new, _old)
    for _new, _old in ((_bgc.TAIL_NEW, _bgc.TAIL_OLD), (_bgc.START_NEW, _bgc.START_OLD), (_bgc.STOP_NEW, _bgc.STOP_OLD)):
        assert session_core.count(_new) <= 1
        session_core = session_core.replace(_new, _old)
    normalized = session_core.replace('                EmbeddedPerformanceDiagnostics.Start(generation);\n', '').replace('                    EmbeddedPerformanceDiagnostics.Stop(generation);\n', '')
    assert normalized == session_before, 'Unexpected session policy change'
    assert session_core.index('return EmbeddedSessions.Run(generation') < session_core.index('EmbeddedPerformanceDiagnostics.Start(generation)') < session_core.index('try { Load(options)')
    assert session_core.index('finally\n                {\n                    EmbeddedPerformanceDiagnostics.Stop(generation);') > session_core.index('try { Load(options)')
    source_checks += 3
    assert (expected / unchanged).read_bytes() == (SOURCE / unchanged).read_bytes(), 'UIKit sampler changed'
    source_checks += 1
    source = CANDIDATE or expected
    compiled = {}
    for filename in ('EmbeddedPerformanceDiagnostics.cs', 'EmbeddedLaunchDiagnostics.cs'):
        path = source / 'src/Ryujinx.Common' / filename
        shutil.copyfile(path, work / filename)
        compiled[filename] = sha(path)
    shutil.copyfile(LOCAL / 'test/melonx_performance_diagnostics/Program.cs', work / 'Program.cs')
    compiled['Program.cs'] = sha(work / 'Program.cs')
    (work / 'Probe.csproj').write_text('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><AllowUnsafeBlocks>true</AllowUnsafeBlocks><EnableDefaultCompileItems>false</EnableDefaultCompileItems><EnableNETAnalyzers>false</EnableNETAnalyzers><NuGetAudit>false</NuGetAudit></PropertyGroup><ItemGroup><Compile Include="*.cs" /></ItemGroup></Project>')
    (work / 'global.json').write_text('{"sdk":{"version":"10.0.100","rollForward":"disable"}}')
    (work / 'NuGet.Config').write_text('<configuration><packageSources><clear /></packageSources></configuration>')
    env = os.environ.copy(); env['DOTNET_TieredCompilation'] = '0'
    run = subprocess.run([os.environ.get('DOTNET', 'dotnet'), 'run', '--project', str(work), '-c', 'Release', '-v', 'q'],
                         text=True, capture_output=True, timeout=120, env=env)
    if run.returncode:
        print(run.stdout, run.stderr)
        run.check_returncode()
    result = json.loads(next(line for line in run.stdout.splitlines() if line.startswith('{')))

input_paths = [*native, 'build-utils/melonx/adapt_performance_diagnostics.py',
               'build-utils/melonx/adapt_pipeline_checkpoint_pacing.py',
               'build-utils/melonx/adapt_counter_report_compaction.py',
               'build-utils/melonx/adapt_single_virtual_dependency.py',
               'build-utils/melonx/adapt_fragmented_reads.py', 'build-utils/melonx/adapt_gpu_work_diagnostics.py',
               'build-utils/melonx/adapt_bindless_array_deltas.py', 'build-utils/melonx/adapt_queued_syncpoints.py',
               'build-utils/melonx/adapt_host_qos_pipeline_budget.py',
               'build-utils/melonx/adapt_pipeline_warmup_parity.py', 'build-utils/melonx/adapt_device_short_trim.py',
               'build-utils/melonx/adapt_moltenvk_barrier_ordering.py', 'build-utils/melonx/adapt_descriptor_scratch_all_titles.py',
               'build-utils/melonx/adapt_readback_occupied_attribution.py', 'build-utils/melonx/adapt_pipeline_miss_context.py',
               'build-utils/melonx/adapt_readback_receivers.py', 'build-utils/melonx/adapt_present_source_attribution.py',
               'build-utils/melonx/adapt_teardown_compile_cancel.py', 'build-utils/melonx/adapt_pause_guest_threads.py',
               'build-utils/melonx/adapt_teardown_phase_marks.py',
               'build-utils/melonx/adapt_bgc_keepalive.py', 'build-utils/melonx/adapt_bgc_fragmentation_guard.py',
               'test/melonx_adapter_control.py',
               'test/melonx_performance_diagnostics_test.py', 'test/melonx_performance_diagnostics/Program.cs']
inputs = {}
for path in input_paths:
    file = local(path)
    if not file.exists() and path.startswith('build-utils/melonx/'):
        file = optimization_root / Path(path).name
    inputs[path] = sha(file)
report = dict(result='passed', sourceKind='finalPrepared' if CANDIDATE else 'reconstructedPreparedCandidate',
              physicalDeviceTested=False, gameplayTested=False, fpsGainProven=False,
              sourceChecks=source_checks, resultDetails=result, inputs=inputs,
              upstreamInputs=upstream, preimages=upstream, postimages=postimages,
              compiledSourceInputs=compiled,
              compiledBindings=[dict(productionPath='src/Ryujinx.Common/' + name,
                  reportPath=['compiledSourceInputs', name]) for name in ('EmbeddedPerformanceDiagnostics.cs', 'EmbeddedLaunchDiagnostics.cs')],
              sourceOnlyHooks=NAMES,
              compilationScope='Complete production collector and journal; other hook source composition verified, full NativeAOT compilation remains a separate gate.',
              hostRuntime='dotnet-10.0.100 Release; tiered compilation disabled')
output = LOCAL / 'dist/melonx/performance-diagnostics-checks.json'
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(report))
