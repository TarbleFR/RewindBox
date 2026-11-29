#!/usr/bin/env python3
"""adapt_adaptive_compile_worker: the experimental second pipeline compile worker, off by default.

    DOTNET=/path/to/dotnet python3 test/melonx_adaptive_compile_worker_test.py --candidate-source PREPARED [--output receipt]

The control is the final preparation with this adapter's `once` replacements reversed (melonx_adapter_control). Both
trees' Ryujinx.Graphics.Vulkan projects are built with tools/melonx/replay_bench.
1. Off: the control has no AdaptiveCompileWorker; the candidate's pipeline queue keeps the default worker count with
   the experiment off, and its production WorkerQueue takes jobs in the control's order (mode=queue-order).
2. On, the candidate's production AdaptiveCompileWorker and WorkerQueue in real threads, signals and clock replaced
   (mode=adaptive-worker): one more worker when the default is one; with the first worker held and ten jobs waiting, the
   adaptive worker runs them until StopBacklog are left, and none of a backlog below StartBacklog; the first worker, free,
   takes every job; nothing starts beside a demanded compile and the demanded one runs on the demand thread; the serious
   thermal state and a short memory headroom suspend it, room again resumes it only after ResumeAfterMs (and memory only
   from ResumeAvailableBytes); a parked worker stops with the queue; the summary counts all of it.
3. The replay bench model (workers=2 with the production rule's load bound), seeds 1-3: a shorter render-thread stall
   than one worker when two compiles do not slow each other, and no more than 10 % longer when they halve each other's
   speed (paired medians). A model and host threads, not iPhone measurements.
"""
import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_adaptive_compile_worker as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
from melonx_replay_active_programs_test import subset  # noqa: E402
import replay_bench  # noqa: E402

SEEDS = (1, 2, 3)
CALIBRATED = replay_bench.SCENARIOS['calibrated']


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def mode(output, name):
    run = subprocess.run([replay_bench.DOTNET, str(output / 'ReplayBench.dll'), f'vulkan={output / "Ryujinx.Graphics.Vulkan.dll"}',
                          f'mode={name}'], capture_output=True, text=True, timeout=600)
    assert run.returncode == 0, run.stdout[-3000:] + run.stderr[-3000:]
    return json.loads(next(line for line in run.stdout.splitlines() if line.startswith('{')))


def ran(prefix, numbers, worker):
    return ','.join(f'{prefix}{i}@{worker}' for i in numbers)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path, nargs='?', help='unused: the control is this adapter reversed')
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/adaptive-compile-worker-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-adaptive-worker-') as tmp:
        root = Path(tmp)
        (root / 'final').mkdir()
        subset(final, root / 'final', 'adapt_adaptive_compile_worker')
        holders = []
        control, bound = control_source(root / 'final', 'adapt_adaptive_compile_worker', holders)
        assert bound and all(sha(control / name) == digest for name, digest in adapter.BASELINE.items())
        assert 'AdaptiveCompileWorker' not in (control / adapter.SCHEDULER).read_text()
        outputs = {side: replay_bench.build(tree, root / ('bench-' + side)) for side, tree in (('control', control), ('candidate', root / 'final'))}

        orders = {side: mode(out, 'queue-order')['order'] for side, out in outputs.items()}
        assert orders['control'] == orders['candidate'], orders
        observed = mode(outputs['candidate'], 'adaptive-worker')
        start, stop = observed['startBacklog'], observed['stopBacklog']
        assert (start, stop) == (8, 2), observed
        base = observed['defaultWorkers']
        assert observed['workersOff'] == base and observed['workersOn'] == base + (1 if base == 1 else 0), observed
        share = range(1, 10 - stop + 1)
        expected = {
            'heldFirst': ran('A', share, 1), 'AAll': ran('A', share, 1) + ',' + ran('A', range(10 - stop + 1, 11), 0),
            'heldFirstSmall': '', 'SAll': ran('S', range(1, start), 0), 'freeFirst': ran('B', range(1, 6), 0),
            'whileDemandRuns': '', 'afterDemandEnds': ran('C', share, 1), 'demandRanOn': 'D1@2',
            'whileSerious': '', 'fairBeforeResume': '', 'afterResume': ran('T', share, 1),
            'whileShort': '', 'betweenBounds': '', 'roomyBeforeDwell': '', 'roomy': ran('M', share, 1),
        }
        for key, value in expected.items():
            assert observed[key] == value, (key, observed[key], value)
        assert all(observed[k] for k in ('ADone', 'SDone', 'CDone', 'TDone', 'MDone')), observed
        assert observed['disposeMs'] < 2000, observed['disposeMs']
        assert 'jobs 32 ' in observed['summary'] and 'suspended 1 times for the thermal state and 1 for memory, resumed 2 times' in observed['summary'], observed['summary']
        assert 'suspended 2 times for the thermal state' in observed['summaryAfter'] and 'now suspended' in observed['summaryAfter'], observed['summaryAfter']

        model = {}
        for contention in ('0', '1'):
            one = [replay_bench.run(outputs['candidate'], seed, f'{CALIBRATED},contention={contention}') for seed in SEEDS]
            two = [replay_bench.run(outputs['candidate'], seed, f'{CALIBRATED},contention={contention},workers=2,second=yield,backlog={start}/{stop}')
                   for seed in SEEDS]
            assert all(r['conserved'] for r in one + two)
            delta = statistics.median((b['renderStallMs'] - a['renderStallMs']) / a['renderStallMs'] for a, b in zip(one, two))
            model[contention] = dict(stallDelta=round(delta, 3), one=[r['renderStallMs'] for r in one], two=[r['renderStallMs'] for r in two],
                                     compileBusyOne=[r['compileBusyMs'] for r in one], compileBusyTwo=[r['compileBusyMs'] for r in two])
        assert model['0']['stallDelta'] < 0 and model['1']['stallDelta'] <= 0.10, model
    inputs = ['build-utils/melonx/adapt_adaptive_compile_worker.py', 'native/melonx/EmbeddedGraphicsSettings.cs',
              'tools/melonx/replay_bench.py', 'tools/melonx/replay_bench/ReplayBench.cs', 'test/melonx_adapter_control.py',
              'test/melonx_adaptive_compile_worker_test.py']
    receipt = dict(result='passed', physicalDeviceTested=False, sourceKind='finalPreparationWithReversedControl',
                   model='tools/melonx/replay_bench (virtual time) and host threads; not iPhone measurements',
                   queueOrder=orders, observed=observed, contentionModel=model, sourceBaseline=adapter.BASELINE,
                   inputs={p: sha(ROOT / p) for p in inputs}, postimages={name: sha(final / name) for name in adapter.BASELINE})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps({'queueOrder': orders['candidate'], 'contentionModel': {k: v['stallDelta'] for k, v in model.items()},
                      'disposeMs': observed['disposeMs']}))


if __name__ == '__main__':
    main()
