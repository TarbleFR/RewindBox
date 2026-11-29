#!/usr/bin/env python3
"""adapt_replay_budget_accounting: replays in flight in the budget, a turn for queued warm-ups, ranked merges.

    DOTNET=/path/to/dotnet python3 test/melonx_replay_budget_accounting_test.py --candidate-source PREPARED [--output receipt]

The control is the final preparation with this adapter's `once` replacements reversed (melonx_adapter_control); the
ranked control is the final preparation with only its ranking changes reversed (Offer's full sort, Activate's scan of
every ready record). Each tree's Ryujinx.Graphics.Vulkan project is built and driven by tools/melonx/replay_bench.
1. The production BackgroundCompilationScheduler.WorkerQueue (mode=queue-order: one worker held while ten prebuild and
   three low priority jobs are queued): the control takes the ten prebuild jobs first, the candidate a low priority job
   after each PrebuildBurst of them.
2. The ranked control schedules its states in exactly the candidate's order (the bench's schedule digest) with the same
   counters, in every scenario and seed: the merge and the per-program targets change no decision.
3. Control against candidate, paired by seed (1-3): conservation and repetition on every side; without queued warm-ups
   (calibrated, slow-worker) the same render-thread stall, stalls, readiness and late creations, and the replay time no
   draw used within ReplayWorkBudgetMs plus one costly replay; with them (queued-warmups) fewer warm-up joins in every
   seed, and a shorter render-thread stall and fewer stalls over 100 ms (paired medians). Offer's host time (the
   journal's lock) at most a third of the control's.
A model and host timings, not iPhone measurements.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_replay_budget_accounting as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
from melonx_replay_active_programs_test import subset  # noqa: E402
import replay_bench  # noqa: E402

SCENARIOS = {name: replay_bench.SCENARIOS[name] for name in ('calibrated', 'slow-worker', 'queued-warmups')}
SEEDS = (1, 2, 3)
BUDGET_MS = 120_000
COSTLY_SLACK_MS = 5_000
SAME = ('renderStallMs', 'renderStalls33', 'renderStalls100', 'readyBeforeUse', 'latePlanned', 'lateMs', 'joinedReplay',
        'warmupJoins')
RANKING = 4  # the first four MANAGER replacements: Offer's merge (with its fields), QueueReady, Activate, Stop


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def expected_order(burst):
    prebuild, low, order = [f'P{i}' for i in range(1, 11)], [f'L{i}' for i in range(1, 4)], ['H']
    since = 0
    while prebuild or low:
        if prebuild and not (burst and low and since >= burst):
            order.append(prebuild.pop(0))
            since = min(burst, since + 1) if burst else 0
        else:
            order.append(low.pop(0))
            since = 0
    return ','.join(order)


def queue_order(output):
    run = subprocess.run([replay_bench.DOTNET, str(output / 'ReplayBench.dll'), f'vulkan={output / "Ryujinx.Graphics.Vulkan.dll"}',
                          'mode=queue-order'], capture_output=True, text=True, timeout=300)
    assert run.returncode == 0, run.stdout[-2000:] + run.stderr[-2000:]
    return json.loads(next(line for line in run.stdout.splitlines() if line.startswith('{')))['order']


def ranked_control(final, destination):
    shutil.copytree(final, destination, symlinks=True)
    path = destination / adapter.MANAGER
    text = path.read_text()
    for old, new in reversed(adapter.PATCHES[adapter.MANAGER][:RANKING]):
        assert text.count(new) == 1, old[:80]
        text = text.replace(new, old)
    assert '_readyTargets' not in text and 'MergeReady' not in text
    path.write_text(text)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/replay-budget-accounting-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-replay-budget-') as tmp:
        root = Path(tmp)
        (root / 'final').mkdir()
        subset(final, root / 'final', 'adapt_replay_budget_accounting')
        holders = []
        control, bound = control_source(root / 'final', 'adapt_replay_budget_accounting', holders)
        assert bound and all(sha(control / name) == digest for name, digest in adapter.BASELINE.items())
        trees = {'control': control, 'candidate': root / 'final', 'ranked': ranked_control(root / 'final', root / 'ranked')}
        outputs = {side: replay_bench.build(tree, root / ('bench-' + side)) for side, tree in trees.items()}

        orders = {side: queue_order(outputs[side]) for side in ('control', 'candidate')}
        burst = int(next(line for line in (root / 'final' / adapter.SCHEDULER).read_text().splitlines()
                         if 'internal const int PrebuildBurst = ' in line).split('=')[1].strip(' ;'))
        assert orders == {'control': expected_order(0), 'candidate': expected_order(burst)}, orders

        results = {}
        for name, scenario in SCENARIOS.items():
            runs = {side: [replay_bench.run(out, seed, scenario) for seed in SEEDS] for side, out in outputs.items()}
            for side, out in outputs.items():
                assert all(r['conserved'] for r in runs[side]), (name, side)
                again = replay_bench.run(out, SEEDS[0], scenario)
                keys = replay_bench.KEYS + ['scheduleDigest']
                assert {k: again[k] for k in keys} == {k: runs[side][0][k] for k in keys}, (name, side, 'not deterministic')
            for a, b in zip(runs['ranked'], runs['candidate']):
                assert a['scheduleDigest'] == b['scheduleDigest'], (name, a['seed'], 'ranking changed the schedule')
                assert {k: a[k] for k in replay_bench.KEYS} == {k: b[k] for k in replay_bench.KEYS}, (name, a['seed'])
            pairs = list(zip(runs['control'], runs['candidate']))
            for c, d in pairs:
                assert d['replayUnusedMs'] <= BUDGET_MS + COSTLY_SLACK_MS, (name, c['seed'], d['replayUnusedMs'])
                if name == 'queued-warmups':
                    assert d['warmupJoins'] < c['warmupJoins'], (name, c['seed'], c['warmupJoins'], d['warmupJoins'])
                else:
                    assert {k: d[k] for k in SAME} == {k: c[k] for k in SAME}, (name, c['seed'])
            stall = statistics.median(d['renderStallMs'] - c['renderStallMs'] for c, d in pairs)
            stalls100 = statistics.median(d['renderStalls100'] - c['renderStalls100'] for c, d in pairs)
            if name == 'queued-warmups':
                assert stall < 0 and stalls100 < 0, (name, stall, stalls100)
            offer = {side: statistics.median(r['hostUs']['Offer']['totalMs'] for r in runs[side]) for side in ('control', 'candidate')}
            assert offer['candidate'] <= offer['control'] / 3, (name, offer)
            results[name] = dict(
                medianStallDeltaMs=stall, medianStalls100Delta=stalls100, offerHostMs=offer,
                runs={side: [{k: r[k] for k in replay_bench.KEYS + ['scheduleDigest', 'hostUs']} for r in rows]
                      for side, rows in runs.items()})
    inputs = ['build-utils/melonx/adapt_replay_budget_accounting.py', 'tools/melonx/replay_bench.py',
              'tools/melonx/replay_bench/ReplayBench.cs', 'test/melonx_adapter_control.py',
              'test/melonx_replay_active_programs_test.py', 'test/melonx_replay_budget_accounting_test.py']
    receipt = dict(result='passed', physicalDeviceTested=False, sourceKind='finalPreparationWithReversedControl',
                   model='tools/melonx/replay_bench (virtual time; host timings of the journal; not iPhone timings)',
                   seeds=list(SEEDS), scenarios=SCENARIOS, queueOrder=orders, prebuildBurst=burst, results=results,
                   sourceBaseline=adapter.BASELINE, inputs={p: sha(ROOT / p) for p in inputs},
                   postimages={name: sha(final / name) for name in adapter.BASELINE})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps({'queueOrder': orders, **{name: {k: v for k, v in r.items() if k != 'runs'} for name, r in results.items()}}))


if __name__ == '__main__':
    main()
