#!/usr/bin/env python3
"""adapt_guest_flush_wait_attribution: the waits a thread makes for the GPU before reading back what it wrote are timed
and attributed, nothing else changes.

Run on a final preparation (--source), after melonx_adapter_control.control_source proved it is the pinned
preparation plus this adapter exactly. Two parts:
1. Source (the final files): Buffer.ExternalFlush records the access before the page alignment and clears it in a
   finally around the same WaitForAndFlushRanges call; WaitForAndFlushRanges times the same WaitSync and attributes it
   between the wait and the same RemoveRangesAndFlush; TextureGroupHandle.Sync times its same WaitSync; the wait that
   ends a window takes its line under the lock and a pool thread writes it; the wait and flush calls themselves are
   those of the preparation before the adapter; GpuContext.cs is not edited.
2. Assembly: Ryujinx.Graphics.Gpu built from the source given, GuestFlushWaits called by reflection
   (test/melonx_guest_flush_wait_attribution/Probe.cs): already-signalled waits, true and page sharing, syncs behind,
   the four heaviest signatures, the 64-signature table, per-thread signatures and access, a texture wait, exact counts
   under concurrency, the window a wait ends, the 240-line budget.
Diagnostics only: no wait, flush, range or sync is changed, and none is claimed. No device or FPS claim.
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
import adapt_guest_flush_wait_attribution as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

INPUTS = ['test/melonx_guest_flush_wait_attribution_test.py', 'test/melonx_guest_flush_wait_attribution/Probe.cs',
          'build-utils/melonx/adapt_guest_flush_wait_attribution.py', 'test/melonx_adapter_control.py',
          'tools/melonx/frame_report.py']
PROJECT = ('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework>'
           '<Nullable>disable</Nullable><ImplicitUsings>disable</ImplicitUsings><NuGetAudit>false</NuGetAudit>'
           '<EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup><ItemGroup><Compile Include="Probe.cs" />'
           '%s</ItemGroup></Project>')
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
    buffer = read(tree / adapter.BUFFER)
    flush = member(buffer, 'public void ExternalFlush(ulong address, ulong size)')
    check(in_order(flush, 'GuestFlushWaits.SetAccess(address, size);', 'try', '(address, size) = PageAlign(address, size);',
                   'ranges.WaitForAndFlushRanges(address, size);', 'finally', 'GuestFlushWaits.ClearAccess();'),
          'ExternalFlush records the access before the alignment and clears it in a finally')
    check(flush.count('WaitForAndFlushRanges(') == 1 and flush.count('PageAlign(') == 1, 'the same single flush call')

    ranges = read(tree / adapter.RANGES)
    wait = member(ranges, 'public void WaitForAndFlushRanges(ulong address, ulong size)')
    check(in_order(wait, 'long waitStart = System.Diagnostics.Stopwatch.GetTimestamp();',
                   '_context.Renderer.WaitSync(currentSync + (ulong)highestDiff);',
                   'GuestFlushWaits.NoteBuffer(_parent, overlaps, rangeCount, currentSync, address, size,',
                   'RemoveRangesAndFlush(overlaps, rangeCount, highestDiff, currentSync, address, endAddress);'),
          'the wait is timed and attributed between the same WaitSync and the same flush')
    check(ranges.count('static class GuestFlushWaits') == 1 and ranges.count('[ThreadStatic]') == 2,
          'one attribution class, its access per thread')
    control_wait = member(read(control / adapter.RANGES), 'public void WaitForAndFlushRanges(ulong address, ulong size)')
    stripped = '\n'.join(line for line in wait.splitlines()
                         if 'adapt_guest_flush_wait_attribution' not in line and 'waitStart' not in line and
                         'GuestFlushWaits' not in line)
    check(stripped == control_wait, 'WaitForAndFlushRanges is the control plus the timing and the attribution only')

    handle = read(tree / adapter.HANDLE)
    sync = member(handle, 'public bool Sync(GpuContext context)')
    check(in_order(sync, 'if (diff > 0)', 'long waitStart = System.Diagnostics.Stopwatch.GetTimestamp();',
                   'context.Renderer.WaitSync(sync);', 'GuestFlushWaits.NoteTexture(_group.Storage, Offset, Size, (ulong)diff,',
                   'if ((long)(_modifiedSync - sync) > 0)'),
          'TextureGroupHandle.Sync times and attributes its same wait')
    control_sync = member(read(control / adapter.HANDLE), 'public bool Sync(GpuContext context)')
    check('\n'.join(line for line in sync.splitlines() if 'waitStart' not in line and 'GuestFlushWaits' not in line) == control_sync,
          'Sync is the control plus the timing and the attribution only')

    note = member(ranges, 'private static void Note(bool texture,')
    check(in_order(note, 'lock (_lock)', 'Record(', 'else if (stamp - _windowStart >= WindowTicks)', 'line = TakeWindow(stamp);',
                   'NoteGuestFlushWaits(line);') and note.count('Logger') == 0,
          'the wait that ends a window takes its line under the lock and writes it after')
    write = member(ranges, 'private static void NoteGuestFlushWaits(string line)')
    check('if (line != null)' in write and write.count('Logger.Warning?.Print(') == 1 and
          in_order(write, 'System.Threading.ThreadPool.UnsafeQueueUserWorkItem(', 'Logger.Warning?.Print(', 'preferLocal: false'),
          'a line only when the window had waits, written by a pool thread (not under the range list\'s lock)')
    check(set(adapter.BASELINE) == {adapter.RANGES, adapter.HANDLE, adapter.BUFFER}, 'three files only (GpuContext.cs untouched)')
    report = read(ROOT / 'tools/melonx/frame_report.py')
    check("'Guest flush waits over '" in report, 'tools/melonx/frame_report.py lists the new lines')


def assembly_part(tree, work, dotnet, environment):
    output = work / 'assemblies'
    build = subprocess.run([dotnet, 'build', str(tree / 'src/Ryujinx.Graphics.Gpu/Ryujinx.Graphics.Gpu.csproj'), '-c', 'Release', '-nologo',
                            '-o', str(output), '-p:CopyLocalLockFileAssemblies=true'], cwd=tree, env=environment, text=True,
                           capture_output=True, timeout=1800)
    if build.returncode:
        print(build.stdout[-6000:], build.stderr[-3000:])
        raise SystemExit('FAIL: the prepared Ryujinx.Graphics.Gpu does not build')
    project = work / 'probe'
    project.mkdir()
    shutil.copyfile(ROOT / 'test/melonx_guest_flush_wait_attribution/Probe.cs', project / 'Probe.cs')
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
    parser.add_argument('--source', type=Path, required=True, help='final preparation (adapt_guest_flush_wait_attribution applied)')
    parser.add_argument('--report', type=Path, default=ROOT / 'dist/melonx/guest-flush-wait-attribution-checks.json')
    args = parser.parse_args()
    tree = args.source.resolve()
    holder = []
    control, bound = control_source(tree, 'adapt_guest_flush_wait_attribution', holder)
    try:
        check(bound, 'the source is a final preparation containing adapt_guest_flush_wait_attribution')
        source_part(control, tree)
    finally:
        for temporary in holder:
            temporary.cleanup()
    dotnet = os.environ.get('DOTNET', 'dotnet')
    environment = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1', DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    with tempfile.TemporaryDirectory(prefix='melonx-guest-flush-wait-attribution-') as temporary:
        sdk = subprocess.run([dotnet, '--version'], cwd=temporary, env=environment, text=True, capture_output=True).stdout.strip()
        probe = assembly_part(tree, Path(temporary), dotnet, environment)
    passed = probe['exit'] == 0 and not probe['failed']
    report = dict(result='passed' if passed else 'failed', sdk=sdk, finalPreparationBound=True, physicalDeviceTested=False,
                  behaviourChanged=False, sourceChecks=len(checks), probe=probe,
                  postimages={name: hashlib.sha256((tree / name).read_bytes()).hexdigest() for name in adapter.BASELINE},
                  inputs={path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest() for path in INPUTS},
                  limitation='Source structure of the final files and the attribution class of the built assembly. Which '
                             'buffers, textures and threads hold the waits in Hogwarts Legacy is known only from a device run.')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + '\n')
    for name in probe['failed']:
        print('FAILED: ' + name)
    print(f"{report['result'].upper()}: {len(checks)} source checks, probe {probe['checks']} checks; SDK {sdk}; report {args.report}")
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
