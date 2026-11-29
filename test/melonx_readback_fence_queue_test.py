#!/usr/bin/env python3
"""adapt_readback_fence_queue: the syncpoint increment after a read-back into a buffer waits for it, without waiting.

Run on a final preparation (--source), after melonx_adapter_control.control_source proved it is the pinned
preparation plus this adapter exactly. Three parts:

1. Queue (compiled, executed): the regions of the prepared GpuContext, CounterCache, DeferredCounterReport,
   GPFifoClass.Syncpointb, GPFifoDevice.WaitForCommands and ThreedClass.IncrementSyncpoint that the queued syncpoint
   fixture compiles (test/melonx_queued_syncpoints_fixture_test.py, its extraction reused), with that fixture's doubles
   and helpers. The delivered doubles are not edited (receipts pin them): this test adds, in its own copy, what later
   adapters made the regions read (HostSyncFlags.Syncpoint, PaceStrictHostSyncs, DeferredActions, Window) and what this
   adapter reads (Logger.Warning, Renderer.IsSyncSignaled). The two blocks written into SurfaceFlinger.cs (Ryujinx.HLE does not build
   without the LibHac feed) are compiled as they stand in the prepared file, around the prepared AndroidFence.cs, with
   stubs for what they read. Scenarios: test/melonx_readback_fence_queue/Scenarios.cs.
2. Assemblies built from the source given. Manager (test/melonx_readback_fence_queue/Manager.cs): the prepared
   Ryujinx.Graphics.Gpu SynchronizationManager, host and guest views of held increments. Fences (Fences.cs, on a Vulkan
   device, lavapipe here): FenceHolder.IsSignaledNoWait, MultiFenceHolder.IsSignaledNoWait and SyncManager.IsSignaled
   of the prepared Ryujinx.Graphics.Vulkan assembly. The fences are skipped, and said so, without a Vulkan device.
3. Source: the read-back names its sync once, the Library assigns the policy from the title and "readBackFences", the
   option parses, IRenderer's default answers true.

No MoltenVK, Metal, GPU thread of a real title, iPhone or FPS claim.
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
ADAPTERS = ROOT / 'build-utils/melonx'
OWN = ROOT / 'test/melonx_readback_fence_queue'
DELIVERED = ROOT / 'test/melonx_queued_syncpoints'
sys.path.insert(0, str(ADAPTERS))
sys.path.insert(0, str(ROOT / 'test'))
sys.dont_write_bytecode = True
import adapt_readback_fence_queue as adapter  # noqa: E402
import melonx_queued_syncpoints_fixture_test as fixture  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

INPUTS = ['test/melonx_readback_fence_queue_test.py', 'test/melonx_readback_fence_queue/Scenarios.cs',
          'test/melonx_readback_fence_queue/Fences.cs', 'test/melonx_readback_fence_queue/Manager.cs', 'test/melonx_queued_syncpoints_fixture_test.py',
          'test/melonx_queued_syncpoints/Program.cs', 'test/melonx_queued_syncpoints/Boundaries.cs',
          'build-utils/melonx/adapt_readback_fence_queue.py', 'test/melonx_adapter_control.py',
          'native/melonx/EmbeddedGraphicsSettings.cs']

# What the delivered doubles lack for the regions of today's preparation, and for this adapter.
BOUNDARY_PATCHES = (
    ('    public enum HostSyncFlags { None = 0, StrictSyncpoint = 1, Force = 4 }\n',
     '    public enum HostSyncFlags { None = 0, Syncpoint = 1, Strict = 2, StrictSyncpoint = 3, Force = 4 }\n'),
    ('        public static Log Info = new();\n',
     '        public static Log Info = new();\n        public static Log Warning = new();\n'
     '        public static Log Error = new();\n'),
    ('        public void UpdateCounters() => Updates++;\n',
     '        public void UpdateCounters() => Updates++;\n\n'
     '        // The host syncs that have not signaled yet, and how often the GPU thread asked.\n'
     '        public readonly HashSet<ulong> Unsignaled = new();\n        public int Polls;\n'
     '        public bool IsSyncSignaled(ulong id)\n        {\n            Polls++;\n'
     '            lock (Unsignaled) return !Unsignaled.Contains(id);\n        }\n'),
    ('        public void AdvanceSequence() { }\n',
     '        public void AdvanceSequence() { }\n\n        public static bool PaceStrictHostSyncs { get; set; }\n'
     '        public readonly ConcurrentQueue<Action> DeferredActions = new();\n'
     '        public readonly WindowBoundary Window = new();\n'),
    ('        public void IncrementSyncpoint(uint id) => FixtureTrace.Add("inc:" + id);\n',
     '        public void IncrementSyncpoint(uint id) => FixtureTrace.Add("inc:" + id);\n\n'
     '        // The increments the host waiters count before the guest sees them (Syncpoint.Hold / IncrementHeld).\n'
     '        public int Held;\n'
     '        public void HoldSyncpointIncrement(uint id)\n        {\n            Held++;\n'
     '            FixtureTrace.Add("hold:" + id);\n        }\n\n'
     '        public uint IncrementHeldSyncpoint(uint id)\n        {\n'
     '            if (--Held < 0) throw new Exception("an increment published as held was never held");\n'
     '            FixtureTrace.Add("held-inc:" + id);\n            FixtureTrace.Add("inc:" + id);\n            return 0;\n        }\n'),
    ('    public enum LogClass { Gpu }\n', '    public enum LogClass { Gpu, SurfaceFlinger }\n'),
    ('        public void PrintMsg(LogClass logClass, string message) { lock (Lines) Lines.Add(message); }\n',
     '        public void PrintMsg(LogClass logClass, string message) { lock (Lines) Lines.Add(message); }\n'
     '        public void Print(LogClass logClass, string message) => PrintMsg(logClass, message);\n'),
    ('        public void WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout) => FixtureTrace.Add("wait:" + id);\n',
     '        public void WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout) => FixtureTrace.Add("wait:" + id);\n\n'
     '        public Ryujinx.Graphics.Gpu.Synchronization.SyncpointWaiterHandle RegisterCallbackOnSyncpoint(\n'
     '            uint id, uint threshold, Action<Ryujinx.Graphics.Gpu.Synchronization.SyncpointWaiterHandle> callback)\n        {\n'
     '            FixtureTrace.Add("guest-view-callback:" + id + ":" + threshold);\n            callback(null);\n            return null;\n        }\n\n'
     '        // SynchronizationManager\'s host view, as the compositor asks for it.\n'
     '        public Ryujinx.Graphics.Gpu.Synchronization.SyncpointWaiterHandle RegisterHostCallbackOnSyncpoint(\n'
     '            uint id, uint threshold, Action<Ryujinx.Graphics.Gpu.Synchronization.SyncpointWaiterHandle> callback)\n        {\n'
     '            FixtureTrace.Add("host-callback:" + id + ":" + threshold);\n            callback(null);\n            return null;\n        }\n\n'
     '        public bool WaitOnSyncpointForHost(uint id, uint threshold, TimeSpan timeout)\n        {\n'
     '            FixtureTrace.Add("host-wait:" + id + ":" + threshold);\n            return false;\n        }\n'),
    ('    public sealed class FifoBoundary\n',
     '    public sealed class WindowBoundary\n    {\n        public bool IsFrameAvailable => false;\n'
     '        public void SignalFrameReady() => FixtureTrace.Add("frame-ready");\n    }\n\n'
     '    public sealed class FifoBoundary\n'),
    ('        public void Dispose() => FixtureTrace.Add("fifo-dispose");\n',
     '        public void Dispose() => FixtureTrace.Add("fifo-dispose");\n'
     '        public void Interrupt() => FixtureTrace.Add("fifo-interrupt");\n'),
)
# What the prepared AndroidFence.cs (HLE, not buildable without the LibHac feed) reads, with the members it uses.
ANDROID_FENCE_STUBS = '''using System;

namespace Ryujinx.HLE.HOS.Services.Nv.Types
{
    struct NvFence
    {
        public const uint InvalidSyncPointId = uint.MaxValue;
        public uint Id;
        public uint Value;
        public readonly bool IsValid() => Id != InvalidSyncPointId;

        // The guest's view, which AndroidFence itself keeps (the compositor blocks must not reach it).
        public readonly bool Wait(Ryujinx.Graphics.Gpu.GpuContext gpuContext, TimeSpan timeout)
        {
            Ryujinx.Graphics.Gpu.FixtureTrace.Add("guest-view-wait:" + Id + ":" + Value);
            return false;
        }
    }
}

namespace Ryujinx.HLE.HOS.Services.SurfaceFlinger
{
    interface IFlattenable
    {
        uint GetFlattenedSize();
        uint GetFdCount();
        void Flatten(Parcel parcel);
        void Unflatten(Parcel parcel);
    }

    class Parcel
    {
        public void WriteUnmanagedType<T>(ref T value) where T : unmanaged { }
        public T ReadUnmanagedType<T>() where T : unmanaged => default;
    }

    class BufferItem
    {
        public AndroidFence Fence;
    }

    class DeviceBoundary
    {
        public Ryujinx.Graphics.Gpu.GpuContext Gpu;
    }
}
'''
# The two blocks adapt_readback_fence_queue writes into SurfaceFlinger.cs, compiled as they stand in the prepared file.
COMPOSITOR_FRAME = '''using Ryujinx.Common.Logging;
using Ryujinx.Graphics.Gpu;
using System;
using System.Threading;

namespace Ryujinx.HLE.HOS.Services.SurfaceFlinger
{
    class CompositorProbe
    {
        private readonly DeviceBoundary _device;

        public class TextureCallbackInformation
        {
            public BufferItem Item;
        }

        public CompositorProbe(GpuContext context) { _device = new DeviceBoundary { Gpu = context }; }

        public void PostFrameFence(BufferItem item)
        {
                {
%s                }
        }

        public void Acquire(BufferItem item) => AcquireBuffer(new TextureCallbackInformation { Item = item });

%s    }
}
'''
MAIN = '    static void Main(string[] args)\n'
HELPERS = '    internal sealed class Report\n'
PROJECT = ('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
           '<TargetFramework>net10.0</TargetFramework><Nullable>disable</Nullable><ImplicitUsings>disable</ImplicitUsings>'
           '<EnableDefaultCompileItems>false</EnableDefaultCompileItems><TreatWarningsAsErrors>false</TreatWarningsAsErrors>'
           '<NoWarn>CS0169;CS0414;CS0649</NoWarn><NuGetAudit>false</NuGetAudit><AllowUnsafeBlocks>true</AllowUnsafeBlocks>'
           '%s</PropertyGroup><ItemGroup><Compile Include="*.cs" />%s</ItemGroup></Project>')


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def once(text, old, new):
    if text.count(old) != 1:
        raise SystemExit('test: anchor not found exactly once: ' + old[:70])
    return text.replace(old, new)


def run(command, cwd, environment, timeout):
    return subprocess.run(command, cwd=cwd, env=environment, text=True, capture_output=True, timeout=timeout)


def last_json(result, what):
    lines = [line for line in result.stdout.splitlines() if line.startswith('{')]
    if not lines:
        print(result.stdout[-4000:], result.stderr[-4000:])
        raise SystemExit(f'test: no result from the {what}')
    return json.loads(lines[-1])


def queue_part(tree, work, dotnet, environment):
    project = work / 'queue'
    for name, text in fixture.regions(tree, prepared=True).items():
        fixture.write(project / name, text)
    boundaries = fixture.read(DELIVERED / 'Boundaries.cs')
    for old, new in BOUNDARY_PATCHES:
        boundaries = once(boundaries, old, new)
    fixture.write(project / 'Boundaries.cs', boundaries)
    program = fixture.read(DELIVERED / 'Program.cs')
    if program.count(MAIN) != 1 or program.count(HELPERS) != 1:
        raise SystemExit('test: the delivered fixture Program has not the frame expected')
    fixture.write(project / 'Program.cs', program[:program.index(MAIN)] + fixture.read(OWN / 'Scenarios.cs') + '\n' +
                  program[program.index(HELPERS):])
    shutil.copyfile(tree / 'src/Ryujinx.Graphics.Gpu/Synchronization/SyncpointWaiterHandle.cs', project / 'SyncpointWaiterHandle.cs')
    shutil.copyfile(tree / 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/Types/AndroidFence.cs', project / 'AndroidFence.cs')
    fixture.write(project / 'AndroidFenceStubs.cs', ANDROID_FENCE_STUBS)
    surface = fixture.read(tree / adapter.SURFACE)
    if surface.count(adapter.FRAME_FENCE_NEW) != 1 or surface.count(adapter.ACQUIRE_NEW) != 1:
        raise SystemExit('test: the compositor blocks are not in the prepared SurfaceFlinger.cs exactly once')
    fixture.write(project / 'Compositor.cs', COMPOSITOR_FRAME % (adapter.FRAME_FENCE_NEW, adapter.ACQUIRE_NEW))
    fixture.write(project / 'Probe.csproj', PROJECT % ('<DefineConstants>PREPARED_SOURCE</DefineConstants>', ''))
    fixture.write(project / 'NuGet.Config', '<configuration><packageSources><clear /></packageSources></configuration>')
    build = run([dotnet, 'build', str(project), '-c', 'Release', '-nologo'], project, environment, 900)
    if build.returncode:
        print(build.stdout[-8000:], build.stderr[-4000:])
        raise SystemExit('test: the queue regions do not build')
    result = run([dotnet, str(project / 'bin/Release/net10.0/Probe.dll')], project, environment, 600)
    outcome = last_json(result, 'queue scenarios')
    outcome['exit'] = result.returncode
    return outcome


def fence_part(tree, work, dotnet, environment):
    output = work / 'assemblies'
    for name in ('Ryujinx.Graphics.Vulkan', 'Ryujinx.Graphics.Gpu'):
        build = run([dotnet, 'build', str(tree / f'src/{name}/{name}.csproj'), '-c', 'Release', '-nologo', '-o', str(output),
                     '-p:CopyLocalLockFileAssemblies=true'], tree, environment, 1800)
        if build.returncode:
            print(build.stdout[-8000:], build.stderr[-4000:])
            raise SystemExit(f'test: the prepared {name} project does not build')
    project = work / 'fences'
    shutil.copytree(OWN, project, ignore=lambda _, names: [name for name in names if name not in ('Fences.cs', 'Manager.cs')])
    references = ''.join(f'<Reference Include="{path.stem}"><HintPath>{path}</HintPath></Reference>'
                         for path in sorted(output.glob('*.dll')))
    fixture.write(project / 'Probe.csproj', PROJECT % ('', references))
    fixture.write(project / 'NuGet.Config', '<configuration><packageSources><clear /></packageSources></configuration>')
    build = run([dotnet, 'build', str(project), '-c', 'Release', '-nologo'], project, environment, 900)
    if build.returncode:
        print(build.stdout[-8000:], build.stderr[-4000:])
        raise SystemExit('test: the fence probe does not build')
    lavapipe = Path('/opt/lavapipe/lvp_icd.json')
    if lavapipe.is_file() and 'VK_ICD_FILENAMES' not in environment and 'VK_DRIVER_FILES' not in environment:
        environment = dict(environment, VK_ICD_FILENAMES=str(lavapipe))
    result = run([dotnet, str(project / 'bin/Release/net10.0/Probe.dll')], project, environment, 600)
    outcome = last_json(result, 'fence probe')
    outcome['exit'] = result.returncode
    return outcome


def source_part(tree):
    checks = []

    def check(condition, message):
        checks.append(message)
        if not condition:
            raise SystemExit('FAIL: ' + message)

    dma = fixture.read(tree / adapter.DMA)
    check(dma.count('_context.NoteBufferReadBack(readBackSync);') == 1 and
          dma.index('ulong readBackSync = _context.SyncNumber;') < dma.index('_context.NoteBufferReadBack(readBackSync);') <
          dma.index('_bufferReadBacks++;'), 'the read-back into a buffer names the sync that seals its copy, once')
    check(dma.count('NoteBufferReadBack') == 2, 'no other DMA path names a sync (the strict read-back into a texture is untouched)')
    library = fixture.read(tree / adapter.LIBRARY)
    check(library.count('GpuContext.QueueSyncpointsBehindReadBacks = hogwarts && EmbeddedGraphics.ReadBackFences;') == 1,
          'the Library assigns the policy from the launched title and the option')
    settings = fixture.read(ROOT / 'native/melonx/EmbeddedGraphicsSettings.cs')
    check(settings.count('internal bool ReadBackFences = true;') == 1 and
          settings.count('case "readBackFences": settings.ReadBackFences = property.Value.GetBoolean(); break;') == 1,
          '"readBackFences" parses, true by default')
    prepared_settings = tree / 'src/Ryujinx.Library/EmbeddedGraphicsSettings.cs'
    check(not prepared_settings.exists() or fixture.read(prepared_settings) == settings,
          'the prepared settings file is the repository one')
    renderer = fixture.read(tree / adapter.IRENDERER)
    check(renderer.count('bool IsSyncSignaled(ulong id) => true;') == 1, 'a renderer that cannot tell answers true (nothing delayed)')
    threaded = fixture.read(tree / adapter.THREADED)
    check(threaded.count('return _baseRenderer.IsSyncSignaled(id);') == 1, 'the threaded renderer asks the backend directly')
    sync = fixture.read(tree / adapter.SYNC)
    signaled = sync[sync.index('        public bool IsSignaled(ulong id)'):sync.index('        public void Wait(ulong id)')]
    check('WaitForFences' not in signaled and 'lock (handle)' not in signaled and 'Monitor.TryEnter(handle)' in signaled,
          'SyncManager.IsSignaled never waits for a fence nor for a handle a reader holds')
    fence = fixture.read(tree / adapter.FENCE)
    body = fence[fence.index('        internal bool IsSignaledNoWait()'):fence.index('        // RewindBox (adapt_fence_status)')]
    check('AcquireLock()' not in body.replace('TryAcquireLock()', '') and 'WaitAllIndefinitely' not in body,
          'FenceHolder.IsSignaledNoWait tries the lock, never spins or waits')
    surface = fixture.read(tree / adapter.SURFACE)
    check('.RegisterCallback(_device.Gpu' not in surface and '.WaitForever(' not in surface and
          surface.count('RegisterHostCallbackOnSyncpoint(frameFence.Id, frameFence.Value, frameReady);') == 1 and
          surface.count('WaitOnSyncpointForHost(fence.Id, fence.Value, timeout)') == 1,
          'the compositor asks as the host: frame fence callback and the blocking wait of the frame acquired at presentation')
    hle = [path for path in (tree / 'src/Ryujinx.HLE').rglob('*.cs') if 'obj' not in path.parts and 'bin' not in path.parts]
    callers = sorted(path.relative_to(tree).as_posix() for path in hle if 'Fence.RegisterCallback(' in fixture.read(path))
    waits = sorted(path.relative_to(tree).as_posix() for path in hle if 'Fence.WaitForever(' in fixture.read(path))
    check(callers == [] and waits == ['src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/BufferItemConsumer.cs'],
          'no other AndroidFence callback; the only other WaitForever is BufferItemConsumer\'s optional one')
    consumer = fixture.read(tree / 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/BufferItemConsumer.cs')
    acquirers = [path.relative_to(tree).as_posix() for path in hle if 'waitForFence: true' in fixture.read(path) or
                 '.AcquireBuffer(out' in fixture.read(path) and ', true)' in fixture.read(path)]
    check('bool waitForFence = false' in consumer and acquirers == [], 'which no caller asks for (waitForFence stays false)')
    manager = fixture.read(tree / adapter.MANAGER)
    check(manager.count('private bool WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout, bool host)') == 1 and
          manager.count('return WaitOnSyncpoint(id, threshold, timeout, host: false);') == 1 and
          manager.count('return WaitOnSyncpoint(id, threshold, timeout, host: true);') == 1 and
          manager.count('? RegisterHostCallbackOnSyncpoint(id, threshold, _ => waitEvent.Set())') == 1,
          'WaitOnSyncpointForHost is the delivered wait on the host view; WaitOnSyncpoint keeps the guest view')
    wait = manager[manager.index('private bool WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout, bool host)'):
                   manager.index('public enum ProgressWaitOutcome')]
    check('_syncpoints[id].UnregisterCallback(info)' not in wait and wait.count('UnregisterCallback(id, info);') == 2,
          'a wait that gives up withdraws its callback through the manager (a host callback is in its own list)')
    check(fixture.read(tree / 'src/Ryujinx.Graphics.Gpu/Synchronization/Syncpoint.cs').count('Hold') == 0 and
          sha((tree / 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/Types/AndroidFence.cs').read_bytes()) ==
          'e2b4d7f25e8f19f418f48702ee9f35735bb03e10612f7376a5fe70f2914b0e78',
          'Syncpoint.cs and AndroidFence.cs are the upstream files (no new member of the prepared source)')
    context = fixture.read(tree / adapter.CONTEXT)
    check(context.count('Synchronization.IncrementSyncpoint(') == 1 and context.count('IncrementQueuedSyncpoint(entry.Syncpoint);') == 2,
          'every way out of the FIFO publishes through IncrementQueuedSyncpoint (held ones as held)')
    check(context.count('oldest {_oldestQueuedSyncpointMs:F1} ms");\n') == 1, 'the queue\'s journal line still ends with "oldest"')
    return checks


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', type=Path, required=True, help='final preparation (adapt_readback_fence_queue applied)')
    parser.add_argument('--report', type=Path, default=ROOT / 'dist/melonx/readback-fence-queue-checks.json')
    args = parser.parse_args()
    tree = args.source.resolve()
    holder = []
    _, bound = control_source(tree, 'adapt_readback_fence_queue', holder)
    for temporary in holder:
        temporary.cleanup()
    if not bound:
        raise SystemExit('test: the source is not a final preparation containing adapt_readback_fence_queue')
    dotnet = os.environ.get('DOTNET', 'dotnet')
    environment = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1', DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    source = source_part(tree)
    with tempfile.TemporaryDirectory(prefix='melonx-readback-fence-queue-') as temporary:
        work = Path(temporary)
        sdk = run([dotnet, '--version'], work, environment, 120).stdout.strip()
        queue = queue_part(tree, work, dotnet, environment)
        fences = fence_part(tree, work, dotnet, environment)
    queue_passed = queue['exit'] == 0 and not queue['failed']
    fences_skipped = 'skipped' in fences
    manager_part = fences.pop('manager')
    fences_passed = (fences_skipped or not fences['failed']) and not manager_part['failed'] and fences['exit'] == 0
    passed = queue_passed and fences_passed
    report = dict(
        result='passed' if passed else 'failed', sdk=sdk, finalPreparationBound=True,
        physicalDeviceTested=False, gameplayTested=False, fpsGainProven=False,
        queue=dict(scenarios=queue['scenarios'], passed=len(queue['passed']), failed=queue['failed'], checks=queue['checks']),
        fences=fences, manager=manager_part, sourceChecks=len(source),
        postimages={name: sha((tree / name).read_bytes()) for name in adapter.BASELINE},
        inputs={path: sha((ROOT / path).read_bytes()) for path in INPUTS},
        limitation='Queue: compiled regions of the final preparation with doubles for the host sync, the renderer, the '
                   'syncpoint manager and the counter events. Fences: the prepared Vulkan assembly on a host Vulkan device '
                   '(lavapipe), internal types by reflection, no renderer. No MoltenVK, Metal or device: whether Hogwarts '
                   'Legacy polls its fence, and frames per second, are known only from a device run.')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + '\n')
    for name in queue['failed']:
        print('FAILED: ' + name)
    for name in fences.get('failed', []) + manager_part['failed']:
        print('FAILED (assemblies): ' + name)
    print(f"{report['result'].upper()}: queue {len(queue['passed'])}/{queue['scenarios']} scenarios, {queue['checks']} checks; "
          f"manager {manager_part['checks']} checks; "
          f"fences {'skipped (' + fences['skipped'] + ')' if fences_skipped else str(fences['checks']) + ' checks on ' + fences['device']}; "
          f"{len(source)} source checks; SDK {sdk}; report {args.report}")
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
