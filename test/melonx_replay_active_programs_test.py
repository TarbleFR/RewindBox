#!/usr/bin/env python3
"""adapt_replay_active_programs: the exact production PipelineVariantJournal of control and candidate, same workloads.

    DOTNET=/path/to/dotnet python3 test/melonx_replay_active_programs_test.py --candidate-source PREPARED [--output receipt]

The control is the final preparation with this adapter's `once` replacements reversed (melonx_adapter_control). Both
trees' Ryujinx.Graphics.Vulkan projects are built and driven by tools/melonx/replay_bench (virtual time, one pool
thread, seeds 1-3). Checked on both sides: no planned state lost or scheduled twice (conservation), a run repeats
exactly. Checked against the control, paired by seed, in the calibrated scenario (IPA 854 counters) and on a slow worker:
fewer recorded states created late, a shorter render-thread stall, more replays ready before their first draw, and the
replay time no draw used within ReplayWorkBudgetMs plus one costly replay. A model, not an iPhone measurement.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import statistics
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_replay_active_programs as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
import replay_bench  # noqa: E402

PROJECTS = ('Ryujinx.Graphics.Vulkan', 'Ryujinx.Graphics.GAL', 'Ryujinx.Graphics.Shader', 'Ryujinx.Common',
            'Ryujinx.Graphics.Texture', 'Ryujinx.Graphics.Device', 'Ryujinx.Memory', 'Ryujinx.Cpu', 'ARMeilleure',
            'Spv.Generator', 'Ryujinx.Graphics.Gpu')
SCENARIOS = {'calibrated': replay_bench.SCENARIOS['calibrated'], 'slow-worker': replay_bench.SCENARIOS['slow-worker']}
SEEDS = (1, 2, 3)
BUDGET_MS = 120_000
COSTLY_SLACK_MS = 5_000


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def subset(final, destination, adapter_name=None):
    """The projects the Vulkan backend builds from, with the repository files their build reads; with `adapter_name`,
    also the files of that adapter and of every later adapter sharing one of them (melonx_adapter_control reverses them
    in the subset: adapt_adaptive_compile_worker, after the replay adapters, edits Library.cs too)."""
    for name in ('Directory.Build.props', 'Directory.Packages.props', 'global.json', 'nuget.config', 'Ryujinx.sln'):
        if (final / name).exists():
            shutil.copyfile(final / name, destination / name)
    for project in PROJECTS:
        if (final / 'src' / project).exists():
            shutil.copytree(final / 'src' / project, destination / 'src' / project,
                            ignore=shutil.ignore_patterns('bin', 'obj'))
    for props in (final / 'src').glob('Directory.*.props'):
        shutil.copyfile(props, destination / 'src' / props.name)
    if adapter_name:
        import importlib
        from melonx_adapter_control import later_sharing
        for name in [adapter_name] + later_sharing(adapter_name):
            for relative in importlib.import_module(name).BASELINE:
                if not (destination / relative).exists():
                    (destination / relative).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(final / relative, destination / relative)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/replay-active-programs-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    assert sha(final / adapter.MANAGER) != adapter.BASELINE[adapter.MANAGER], 'the candidate must contain the adapter'
    with tempfile.TemporaryDirectory(prefix='melonx-replay-active-') as tmp:
        root = Path(tmp)
        (root / 'final').mkdir()
        subset(final, root / 'final', 'adapt_replay_active_programs')
        holders = []
        control, bound = control_source(root / 'final', 'adapt_replay_active_programs', holders)
        assert bound
        assert sha(control / adapter.MANAGER) == adapter.BASELINE[adapter.MANAGER]
        outputs = {side: replay_bench.build(tree, root / ('bench-' + side))
                   for side, tree in (('control', control), ('candidate', root / 'final'))}
        results = {}
        for name, scenario in SCENARIOS.items():
            runs = {side: [replay_bench.run(out, seed, scenario) for seed in SEEDS] for side, out in outputs.items()}
            for side, out in outputs.items():
                assert all(r['conserved'] for r in runs[side]), (name, side)
                again = replay_bench.run(out, SEEDS[0], scenario)
                assert {k: again[k] for k in replay_bench.KEYS} == {k: runs[side][0][k] for k in replay_bench.KEYS}, (name, side)
            pairs = list(zip(runs['control'], runs['candidate']))
            for c, d in pairs:
                assert d['latePlanned'] < c['latePlanned'], (name, c['seed'], c['latePlanned'], d['latePlanned'])
                assert d['readyBeforeUse'] > c['readyBeforeUse'], (name, c['seed'])
                assert d['replayUnusedMs'] <= BUDGET_MS + COSTLY_SLACK_MS, (name, c['seed'], d['replayUnusedMs'])
                assert d['activePrograms'] > 0 and c['activePrograms'] == -1, (name, c['seed'])
            stall = statistics.median(d['renderStallMs'] - c['renderStallMs'] for c, d in pairs)
            assert stall < 0, (name, stall)
            results[name] = {side: [{k: r[k] for k in replay_bench.KEYS} for r in rows] for side, rows in runs.items()}
            results[name]['medianStallDeltaMs'] = stall
    inputs = ['build-utils/melonx/adapt_replay_active_programs.py', 'tools/melonx/replay_bench.py',
              'tools/melonx/replay_bench/ReplayBench.cs', 'test/melonx_adapter_control.py',
              'test/melonx_replay_active_programs_test.py']
    receipt = dict(result='passed', physicalDeviceTested=False, sourceKind='finalPreparationWithReversedControl',
                   model='tools/melonx/replay_bench (virtual time; not iPhone timings)', seeds=list(SEEDS),
                   scenarios=SCENARIOS, results=results, sourceBaseline=adapter.BASELINE,
                   inputs={p: sha(ROOT / p) for p in inputs}, postimages={adapter.MANAGER: sha(final / adapter.MANAGER)})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps({name: r['medianStallDeltaMs'] for name, r in results.items()}))


if __name__ == '__main__':
    main()
