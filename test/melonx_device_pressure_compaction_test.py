#!/usr/bin/env python3
"""adapt_device_pressure_compaction: in play, the collector's free space goes back to iOS when the device itself is
short of memory (kern.memorystatus_level at 8 % or less), whatever this process's own headroom.

Run on a final preparation (--source), after melonx_adapter_control.control_source proved it is the pinned preparation
plus this adapter exactly. Two parts:
1. Source: EmbeddedMemory.cs is the control plus the rule's block (inserted before Compact, nothing else changed: OnPoll,
   Compact and the two other rules are the control's); the poll reads the session and the pause first, the device's
   level before the collector's figures, the drain and the stop request before collecting, counts a compaction only if
   one ran, and is inside its own catch; EmbeddedSession.cs calls it once, at the top of the keep-alive's loop.
2. Executed (test/melonx_device_pressure_compaction/Program.cs with the candidate's EmbeddedHeapCompaction, unchanged,
   next to doubles of the host budget, the journal and the render-drain age): the rule, its moment and its rest (from
   what a compaction gave back and from its pause) at their limits; then, against the real collector (the host's segments collector with the Core's settings): nothing
   before a session presents, in its first 10 s, above 8 %, in a host pause, on an unconstrained host, in a compile
   freeze or after a stop request; the level read once a second while the rule does not hold; no compaction while
   frames are presented; one in the first hitch (the free large-object space given back, the journal line); none
   within the minute nor while a rest runs; one after 10 s without a hitch; none without space; none past eight a
   session; a new session's own count; none after the session's end; and OnPoll alone, at the 2 GiB of process
   headroom of IPA 892, still compacts nothing in a 900 ms gap.
No device or FPS claim: what each compaction gives back and costs on the iPhone is in its journal line.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'build-utils/melonx'))
sys.path.insert(0, str(ROOT / 'test'))
sys.dont_write_bytecode = True
import adapt_device_pressure_compaction as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

INPUTS = ['test/melonx_device_pressure_compaction_test.py', 'test/melonx_device_pressure_compaction/Program.cs',
          'build-utils/melonx/adapt_device_pressure_compaction.py', 'test/melonx_adapter_control.py']
PROJECT = '''<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup>
<OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>disable</Nullable><NuGetAudit>false</NuGetAudit>
<ServerGarbageCollection>false</ServerGarbageCollection><ConcurrentGarbageCollection>true</ConcurrentGarbageCollection>
</PropertyGroup></Project>
'''
BEGIN, END = 'internal static class EmbeddedHeapCompaction', '// RewindBox (adapt_safe_point_compaction) end'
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
    memory, before = read(tree / adapter.MEMORY), read(control / adapter.MEMORY)
    begin, end = '    // RewindBox (adapt_device_pressure_compaction) begin\n', '    // RewindBox (adapt_device_pressure_compaction) end\n\n'
    check(memory.count(begin) == 1 and memory.count(end) == 1, 'one block for the rule')
    block = memory[memory.index(begin):memory.index(end) + len(end)]
    check(memory.replace(block, '') == before, 'EmbeddedMemory.cs is the control plus the block (OnPoll, Compact and the other rules unchanged)')
    check(memory.index(block) + len(block) == memory.index('    private static void Compact('), 'the block sits right before Compact')
    poll = member(memory, 'internal static void OnDevicePoll()')
    check(in_order(poll, 'try', 'Volatile.Read(ref _firstPresent)', 'first == 0 || System.Threading.Volatile.Read(ref _hostPaused) || '
                   '!Ryujinx.Memory.HostMemoryBudget.IsConstrained', 'return;', 'done >= DevicePressureMaxPerSession',
                   'DevicePressureCheckMs', 'HostMemoryBudget.DeviceAvailablePercent', 'device < 0 || device > DevicePressurePercent',
                   'ShouldCompactForDevice(ReclaimableBytes(System.GC.GetGCMemoryInfo())', '!DevicePressureMoment(gap, now - held)',
                   'RenderDrainInFlightMs() >= StallDrainMs', 'stopRequested != null && stopRequested()', 'Compact(', 'Compactions) != before',
                   'ref _deviceCompactions, done + 1',
                   'DevicePressureRestMs(committedBefore, after.TotalCommittedBytes, after.PauseDurations[0].TotalMilliseconds)',
                   'catch (System.Exception error)', '"heapCompactionFailed"'),
          'the poll: session and pause first, the device before the collector, the drain and the stop last, counted only if one ran '
          '(its rest from what it gave back and its pause), its own catch')
    check(poll.count('Compact(') == 1 and poll.count('GC.Collect') == 0, 'one request, through the existing Compact (behind its gate)')
    check('presentStamp' not in poll and 'MayCompactInGap' not in poll, 'the process headroom is not part of this rule')
    session, session_before = read(tree / adapter.SESSION), read(control / adapter.SESSION)
    check(session.replace(adapter.POLL_NEW, adapter.POLL_OLD) == session_before and session.count('EmbeddedHeapCompaction.OnDevicePoll();') == 1,
          'EmbeddedSession.cs: one call, at the top of the loop, nothing else')
    loop = member(session, 'private static void Loop(Run run)')
    check(in_order(loop, 'while (System.Threading.Volatile.Read(ref run.Stop) == 0)', 'EmbeddedHeapCompaction.OnDevicePoll();',
                   'System.Threading.Thread.Sleep(PollMs);', 'EmbeddedHeapCompaction.OnPoll();', 'long now = ReadMilliseconds();'),
          'the keep-alive polls the device rule, sleeps, then polls the stall rule, once per loop')
    check(set(adapter.BASELINE) == {adapter.MEMORY, adapter.SESSION}, 'two files only')
    return memory[memory.index(BEGIN):memory.index(END)]


def executed_part(klass, work, dotnet, environment):
    fixture = work / 'fixture'
    fixture.mkdir()
    shutil.copyfile(ROOT / 'test/melonx_device_pressure_compaction/Program.cs', fixture / 'Program.cs')
    (fixture / 'Compaction.cs').write_text('namespace Ryujinx.Library\n{\n' + klass + '}\n')
    (fixture / 'Probe.csproj').write_text(PROJECT)
    (fixture / 'NuGet.Config').write_text('<configuration><packageSources><clear /></packageSources></configuration>')
    build = subprocess.run([dotnet, 'build', 'Probe.csproj', '-c', 'Release', '-nologo', '-v', 'q'], cwd=fixture, env=environment, text=True,
                           capture_output=True, timeout=900)
    if build.returncode:
        print(build.stdout[-6000:], build.stderr[-3000:])
        raise SystemExit('FAIL: the probe does not build with the candidate class')
    # The segments collector of the host runtime (iOS NativeAOT builds without regions) with the Core's settings.
    gc_library = 'libclrgc.dylib' if platform.system() == 'Darwin' else 'libclrgc.so'
    collector = dict(environment, DOTNET_GCName=gc_library, DOTNET_GCConserveMemory='5', DOTNET_GCHighMemPercent='63')
    results = {}
    for mode, env in (('policy', environment), ('live', collector)):
        run = subprocess.run([dotnet, 'bin/Release/net10.0/Probe.dll', mode], cwd=fixture, env=env, text=True, capture_output=True, timeout=600)
        lines = [line for line in run.stdout.splitlines() if line.startswith('{')]
        if not lines:
            print(run.stdout[-3000:], run.stderr[-3000:])
            raise SystemExit('FAIL: no probe result (' + mode + ')')
        results[mode] = dict(json.loads(lines[-1]), exit=run.returncode)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', type=Path, required=True, help='final preparation (adapt_device_pressure_compaction applied)')
    parser.add_argument('--report', type=Path, default=ROOT / 'dist/melonx/device-pressure-compaction-checks.json')
    args = parser.parse_args()
    tree = args.source.resolve()
    holder = []
    control, bound = control_source(tree, 'adapt_device_pressure_compaction', holder)
    try:
        check(bound, 'the source is a final preparation containing adapt_device_pressure_compaction')
        klass = source_part(control, tree)
    finally:
        for temporary in holder:
            temporary.cleanup()
    dotnet = os.environ.get('DOTNET', 'dotnet')
    environment = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1', DOTNET_SKIP_FIRST_TIME_EXPERIENCE='1')
    with tempfile.TemporaryDirectory(prefix='melonx-device-pressure-compaction-') as temporary:
        sdk = subprocess.run([dotnet, '--version'], cwd=temporary, env=environment, text=True, capture_output=True).stdout.strip()
        probe = executed_part(klass, Path(temporary), dotnet, environment)
    failed = [name for result in probe.values() for name in result['failed']]
    passed = not failed and all(result['exit'] == 0 for result in probe.values())
    report = dict(result='passed' if passed else 'failed', sdk=sdk, finalPreparationBound=True, physicalDeviceTested=False,
                  sourceChecks=len(checks), probe=probe,
                  postimages={name: hashlib.sha256((tree / name).read_bytes()).hexdigest() for name in adapter.BASELINE},
                  inputs={path: hashlib.sha256((ROOT / path).read_bytes()).hexdigest() for path in INPUTS},
                  limitation='Source structure of the final files and the production class against the host collector with doubles for '
                             'the device level, the journal and the render-drain age. What a compaction gives back and costs in '
                             'Hogwarts Legacy on the iPhone, and whether it keeps a session from ending, is known only from a '
                             'device run.')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + '\n')
    for name in failed:
        print('FAILED: ' + name)
    print(f"{report['result'].upper()}: {len(checks)} source checks, probe {probe['policy']['checks']} + {probe['live']['checks']} checks; "
          f"SDK {sdk}; report {args.report}")
    if not passed:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
