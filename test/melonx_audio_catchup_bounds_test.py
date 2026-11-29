#!/usr/bin/env python3
"""adapt_audio_catchup_bounds: the compiled AudioProcessor.CatchUp decides exactly as the model's catch_up.

    DOTNET=/path/to/dotnet python3 test/melonx_audio_catchup_bounds_test.py --candidate-source PREPARED [--output receipt]

Builds the prepared tree's Ryujinx.Audio (the final preparation; the control is the same file with this adapter's
replacements reversed and must be the pinned preimage), calls the production CatchUp by reflection on 20 000 seeded
(frames not yet played, time) inputs, including stalls, quiet stretches and decay, and requires the same skips and the
same bound state at every step as tools/melonx/audio_cushion_sim.catch_up with adaptive=5 and the tree's target cap
(MaxTargetExtraFrames, read from the compiled class; absent: all the extra frames). Then, in that model (5 seeds, IPA
854 stall counts, independent and in bursts), the adaptive bounds must remove at least 40 % of the starved time and of
the skipped periods against the upstream bounds, with an output latency (max) under 60 ms; with the cap, the latency p50
at least 5 ms under the uncapped bounds'. A model, not an iPhone measurement.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_audio_catchup_bounds as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
import audio_cushion_sim as model  # noqa: E402

DOTNET = os.environ.get('DOTNET', 'dotnet')
PROBE = '''using System;
using System.IO;
using System.Reflection;
public static class Probe
{
    public static int Main(string[] args)
    {
        var type = Assembly.LoadFrom(args[0]).GetType("Ryujinx.Audio.Renderer.Dsp.AudioProcessor", true);
        var catchUp = type.GetMethod("CatchUp", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
        var cap = type.GetField("MaxTargetExtraFrames", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
        Console.WriteLine(cap == null ? "cap none" : $"cap {cap.GetValue(null)}");
        int extra = 0; long changed = 0;
        foreach (string line in File.ReadAllLines(args[1]))
        {
            string[] f = line.Split(' ');
            object[] call = { long.Parse(f[0]), long.Parse(f[1]), extra, changed };
            long skip = (long)catchUp.Invoke(null, call);
            extra = (int)call[2]; changed = (long)call[3];
            Console.WriteLine($"{skip} {extra} {changed}");
        }
        return 0;
    }
}
'''


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inputs(count=20000, seed=854):
    rng = random.Random(seed)
    now_ms = 0
    rows = []
    for _ in range(count):
        roll = rng.random()
        now_ms += 5 if roll < 0.7 else rng.choice((1, 20, 60, 150, 21000, 45000))
        buffered = rng.choice((1, 2, 3, 4, 5, 6, 7, 9, 11, 14, 20, 30)) if roll > 0.5 else rng.randint(0, 6)
        rows.append((buffered, now_ms))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/audio-catchup-bounds-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-audio-catchup-') as tmp:
        root = Path(tmp)
        tree = root / 'final'
        # Ryujinx.Audio references Ryujinx.Cpu, hence ARMeilleure and the memory projects: the whole src tree, built as is.
        shutil.copytree(final / 'src', tree / 'src', ignore=shutil.ignore_patterns('bin', 'obj'))
        for name in ('Directory.Build.props', 'Directory.Packages.props', 'global.json', 'nuget.config'):
            if (final / name).exists():
                shutil.copyfile(final / name, tree / name)
        holders = []
        control, bound = control_source(tree, 'adapt_audio_catchup_bounds', holders)
        assert bound and sha(control / adapter.PROCESSOR) == adapter.BASELINE[adapter.PROCESSOR]
        subprocess.run([DOTNET, 'build', str(tree / 'src/Ryujinx.Audio'), '-c', 'Release', '-nologo', '-v', 'q'],
                       check=True, capture_output=True)
        dll = next((tree / 'src/Ryujinx.Audio/bin/Release').rglob('Ryujinx.Audio.dll'))
        probe = root / 'probe'
        probe.mkdir()
        (probe / 'Probe.cs').write_text(PROBE)
        (probe / 'Probe.csproj').write_text('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
                                            '<TargetFramework>net10.0</TargetFramework><NuGetAudit>false</NuGetAudit>'
                                            '</PropertyGroup></Project>')
        subprocess.run([DOTNET, 'build', str(probe), '-c', 'Release', '-nologo', '-v', 'q'], check=True, capture_output=True)
        rows = inputs()
        (root / 'inputs.txt').write_text(''.join(f'{b} {t * 1_000_000}\n' for b, t in rows))
        out = subprocess.check_output([DOTNET, str(probe / 'bin/Release/net10.0/Probe.dll'), str(dll), str(root / 'inputs.txt')],
                                      text=True).split('\n')
    head = out.pop(0).split()
    target_cap = None if head[1] == 'none' else int(head[1])
    state = (0, 0)
    skips = raised = 0
    for (buffered, now_ms), line in zip(rows, out):
        skip, state = model.catch_up(buffered, now_ms, state, adaptive=5, target_cap=target_cap)
        got = tuple(int(x) for x in line.split())
        assert got == (skip, state[0], state[1] * 1_000_000), (buffered, now_ms, got, skip, state)
        skips += skip > 0
        raised = max(raised, state[0])
    assert len(out) >= len(rows) and raised == 5 and skips > 0
    median = lambda rows, key: statistics.median(r[key] for r in rows)  # noqa: E731
    models = {}
    for name, correlated in (('independent', None), ('bursts', (0.7, 0.15, 8))):
        control_rows = [model.run(seed, 203, 0.0, correlated=correlated) for seed in range(1, 6)]
        adaptive_rows = [model.run(seed, 203, 0.0, adaptive=5, correlated=correlated, target_cap=target_cap) for seed in range(1, 6)]
        uncapped_rows = [model.run(seed, 203, 0.0, adaptive=5, correlated=correlated) for seed in range(1, 6)]
        starved = (median(control_rows, 'starvedMsPerMin'), median(adaptive_rows, 'starvedMsPerMin'))
        skipped = (median(control_rows, 'dspSkipped'), median(adaptive_rows, 'dspSkipped'))
        latency = median(adaptive_rows, 'latencyMax')
        p50 = (median(control_rows, 'latencyP50'), median(adaptive_rows, 'latencyP50'), median(uncapped_rows, 'latencyP50'))
        assert starved[1] <= 0.6 * starved[0] and skipped[1] <= 0.6 * skipped[0] and latency < 60, (name, starved, skipped, latency)
        assert target_cap is None or p50[1] <= p50[2] - 5, (name, p50)
        models[name] = {'starvedMsPerMin': starved, 'dspSkipped': skipped, 'adaptiveLatencyMaxMs': latency,
                        'latencyP50ControlCappedUncapped': p50}
    files = ['build-utils/melonx/adapt_audio_catchup_bounds.py', 'tools/melonx/audio_cushion_sim.py',
             'test/melonx_audio_catchup_bounds_test.py', 'test/melonx_adapter_control.py']
    receipt = dict(result='passed', physicalDeviceTested=False, decisionsCompared=len(rows), skipsCompared=skips,
                   targetCap=target_cap, model=models,
                   sourceBaseline=adapter.BASELINE, inputs={p: sha(ROOT / p) for p in files},
                   postimages={adapter.PROCESSOR: sha(final / adapter.PROCESSOR)})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps(receipt['model']))


if __name__ == '__main__':
    main()
