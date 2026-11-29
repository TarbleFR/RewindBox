#!/usr/bin/env python3
"""adapt_tracking_delegates: a new texture's tracking allocates no region factory closure; commits stay allocation-free.

    DOTNET=/path/to/dotnet python3 test/melonx_tracking_delegates_test.py --candidate-source PREPARED [--output receipt]

tools/melonx/bindings_alloc_bench.py builds the production Ryujinx.Graphics.Gpu of the control (this adapter reversed,
melonx_adapter_control) and of the candidate (the final preparation) and runs real binding commits on guest memory.
Required: both trees allocate nothing per commit pair while their textures stay or a handle changes between existing
textures, the candidate allocates fewer bytes per new texture (pool rewrite), and the runtime's allocation ticks no
longer name Func<ulong, ulong, VirtualRegion>. The binding slots are checked by the probe at every step as before.
Host figures; not iPhone measurements.
"""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_tracking_delegates as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
import bindings_alloc_bench as bench  # noqa: E402

FACTORY = 'System.Func`3[System.UInt64,System.UInt64,Ryujinx.Memory.Tracking.VirtualRegion]'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path, nargs='?', help='unused: the control is this adapter reversed')
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/tracking-delegates-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-tracking-delegates-') as tmp:
        holders = []
        control, bound = control_source(final, 'adapt_tracking_delegates', holders)
        assert bound and all(sha(control / name) == digest for name, digest in adapter.BASELINE.items())
        reports = {side: bench.measure(tree, Path(tmp) / side) for side, tree in (('control', control), ('candidate', final))}
    c, d = reports['control'], reports['candidate']
    assert c['steadyBytesPerPair'] == d['steadyBytesPerPair'] == 0, (c, d)
    assert c['handleChangeBytesPerPair'] == d['handleChangeBytesPerPair'] == 0, (c, d)
    assert d['poolRewriteBytesPerPair'] < c['poolRewriteBytesPerPair'], (c, d)
    assert FACTORY not in d['poolRewriteAllocationTypes'], d['poolRewriteAllocationTypes']
    files = ['build-utils/melonx/adapt_tracking_delegates.py', 'tools/melonx/bindings_alloc_bench.py',
             'test/melonx_compute_switch_bindings/Program.cs', 'test/melonx_gpu_teardown/Fakes.cs',
             'test/melonx_tracking_delegates_test.py', 'test/melonx_adapter_control.py']
    receipt = dict(result='passed', physicalDeviceTested=False, sourceKind='finalPreparationWithReversedControl',
                   bytesPerNewTexture={'control': c['poolRewriteBytesPerPair'], 'candidate': d['poolRewriteBytesPerPair']},
                   steadyBytesPerPair=0, handleChangeBytesPerPair=0, controlTypes=c['poolRewriteAllocationTypes'],
                   candidateTypes=d['poolRewriteAllocationTypes'], sourceBaseline=adapter.BASELINE,
                   inputs={p: sha(ROOT / p) for p in files}, postimages={p: sha(final / p) for p in adapter.BASELINE})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps(receipt['bytesPerNewTexture']))


if __name__ == '__main__':
    main()
