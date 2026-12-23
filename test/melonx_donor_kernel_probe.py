#!/usr/bin/env python3
"""What a real XNU kernel does with the madvise requests of donated guest memory (adapt_donor_kernel_zero).

Not a gate of the Core: nothing the build verifies depends on it. It is run on request, on a machine with an XNU
kernel (the macOS runner of melonx-core.yml, commit marker [donor-kernel-probe]); anywhere else it reports "skipped".
It compiles test/melonx_donor_kernel_probe/probe.c, runs it once and compares what it printed with what the adapter
states from the XNU sources:
- memory billed through the purgeable ledger of its owner (the donors' memory) keeps every page after
  madvise(MADV_FREE_REUSABLE), which reports success: the request the engine made on freed donated memory did nothing,
  where the same request gives plain anonymous memory back;
- madvise(MADV_ZERO) is accepted on that memory, across two donors' chunks, and the range then reads zero through the
  region and through a second view of it; resident pages are zeroed in place and stay resident; pages never written
  are not brought in by the request, and one is brought in as soon as a byte of it is read (why the engine does not
  read a freed range back); a refusal is reported with an error number and leaves the range alone.

Limits: one process plays the donor and the app (the object's owner decides whose footprint the pages count in, not
which kernel path runs); only resident pages are exercised (a release kernel offers no request that compresses a
range), so the drop of compressed pages is read from the sources only; macOS, not iOS, and not an iPhone: the
engine's own check at each lease decides there. The times are this machine's.
"""
import json
import platform
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'test/melonx_donor_kernel_probe/probe.c'
TOLERANCE_PAGES = 16
EPERM = 1


def expectations(seen):
    chunk = seen['chunkPages']
    crossing = seen['donor.zero.residentBefore']

    def near(key, value=0):
        return abs(seen[key] - value) <= TOLERANCE_PAGES

    rows = [
        ('plain memory: MADV_FREE_REUSABLE gives its pages back',
         seen['plain.reusable.rc'] == 0 and seen['plain.reusable.footprintPages'] <= TOLERANCE_PAGES - chunk),
        ('donated memory: MADV_FREE_REUSABLE reports success and keeps every page',
         seen['donor.reusable.rc'] == 0 and near('donor.reusable.footprintPages') and
         near('donor.reusable.reusablePages') and seen['donor.reusable.residentPages'] == chunk and
         seen['donor.reusable.intact'] == 1 and seen['donor.reuse.rc'] == 0),
        ('donated memory: MADV_ZERO is accepted across two chunks and the range reads zero, view included',
         seen['donor.zero.rc'] == 0 and seen['donor.zero.zeroThroughRegion'] == 1 and
         seen['donor.zero.zeroThroughView'] == 1 and seen['donor.zero.neighboursIntact'] == 1 and
         seen['donor.zero.viewStillShared'] == 1),
        ('donated memory: resident pages are zeroed in place and stay resident',
         crossing == 8 and seen['donor.zero.residentAfter'] == crossing and near('donor.zero.footprintPages')),
        ('donated memory: the check the engine makes when a lease is offered passes',
         seen['donor.probe.rc'] == 0 and seen['donor.probe.zero'] == 1),
        ('donated memory never written: MADV_ZERO brings no page in, reading a byte brings one in',
         seen['fresh.residentBefore'] == 0 and seen['fresh.zero.rc'] == 0 and seen['fresh.zero.residentAfter'] == 0 and
         near('fresh.zero.footprintPages') and seen['fresh.read.firstByte'] == 0 and
         1 <= seen['fresh.read.residentAfter'] <= TOLERANCE_PAGES),
        ('a refused MADV_ZERO reports an error number and leaves the range alone',
         seen['readonly.protect.rc'] == 0 and seen['readonly.zero.rc'] == -1 and
         seen['readonly.zero.errno'] == EPERM and seen['readonly.zero.kept'] == 1),
    ]
    if seen['donor.touch.purgeablePages'] >= 0:
        rows.insert(1, ('donated memory is billed through the purgeable ledger of its owner',
                        seen['donor.touch.purgeablePages'] >= 2 * chunk - TOLERANCE_PAGES))
    return [dict(statement=statement, holds=bool(holds)) for statement, holds in rows]


def parse(output):
    seen = {}
    for line in output.splitlines():
        key, separator, value = line.partition('=')
        if separator:
            seen[key] = value if key in ('kernel', 'version', 'machine', 'fatal') else int(value)
    return seen


def main():
    report = dict(probe='donor-kernel', physicalDeviceTested=False, system=platform.system())
    if platform.system() != 'Darwin':
        report.update(result='skipped', reason='needs an XNU kernel; this machine has none')
        print(json.dumps(report, indent=2))
        return 0
    with tempfile.TemporaryDirectory() as directory:
        binary = Path(directory) / 'probe'
        build = subprocess.run(['clang', '-O1', '-Wall', '-Wextra', '-o', str(binary), str(SOURCE)],
                               text=True, capture_output=True)
        if build.returncode != 0:
            report.update(result='failed', reason='the probe does not compile', compiler=build.stderr[-4000:])
            print(json.dumps(report, indent=2))
            return 1
        report['compilerWarnings'] = build.stderr.count('warning:')
        run = subprocess.run([str(binary)], text=True, capture_output=True, timeout=300)
    seen = parse(run.stdout)
    report['observations'] = seen
    if run.returncode != 0 or 'fatal' in seen:
        report.update(result='failed', reason='the probe stopped: ' + str(seen.get('fatal', run.returncode)),
                      errors=run.stderr[-2000:])
        print(json.dumps(report, indent=2))
        return 1
    try:
        report['mapping'] = {1: 'XPC shared memory object (the product\'s path)', 2: 'memory entry asked from the kernel',
                             3: 'remap of the allocation'}[seen['donor.map.via']]
        report['expectations'] = expectations(seen)
    except KeyError as missing:
        report.update(result='failed', reason='the probe did not print ' + str(missing))
        print(json.dumps(report, indent=2))
        return 1
    report['result'] = 'passed' if all(row['holds'] for row in report['expectations']) else 'failed'
    megabytes = seen['timed.bytes'] / (1024 * 1024)
    if megabytes and seen['timed.zero.rc'] == 0:
        report['timesOnThisMachine'] = dict(
            megabytes=megabytes, kernelZeroMilliseconds=seen['timed.zero.microseconds'] / 1000,
            worstSliceMilliseconds=seen['timed.zero.worstSliceMicroseconds'] / 1000,
            clearMilliseconds=seen['timed.clear.microseconds'] / 1000,
            rangeZeroAfterRequest=seen['timed.zero.zero'] == 1)
    print(json.dumps(report, indent=2))
    return 0 if report['result'] == 'passed' else 1


if __name__ == '__main__':
    sys.exit(main())
