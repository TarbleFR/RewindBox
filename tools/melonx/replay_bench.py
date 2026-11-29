#!/usr/bin/env python3
"""Paired replay bench of MeloNX's pipeline variant journal: control tree against candidate tree, same workload.

    DOTNET=/path/to/dotnet python3 tools/melonx/replay_bench.py CONTROL_TREE CANDIDATE_TREE [--seeds 5]
        [--scenario NAME:key=value,key=value ...] [--json out.json]

Each tree is a prepared MeloNX source (build-utils/melonx/prepare_embedded.py). Its Ryujinx.Graphics.Vulkan project is
built as is and loaded by tools/melonx/replay_bench/ReplayBench.cs, which drives the production PipelineVariantJournal
(Offer, Pump, Completed, NoteLate, NoteReplayUsed, Summary) through a discrete-event model in virtual time: the render
thread meets this session's states, one background compile worker (factor bg on its compile times, the QoS of the
iPhone's background worker) and one demand thread take the production scheduler queues, Metal libraries are compiled
once per program and key. The workload is a pure function of the seed and of the scenario (735 programs, 3235 recorded
states, 570 cached compute warm-ups and 16 new states by default, the IPA 854 counts); a run is repeated to check that.

Model-only scenario keys (no production counterpart): workers=N background compile workers (production: 1 on a 6-core
A18 Pro, Math.Max(1, Math.Min(2, cores / 4))), boost=1 a draw's wait for a running background compile finishing at the
demand thread's speed (an upper bound of a QoS override), activeHigh=1 active replays in the high priority queue. IPA 854
lot, 3 seeds: activeHigh worse than the candidate (rejected), boost 0 % (calibrated) / -9 % (slow worker), workers=2
-47 % (control) and -64 % (candidate) of the calibrated render-thread stall: device experiments, not defaults.

Reported per scenario: median [min-max] over the seeds of the journal's own counters (replays built, ready before their
first draw, joined, late creations planned/new and their ms) and of the model's render-thread stall (ms, stalls over
33.3 and 100 ms) and of replay work no draw used. The figures rank two journals under one model; they are not iPhone
timings, and the model's costs (library 55/65 ms median, state 12 ms, compute 110 ms, factor bg) are assumptions taken
from the journals of IPA 821 and 854, not measurements of this run.
"""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BENCH = ROOT / 'tools/melonx/replay_bench/ReplayBench.cs'
DOTNET = os.environ.get('DOTNET', 'dotnet')
# Calibrated against the IPA 854 counters (see the board entry): replay throughput-bound (bg 3) and budget-bound (bg 8).
# 'calibrated' gives, on the control journal, the IPA 854 counters of ready-before-use (121 vs 114) and planned-late
# (219 vs 222) states; the others bracket the unknowns: replay cost on the worker (bg), primary cache readiness, order
# quality of the recorded sessions, and graphics warm-ups still queued when their programs are first drawn.
SCENARIOS = {
    'calibrated': 'bg=3,ready=20,launch=25',
    'cheap-worker': 'bg=1.5,ready=10',
    'slow-worker': 'bg=8,ready=20',
    'late-cache': 'bg=3,ready=90',
    'scattered': 'bg=3,ready=20,corr=0,drift=60',
    'queued-warmups': 'bg=3,ready=20,warmups=queued',
}
KEYS = ['replayed', 'readyBeforeUse', 'joinedReplay', 'latePlanned', 'lateNew', 'lateMs', 'renderStallMs',
        'renderStalls33', 'renderStalls100', 'replayMs', 'replayUnusedMs', 'replaysUnused', 'warmupJoins', 'skipped']


def build(tree, work):
    work.mkdir(parents=True)
    project = tree / 'src/Ryujinx.Graphics.Vulkan/Ryujinx.Graphics.Vulkan.csproj'
    (work / 'ReplayBench.csproj').write_text(f'''<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>disable</Nullable>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks><NuGetAudit>false</NuGetAudit><EnableNETAnalyzers>false</EnableNETAnalyzers>
    <ImplicitUsings>disable</ImplicitUsings><Optimize>true</Optimize></PropertyGroup>
  <ItemGroup><ProjectReference Include="{project}" /><Compile Include="{BENCH}" /></ItemGroup>
</Project>
''')
    pin = json.loads((ROOT / 'build-utils/melonx/source.json').read_text())
    (work / 'global.json').write_text(json.dumps({'sdk': {'version': pin['dotnet'], 'rollForward': 'disable'}}))
    result = subprocess.run([DOTNET, 'build', 'ReplayBench.csproj', '-c', 'Release', '-nologo', '-v', 'q'], cwd=work,
                            capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(result.stdout[-6000:] + result.stderr[-2000:])
    return work / 'bin/Release/net10.0'


def run(output, seed, scenario):
    args = [DOTNET, str(output / 'ReplayBench.dll'), f'vulkan={output / "Ryujinx.Graphics.Vulkan.dll"}', f'seed={seed}']
    args += [item for item in scenario.split(',') if item]
    env = dict(os.environ, DOTNET_PROCESSOR_COUNT='1', DOTNET_TieredPGO='0')
    out = subprocess.run(args, capture_output=True, text=True, env=env, timeout=600)
    if out.returncode:
        raise SystemExit(out.stdout[-3000:] + out.stderr[-3000:])
    return json.loads(next(line for line in out.stdout.splitlines() if line.startswith('{')))


def spread(values):
    return statistics.median(values), min(values), max(values)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('control', type=Path)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--seeds', type=int, default=5)
    parser.add_argument('--scenario', action='append', default=[], help='NAME:key=value,... (default: the four built in)')
    parser.add_argument('--json', type=Path)
    args = parser.parse_args()
    scenarios = dict(s.split(':', 1) for s in args.scenario) if args.scenario else SCENARIOS
    with tempfile.TemporaryDirectory(prefix='melonx-replay-bench-') as tmp:
        outputs = {side: build(tree.resolve(), Path(tmp) / side)
                   for side, tree in (('control', args.control), ('candidate', args.candidate))}
        report = {}
        for name, scenario in scenarios.items():
            rows = {side: [run(out, seed, scenario) for seed in range(1, args.seeds + 1)] for side, out in outputs.items()}
            for side in rows:
                assert all(r['conserved'] for r in rows[side]), (name, side, 'a planned state was lost or scheduled twice')
            # Determinism: the first seed again gives the same result on both sides.
            for side, out in outputs.items():
                again = run(out, 1, scenario)
                assert {k: again[k] for k in KEYS} == {k: rows[side][0][k] for k in KEYS}, (name, side, 'not deterministic')
            report[name] = {'scenario': scenario, 'runs': rows}
            print(f'\n{name} ({scenario}), {args.seeds} seeds: median [min-max]')
            print(f'{"metric":18} {"control":>26} {"candidate":>26}  paired delta median')
            for key in KEYS:
                c = [r[key] for r in rows['control']]
                d = [r[key] for r in rows['candidate']]
                deltas = [y - x for x, y in zip(c, d)]
                fc, fd = spread(c), spread(d)
                print(f'{key:18} {fc[0]:>10g} [{fc[1]:g}-{fc[2]:g}]'.ljust(45) +
                      f'{fd[0]:>10g} [{fd[1]:g}-{fd[2]:g}]'.ljust(27) + f'  {statistics.median(deltas):+g}')
    if args.json:
        args.json.write_text(json.dumps(report, indent=1) + '\n')


if __name__ == '__main__':
    main()
