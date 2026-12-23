#!/usr/bin/env python3
"""adapt_array_snapshot_classes: delta runs share reference-counted slabs; same backend contents, far fewer bytes.

    DOTNET=/path/to/dotnet python3 test/melonx_array_snapshot_classes_test.py --candidate-source PREPARED [--output receipt]

1. Stress, on the candidate's production ThreadedArrayPool.cs compiled alone: a producer thread takes regions of random
   lengths (1-6000, so the exact path too) filled with unique markers while a consumer thread checks each region's
   markers, releases it and counts; at the end every slab is all null and at most eight are kept free, no region was
   seen twice and no marker was lost or overwritten (two million regions, the two threads racing on the slab counts).
2. tools/melonx/array_delta_alloc_bench.py, control (this adapter reversed, melonx_adapter_control) against candidate:
   the same backend calls and elements in every configuration (the bench also checks the backend contents against the
   pools), and the producer's bytes per pass at most a tenth of the control's.
Host figures; not iPhone measurements.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test'), str(ROOT / 'tools/melonx')]
import adapt_array_snapshot_classes as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402
import array_delta_alloc_bench as bench  # noqa: E402

DOTNET = os.environ.get('DOTNET', 'dotnet')
STRESS = r'''using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Threading;
using Ryujinx.Graphics.GAL.Multithreading.Model;

sealed class Marker { public readonly long Id; public Marker(long id) => Id = id; }

static class Stress
{
    static int Main()
    {
        const int Regions = 2_000_000;
        var queue = new BlockingCollection<(ArraySlab<Marker> Slab, int Offset, int Count, long First)>(4096);
        var slabs = new HashSet<ArraySlab<Marker>>(ReferenceEqualityComparer.Instance);
        long errors = 0, consumed = 0, checkedElements = 0;
        var consumer = new Thread(() =>
        {
            foreach (var (slab, offset, count, first) in queue.GetConsumingEnumerable())
            {
                for (int i = 0; i < count; i++)
                {
                    Marker m = slab.Items[offset + i];
                    if (m == null || m.Id != first + i) errors++;
                }
                checkedElements += count;
                ThreadedArrayPool<Marker>.Release(slab, offset, count);
                consumed++;
            }
        });
        consumer.Start();
        var random = new Random(854);
        long next = 1;
        var source = new Marker[6000];
        for (int r = 0; r < Regions; r++)
        {
            int length = random.NextDouble() < 0.002 ? 4097 + random.Next(1900) : 1 + random.Next(random.NextDouble() < 0.9 ? 16 : 4096);
            for (int i = 0; i < length; i++) source[i] = new Marker(next + i);
            ArraySlab<Marker> slab = ThreadedArrayPool<Marker>.Take(new ReadOnlySpan<Marker>(source, 0, length), out int offset);
            if (!slab.Exact) slabs.Add(slab);
            queue.Add((slab, offset, length, next));
            next += length;
        }
        queue.CompleteAdding();
        consumer.Join();
        // Release the producer's reference to the current slab by taking from a fresh slab once: the previous one
        // recycles; every other slab was recycled or dropped when its last region was released.
        long nonNull = 0;
        foreach (var slab in slabs) foreach (var item in slab.Items) if (item != null) nonNull++;
        var free = typeof(ThreadedArrayPool<Marker>).GetField("_freeSlabCount", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static);
        int freeCount = (int)free.GetValue(null);
        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { regions = Regions, consumed, errors, checkedElements, slabs = slabs.Count, nonNull, freeCount }));
        return errors == 0 && consumed == Regions && nonNull == 0 && freeCount <= 8 ? 0 : 1;
    }
}
'''


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def stress(final, work):
    work.mkdir()
    shutil.copyfile(final / adapter.POOL, work / 'ThreadedArrayPool.cs')
    (work / 'Stress.cs').write_text(STRESS)
    (work / 'stress.csproj').write_text('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType>'
                                        '<TargetFramework>net10.0</TargetFramework><Nullable>disable</Nullable>'
                                        '<NuGetAudit>false</NuGetAudit><Optimize>true</Optimize></PropertyGroup></Project>')
    subprocess.run([DOTNET, 'build', str(work / 'stress.csproj'), '-c', 'Release', '-nologo', '-v', 'q'], check=True, capture_output=True)
    out = subprocess.run([DOTNET, str(work / 'bin/Release/net10.0/stress.dll')], capture_output=True, text=True, timeout=900)
    report = json.loads(next(line for line in out.stdout.splitlines() if line.startswith('{')))
    assert out.returncode == 0, report
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path, nargs='?', help='unused: the control is this adapter reversed')
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/array-snapshot-classes-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-array-snapshots-') as tmp:
        root = Path(tmp)
        stressed = stress(final, root / 'stress')
        subset = root / 'final'
        for relative in sorted(set(bench.FILES) | set(adapter.BASELINE)):
            (subset / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(final / relative, subset / relative)
        holders = []
        control, bound = control_source(subset, 'adapt_array_snapshot_classes', holders)
        assert bound and all(sha(control / name) == digest for name, digest in adapter.BASELINE.items())
        dlls = {side: bench.build(tree, root / ('bench-' + side)) for side, tree in (('control', control), ('candidate', subset))}
        reports = {side: bench.run(dll, 3) for side, dll in dlls.items()}
    rows = []
    for config in bench.CONFIGS:
        pick = {side: [r for r in reports[side]['results'] if (r['length'], r['runsPerUpdate'], r['meanRun'], r['longestRun']) == config]
                for side in reports}
        for a, b in zip(pick['control'], pick['candidate']):
            assert (a['changes'], a['backendCalls'], a['backendElements']) == (b['changes'], b['backendCalls'], b['backendElements']), config
        control_bytes = statistics.median(r['producerBytes'] for r in pick['control'])
        candidate_bytes = statistics.median(r['producerBytes'] for r in pick['candidate'])
        assert candidate_bytes <= control_bytes / 10, (config, control_bytes, candidate_bytes)
        assert all(r['consumerBytes'] == 0 for r in pick['candidate']), config
        rows.append(dict(config=config, controlBytesPerPass=control_bytes, candidateBytesPerPass=candidate_bytes))
    files = ['build-utils/melonx/adapt_array_snapshot_classes.py', 'tools/melonx/array_delta_alloc_bench.py',
             'test/melonx_bindless_array_deltas/Program.cs', 'test/melonx_array_snapshot_classes_test.py', 'test/melonx_adapter_control.py']
    receipt = dict(result='passed', physicalDeviceTested=False, sourceKind='finalPreparationWithReversedControl', stress=stressed, passes=rows, sourceBaseline=adapter.BASELINE,
                   inputs={p: sha(ROOT / p) for p in files}, postimages={p: sha(final / p) for p in adapter.BASELINE})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps({'stress': stressed, 'passes': rows}))


if __name__ == '__main__':
    main()
