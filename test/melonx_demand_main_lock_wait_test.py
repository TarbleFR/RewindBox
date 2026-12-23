#!/usr/bin/env python3
"""adapt_demand_main_lock_wait: the demand thread's lookup in the main pipeline cache waits for a busy main lock (300 ms at
most) instead of compiling again in its own cache what main holds; the background worker is only counted.

Run on a final preparation (--source), after melonx_adapter_control.control_source proved it is the pinned preparation
plus this adapter exactly. Two parts:
1. Source (the final files): both TryCreateFromMainCache take the wait flag, try main as before, then hand a busy first
   try to EnterMainLookupAfterBusy, leave its wait out of the build journal, and keep the same FAIL_ON_COMPILE_REQUIRED
   lookup, ExitMainCreation and count; both callers pass IsDemandCache(cache) and keep the same own-cache fallback;
   IsDemandCache is the last worker cache; the pause records the summary; tools/melonx/frame_report.py lists the line.
2. Assembly: Ryujinx.Graphics.Vulkan built from the source given, then (test/melonx_demand_main_lock_wait/Probe.cs)
   MainLookupLockWait.Wait against a real System.Threading.Lock held by other threads (free, released in time, past the
   bound, a holder announced before and during the wait, counters, the summary line), and the manager's glue on an
   instance without a device (demand cache, background worker never waits, wait then main, side cache for an announced
   holder, the bound, a disposed manager).
No device or FPS claim: what the waits give in Hogwarts Legacy is in the line a device run prints.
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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'build-utils/melonx'))
sys.path.insert(0, str(ROOT / 'test'))
sys.dont_write_bytecode = True
import adapt_demand_main_lock_wait as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

INPUTS = ['test/melonx_demand_main_lock_wait_test.py', 'test/melonx_demand_main_lock_wait/Probe.cs',
          'build-utils/melonx/adapt_demand_main_lock_wait.py', 'test/melonx_adapter_control.py', 'tools/melonx/frame_report.py']
PROJECT = ('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework>'
           '<Nullable>disable</Nullable><ImplicitUsings>disable</ImplicitUsings><NuGetAudit>false</NuGetAudit>'
           '<AllowUnsafeBlocks>true</AllowUnsafeBlocks><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup>'
           '<ItemGroup><Compile Include="Probe.cs" />%s</ItemGroup></Project>')
checks = []


def check(condition, message):
    checks.append(message)
    if not condition:
        raise SystemExit('FAIL: ' + message)


def read(path):
    return Path(path).read_text(encoding='utf-8-sig')


def member(text, signature):
    at = text.index(signature)
    i = text.index('{', at) + 1
    depth = 1
    while depth:
        depth += {'{': 1, '}': -1}.get(text[i], 0)
        i += 1
    return text[at:i]


def in_order(text, *parts):
    at = -1
    for part in parts:
        found = text.find(part, at + 1)
        if found < 0:
            return False
        at = found
    return True


def source_part(control, tree):
    state = read(tree / adapter.STATE)
    for info, kind in (('GraphicsPipelineCreateInfo', 'Graphics'), ('ComputePipelineCreateInfo', 'Compute')):
        lookup = member(state, f'private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, {info}* info')
        check('Pipeline* handle,\n            bool waitForMain)' in lookup, f'{kind}: the lookup takes the wait flag')
        check(in_order(lookup, 'WaitForMainLoadOnWorker();', 'if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation)',
                       'return Result.PipelineCompileRequired;',
                       'if (!gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))',
                       'gd.PipelineCacheManager.EnterMainLookupAfterBusy(', 'gd.PipelineCreationLock, waitForMain, out target, out long lockWaitTicks);',
                       '_mainLoadWaitTicks += lockWaitTicks;', 'if (!entered)', 'return Result.PipelineCompileRequired;',
                       'PipelineCreateFlags.CreateFailOnPipelineCompileRequiredBitExt',
                       f'gd.Api.Create{kind}Pipelines(device, target, 1, info, null, handle);', 'finally',
                       'gd.PipelineCacheManager.ExitMainCreation(gd.PipelineCreationLock, target);',
                       'NoteMainCacheLookup(result == Result.Success);'),
              f'{kind}: the first try as before, a busy one handed over (its wait left out of the build journal), then the same lookup')
        control_lookup = member(read(control / adapter.STATE),
                                f'private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, {info}* info')
        tail = lambda text: text[text.index('PipelineCreateFlags flags = info->Flags;'):]
        check(tail(lookup) == tail(control_lookup), f'{kind}: the lookup in main itself is the control\'s')
        caller = (f'result = TryCreateFromMainCache(gd, device, &pipelineCreateInfo, &pipelineHandle,\n'
                  f'                        gd.PipelineCacheManager.IsDemandCache(cache)); // RewindBox (adapt_demand_main_lock_wait)\n\n'
                  f'                    if (result != Result.Success)\n                    {{\n'
                  f'                        result = gd.Api.Create{kind}Pipelines(device, cache, 1, &pipelineCreateInfo, null, &pipelineHandle);\n'
                  f'                        PipelineCacheManager.WorkerCompiledOwn = result == Result.Success;')
        check(state.count(caller) == 1, f'{kind}: the caller passes IsDemandCache(cache) and keeps its own-cache fallback')
    check(state.count('TryCreateFromMainCache(gd, device, &pipelineCreateInfo, &pipelineHandle') == 2, 'two callers only')
    check(len(state) - len(read(control / adapter.STATE)) < 2600, 'PipelineState.cs: the lookup and the callers only')

    manager = read(tree / adapter.MANAGER)
    demand = member(manager, 'internal bool IsDemandCache(PipelineCache cache)')
    check('_workerStates[_workerStates.Length - 1].Cache.Handle' in demand, 'the demand cache is the last worker cache')
    after = member(manager, 'internal bool EnterMainLookupAfterBusy(Lock mainLock, bool wait, out PipelineCache target, out long waitedTicks)')
    check(in_order(after, 'Interlocked.Increment(ref MainLookupLockWait.Busy);', 'if (wait && !_disposed)',
                   '_disposed || Volatile.Read(ref _mainCheckpointHolders) != 0',
                   'MainLookupLockWait.Wait(mainLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks);',
                   'if (outcome == 1)', 'target = MainCache;', 'else if (outcome == 0 && !_disposed)',
                   'entered = EnterMainCreation(mainLock, true, out target);', 'return entered;'),
          'busy tries counted; only a waiting thread waits; a holder announced: the side cache through EnterMainCreation')
    wait = member(manager, 'internal static int Wait(Lock mainLock, Func<bool> stop, long boundTicks, out long waitedTicks)')
    check(in_order(wait, 'if (stop())', 'outcome = 0;', 'if (mainLock.TryEnter(1))', 'outcome = 1;', '>= boundTicks', 'outcome = -1;'),
          'the wait: announced holder first, then the lock every millisecond, then the bound')
    check('internal const int BoundMs = 300;' in manager, 'the bound: 300 ms')
    pause = member(manager, 'public void CheckpointMainOnPause()')
    check(in_order(pause, 'LogBuildSummaryOnPause();', 'Record("pipelineCache", "mainLookupWaits",', 'MainLookupLockWait.Summary()'),
          'the pause records the summary in the engine journal')
    check(manager.count('MainLookupLockWait.Summary()') == 2, 'the summary: at the first busy try and every 64, and at pause')
    check(set(adapter.BASELINE) == {adapter.STATE, adapter.MANAGER}, 'two files only')
    report = read(ROOT / 'tools/melonx/frame_report.py')
    check("\"Main pipeline cache busy at a worker lookup's first try\"" in report, 'tools/melonx/frame_report.py lists the line')


def assembly_part(tree, work, dotnet, environment):
    output = work / 'assemblies'
    build = subprocess.run([dotnet, 'build', str(tree / 'src/Ryujinx.Graphics.Vulkan/Ryujinx.Graphics.Vulkan.csproj'), '-c', 'Release',
                            '-nologo', '-o', str(output), '-p:CopyLocalLockFileAssemblies=true'], cwd=tree, env=environment, text=True,
                           capture_output=True, timeout=2400)
    if build.returncode:
        print(build.stdout[-6000:], build.stderr[-3000:])
        raise SystemExit('FAIL: the prepared Ryujinx.Graphics.Vulkan does not build')
    project = work / 'probe'
    project.mkdir()
    shutil.copyfile(ROOT / 'test/melonx_demand_main_lock_wait/Probe.cs', project / 'Probe.cs')
    references = ''.join(f'<Reference Include="{p.stem}"><HintPath>{p}</HintPath></Reference>' for p in sorted(output.glob('*.dll')))
    (project / 'Probe.csproj').write_text(PROJECT % references)
    (project / 'NuGet.Config').write_text('<configuration><packageSources><clear /></packageSources></configuration>')
    build = subprocess.run([dotnet, 'build', str(project), '-c', 'Release', '-nologo'], cwd=project, env=environment, text=True,
                           capture_output=True, timeout=900)
    if build.returncode:
        print(build.stdout[-6000:], build.stderr[-3000:])
        raise SystemExit('FAIL: the probe does not build')
    run = subprocess.run([dotnet, str(project / 'bin/Release/net10.0/Probe.dll')], cwd=project, env=environment, text=True,
                         capture_output=True, timeout=600)
    lines = [line for line in run.stdout.splitlines() if line.startswith('{')]
    if not lines:
        print(run.stdout[-3000:], run.stderr[-3000:])
        raise SystemExit('FAIL: no probe result')
    outcome = json.loads(lines[-1])
    outcome['exit'] = run.returncode
    return outcome


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', type=Path, required=True, help='final preparation (adapt_demand_main_lock_wait applied)')
    parser.add_argument('--report', type=Path, default=ROOT / 'dist/melonx/demand-main-lock-wait-checks.json')
    args = parser.parse_args()
    tree = args.source.resolve()
    holder = []
    control, bound = control_source(tree, 'adapt_demand_main_lock_wait', holder)
    try:
        check(bound, 'the source is a final preparation containing adapt_demand_main_lock_wait')
        source_part(control, tree)
    finally:
        for temporary in holder:
            temporary.cleanup()
    dotnet = os.environ.get('DOTNET', 'dotnet')
    environment = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1', DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    with tempfile.TemporaryDirectory(prefix='melonx-demand-main-lock-wait-') as temporary:
        sdk = subprocess.run([dotnet, '--version'], cwd=temporary, env=environment, text=True, capture_output=True).stdout.strip()
        probe = assembly_part(tree, Path(temporary), dotnet, environment)
    passed = probe['exit'] == 0 and not probe['failed']
    report = dict(result='passed' if passed else 'failed', sdk=sdk, finalPreparationBound=True, physicalDeviceTested=False,
                  sourceChecks=len(checks), probe=probe,
                  postimages={name: hashlib.sha256((tree / name).read_bytes()).hexdigest() for name in adapter.BASELINE},
                  inputs={path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest() for path in INPUTS},
                  limitation='Source structure of the final files, the wait against a real lock and the manager glue of the built '
                             'assembly without a device. How often the main lock is busy for the demand thread in Hogwarts Legacy, '
                             'and what the waits give, is known only from a device run.')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + '\n')
    for name in probe['failed']:
        print('FAILED: ' + name)
    print(f"{report['result'].upper()}: {len(checks)} source checks, probe {probe['checks']} checks; SDK {sdk}; report {args.report}")
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
