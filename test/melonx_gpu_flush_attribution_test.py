#!/usr/bin/env python3
"""adapt_gpu_flush_attribution: the texture flushes the GPU thread waits for are counted, timed and attributed.

Run on a final preparation (--source), after melonx_adapter_control.control_source proved it is the pinned
preparation plus this adapter exactly. Two parts:
1. Source (the final files): every tracked guest-memory access of DmaClass.DmaCopy is named before it runs (source
   read, destination read, both destination writes, line copies, constant fill) and set back to "DMA (other)" after
   the reads; LaunchDma names "DMA (other)" before the copy and clears the site in a finally; the destination read is
   timed as the source read; TextureGroup.FlushAction times its action on the GPU thread only and attributes it after
   the read-back count; the DMA summary line gains the two counts and still prints the read-back counts before them.
2. Assembly: Ryujinx.Graphics.Gpu built from the source given, the attribution helpers of the prepared TextureGroup
   called by reflection (test/melonx_gpu_flush_attribution/Probe.cs): access names, an 8-signature budget, exact
   counters under concurrency, a per-thread site.
Diagnostics only: no behaviour of the copies or flushes is changed, and none is claimed. No device or FPS claim.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'build-utils/melonx'))
sys.path.insert(0, str(ROOT / 'test'))
sys.dont_write_bytecode = True
import adapt_gpu_flush_attribution as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

INPUTS = ['test/melonx_gpu_flush_attribution_test.py', 'test/melonx_gpu_flush_attribution/Probe.cs',
          'build-utils/melonx/adapt_gpu_flush_attribution.py', 'test/melonx_adapter_control.py', 'tools/melonx/frame_report.py']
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


def preceded(body, access, site, window=6):
    """Each occurrence of `access` in `body` has `site` assigned within the `window` lines before it."""
    lines = body.splitlines()
    hits = [i for i, line in enumerate(lines) if access in line]
    return bool(hits) and all(any(f'GuestAccessSite = Image.TextureGroup.{site};' in line for line in lines[max(0, i - window):i])
                              for i in hits)


def source_part(tree):
    dma = read(tree / adapter.DMA)
    copy = member(dma, 'private void DmaCopy(int argument)')
    check(preceded(copy, 'memoryManager.GetReadOnlyRegion(', 'GuestAccessSourceRead'), 'the source read is named')
    check(preceded(copy, 'memoryManager.ReadInto(', 'GuestAccessDestinationRead'), 'the destination read is named')
    check(preceded(copy, 'memoryManager.Write(dstGpuVa + (ulong)dstBaseOffset, srcSpan);', 'GuestAccessDestinationWrite', 2) and
          preceded(copy, 'memoryManager.Write(dstGpuVa + (ulong)dstBaseOffset, dstSpan);', 'GuestAccessDestinationWrite', 12) and
          preceded(copy, 'memoryManager.WriteUntracked(dstGpuVa + (ulong)dstBaseOffset, dstSpan);', 'GuestAccessDestinationWrite', 8),
          'both destination writes are named')
    check(preceded(copy, 'BufferCache.ClearBuffer(', 'GuestAccessFill', 2), 'the constant fill is named')
    check(all(preceded(copy, call, 'GuestAccessLineCopy', 14) for call in
              ('CopyGobBlockLinearToLinear(', 'CopyGobLinearToBlockLinear(', 'BufferCache.CopyBuffer(')), 'the line copies are named')
    check(copy.count('GuestAccessSite = Image.TextureGroup.GuestAccessDmaOther;') == 2, 'reads give the site back to "DMA (other)"')
    reads = copy[copy.index('GuestAccessDestinationRead;'):copy.index('_slowDestinationReads++;')]
    check(reads.index('long destinationReadStart = Stopwatch.GetTimestamp();') < reads.index('SignalPreciseRead(') <
          reads.index('memoryManager.ReadInto(') < reads.index('Stopwatch.GetTimestamp() - destinationReadStart > SlowGuestAccessTicks'),
          'the destination read is timed as the source read (2 ms)')
    launch = member(dma, 'private void LaunchDma(int argument)')
    check(launch.index('GuestAccessSite = Image.TextureGroup.GuestAccessDmaOther;') < launch.index('try') <
          launch.index('DmaCopy(argument);') < launch.index('finally') <
          launch.index('GuestAccessSite = Image.TextureGroup.GuestAccessNone;') < launch.index('ReleaseSemaphore(argument);'),
          'LaunchDma clears the site after the copy, in a finally')
    check(dma.count('GuestAccessSite =') == 10, 'no other site assignment in DmaClass (8 in DmaCopy, 2 in LaunchDma)')
    summary = member(dma, 'private void NoteGuestMemoryCopy(')
    check('slowWrites {_slowDestinationWrites}, slowDestinationReads {_slowDestinationReads}; gpuSourceCopies' in summary and
          summary.index('blockLinear {_slowReadsBySource[3]}); ') < summary.index('GPU-thread texture flushes ') and
          summary.rstrip().endswith('}'), 'the DMA summary line gains the two counts')
    group = read(tree / adapter.GROUP)
    flush = member(group, 'public void FlushAction(TextureGroupHandle handle, ulong address, ulong size)')
    check(flush.index('if (!handle.Modified)') < flush.index('long gpuThreadStart = isGpuThread ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;') <
          flush.index('_context.Renderer.BackgroundContextAction(') < flush.index('NoteReadBackFlush(readBackStart, isGpuThread);') <
          flush.index('NoteGpuThreadFlush(gpuThreadStart, address, size);'),
          'FlushAction times its action on the GPU thread only, a modified handle only, after the read-back count')
    note = member(group, 'private void NoteGpuThreadFlush(long start, ulong address, ulong size)')
    check(note.count('Logger.Warning?.Print(') == 1 and 'if (number != 0)' in note, 'one line per new signature, within the budget')
    report = read(ROOT / 'tools/melonx/frame_report.py')
    check("'GPU-thread texture flush #'" in report, 'tools/melonx/frame_report.py lists the new lines')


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
    shutil.copyfile(ROOT / 'test/melonx_gpu_flush_attribution/Probe.cs', project / 'Probe.cs')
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
    parser.add_argument('--source', type=Path, required=True, help='final preparation (adapt_gpu_flush_attribution applied)')
    parser.add_argument('--report', type=Path, default=ROOT / 'dist/melonx/gpu-flush-attribution-checks.json')
    args = parser.parse_args()
    tree = args.source.resolve()
    holder = []
    _, bound = control_source(tree, 'adapt_gpu_flush_attribution', holder)
    for temporary in holder:
        temporary.cleanup()
    check(bound, 'the source is a final preparation containing adapt_gpu_flush_attribution')
    source_part(tree)
    dotnet = os.environ.get('DOTNET', 'dotnet')
    environment = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1', DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    with tempfile.TemporaryDirectory(prefix='melonx-gpu-flush-attribution-') as temporary:
        sdk = subprocess.run([dotnet, '--version'], cwd=temporary, env=environment, text=True, capture_output=True).stdout.strip()
        probe = assembly_part(tree, Path(temporary), dotnet, environment)
    passed = probe['exit'] == 0 and not probe['failed']
    report = dict(result='passed' if passed else 'failed', sdk=sdk, finalPreparationBound=True, physicalDeviceTested=False,
                  behaviourChanged=False, sourceChecks=len(checks), probe=probe,
                  postimages={name: hashlib.sha256((tree / name).read_bytes()).hexdigest() for name in adapter.BASELINE},
                  inputs={path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest() for path in INPUTS},
                  limitation='Source structure of the final files and the attribution helpers of the built assembly. The '
                             'flushes themselves, and which DMA access runs them in Hogwarts Legacy, are known only from a '
                             'device run.')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + '\n')
    for name in probe['failed']:
        print('FAILED: ' + name)
    print(f"{report['result'].upper()}: {len(checks)} source checks, probe {probe['checks']} checks; SDK {sdk}; report {args.report}")
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
