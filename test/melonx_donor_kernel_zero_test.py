#!/usr/bin/env python3
"""adapt_donor_kernel_zero: freed donated memory is zeroed by the kernel instead of kept until it is used again.

    DOTNET=/path/to/dotnet python3 test/melonx_donor_kernel_zero_test.py --candidate-source PREPARED [--output receipt]

The production DonatedMemory.cs, PrivateMemoryAllocator.cs, PrivateMemoryAllocation.cs, MemoryReclaim.cs,
MemoryAllocationFlags.cs and BitUtils.cs of the control (this adapter reversed, melonx_adapter_control) and of the
candidate (the final preparation) are compiled with test/melonx_donor_kernel_zero (Stubs.cs: a 64 MiB region of host
memory, a kernel double, a MemoryBlock double; Program.cs: the scenarios) and run. The kernel double does what XNU does
on a mapping of a donor's purgeable object: MADV_FREE_REUSABLE and MADV_FREE_REUSE are accepted and do nothing,
MADV_ZERO zeroes the range; a scenario can make it refuse MADV_ZERO, or accept it and zero nothing.

Required of the control (the defect): a freed block keeps every byte after its MADV_FREE_REUSABLE request and is cleared
by the engine when it is used again. Required of the candidate: the freed block and the range freed inside a block are
zeroed by MADV_ZERO requests of at most 8 MiB, no MADV_FREE_REUSABLE or MADV_FREE_REUSE request is made outside the
fallbacks, a reused range is zeroed by the kernel and not cleared by the engine, the free range that serves an
allocation is the one the control chooses (a stale range, then the freed block, a never used range last), a kernel that
refuses or zeroes nothing is found out (probe at the offer, bytes written before a reuse request) and the previous path
then runs, the blocks of a disposed allocator are released without a request, and every allocation handed out reads as
zero in every scenario of both trees. Both outputs must equal the recorded ones (candidate.txt, control.txt), whose
values this file explains.
The kernel is a double: not an iPhone measurement, and no memory or FPS gain is claimed from it; what XNU itself does is
probed by test/melonx_donor_kernel_probe.py.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'build-utils/melonx'), str(ROOT / 'test')]
import adapt_donor_kernel_zero as adapter  # noqa: E402
from melonx_adapter_control import control_source  # noqa: E402

FIXTURE = 'test/melonx_donor_kernel_zero'
UNCHANGED = ('src/Ryujinx.Cpu/PrivateMemoryAllocation.cs', 'src/Ryujinx.Memory/MemoryReclaim.cs',
             'src/Ryujinx.Memory/MemoryAllocationFlags.cs', 'src/Ryujinx.Common/Utilities/BitUtils.cs')
MIB = 1024 * 1024
# The candidate's only MADV_FREE_REUSABLE (7) and MADV_FREE_REUSE (8) requests: the previous path, after the kernel
# refused to zero a freed part or zeroed nothing when a part was handed out again.
FALLBACKS = {'allocator.refusedPartFree.requests': '11@64+128!,7@64+128', 'allocator.afterRefusal.requests': '8@64+128',
             'allocatorUnzeroed.reuse.requests': '11@64+64,8@64+64', 'allocatorUnzeroed.nextPartFree.requests': '7@128+64'}
# The allocations handed out after a free, in both trees: the count of their nonzero bytes is printed.
HANDED_OUT = ('block.reuse', 'small.reuse', 'refused.reuse', 'unverifiedFree.reuse', 'unzeroedReuse.reuse',
              'unzeroedReuse.nextReuse', 'coalesced.reuse', 'placement.stale', 'placement.freed', 'placement.freedRest',
              'placement.neverUsed', 'allocator.partReuse', 'allocator.freshReuse', 'allocator.afterRefusal',
              'allocator.afterDispose', 'allocatorUnzeroed.reuse')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(changed, final, variant, project):
    project.mkdir()
    for name in adapter.BASELINE:
        shutil.copyfile(changed / name, project / Path(name).name)
    for name in UNCHANGED:
        shutil.copyfile(final / name, project / Path(name).name)
    for name in ('Stubs.cs', 'Program.cs'):
        shutil.copyfile(ROOT / FIXTURE / name, project / name)
    (project / 'Donor.csproj').write_text(f'''<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks><Nullable>disable</Nullable><NoWarn>CA1416</NoWarn>
    <DefineConstants>{'CANDIDATE' if variant == 'candidate' else ''}</DefineConstants>
  </PropertyGroup>
</Project>''')
    dotnet = os.environ.get('DOTNET', 'dotnet')
    build = subprocess.run([dotnet, 'build', '-c', 'Release', '-p:NuGetAudit=false'], cwd=project, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
    assert build.returncode == 0, build.stdout[-4000:]
    done = subprocess.run([dotnet, str(project / 'bin/Release/net10.0/Donor.dll')], text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=300)
    assert done.returncode == 0, done.stderr[-4000:]
    return done.stdout


def values(output):
    pairs = [line.split('=', 1) for line in output.splitlines()]
    assert all(len(pair) == 2 for pair in pairs) and len({key for key, _ in pairs}) == len(pairs)
    return dict(pairs)


def check(control, candidate):
    c, d = values(control), values(candidate)

    # The defect, on the current tree: the freed block keeps its 20 MiB after the request, is the range used again,
    # and the engine clears it then (the byte the kernel double spares is gone, so the engine wrote the range itself).
    assert c['block.free.requests'] == '7@0+20480' and int(c['block.free.nonZero']) == 20 * MIB
    assert c['block.reuse.requests'] == '8@0+20480' and c['block.reuse.sparedByte'] == '0'
    assert c['allocator.partFree.requests'] == '7@64+128' and int(c['allocator.partFree.part']) == 128 * 1024
    assert all('11@' not in value for value in c.values()) and c['block.withdrawn'] == 'none'

    # The candidate: MADV_ZERO in pieces of at most 8 MiB at the free and at the reuse; nothing is left after the free;
    # the byte written through a stale pointer is wiped; the spared byte is still there (the engine did not clear).
    slices = '11@0+8192,11@8192+8192,11@16384+4096'
    assert d['block.free.requests'] == slices and d['block.free.nonZero'] == '0'
    assert d['block.reuse.requests'] == slices and d['block.reuse.sameAddress'] == 'True'
    assert d['block.reuse.staleByte'] == '0' and d['block.reuse.sparedByte'] == '66' and d['block.reuse.nonZero'] == '1'
    assert d['allocator.partFree.requests'] == '11@64+128' and d['allocator.partFree.part'] == '0'
    assert d['allocator.partFree.neighbours'] == c['allocator.partFree.neighbours'] == str(96 * 1024)
    assert d['allocator.partReuse.requests'] == '11@64+128' and d['allocator.freshReuse.requests'] == '11@224+64'
    for key, value in d.items():
        if key.endswith('.requests') and ('7@' in value or '8@' in value):
            assert FALLBACKS.get(key) == value, (key, value)
    assert all(d[key] == value for key, value in FALLBACKS.items())

    # The probe decides, and a refused or unzeroed probe leaves the page zero.
    for name, state in (('available', 'kernel zero available:'), ('refused', 'kernel zero refused (errno 1):'),
                        ('unzeroed', 'kernel zero not verified:'), ('notDarwin', 'kernel zero not asked:')):
        assert state in d[f'probe.{name}.offered'] and d[f'probe.{name}.firstPageNonZero'] == '0'
        assert d[f'probe.{name}.requests'] == ('none' if name == 'notDarwin' else '11@0+16!' if name == 'refused' else '11@0+16')

    # A free is not read back; a reuse is verified by bytes written before the request, and what the kernel did not
    # zero is cleared by the engine; the kernel's zeroing is then no longer used for the lease.
    assert d['unverifiedFree.free.requests'] == '11@0+1024' and int(d['unverifiedFree.free.nonZero']) == MIB
    assert d['unverifiedFree.reuse.requests'] == '11@0+1024' and 'not zero 0' in d['unverifiedFree.withdrawn']
    assert d['unzeroedReuse.free.nonZero'] == '0' and d['unzeroedReuse.reuse.requests'] == '11@0+1024'
    assert d['unzeroedReuse.nextFree.requests'] == d['unzeroedReuse.nextReuse.requests'] == 'none'
    assert 'kernel zero not verified:' in d['unzeroedReuse.withdrawn'] and 'not zero 1' in d['unzeroedReuse.withdrawn']
    assert d['refused.free.requests'] == '11@0+1024!' and d['refused.reuse.requests'] == 'none'
    assert d['refused.nextFree.requests'] == '11@0+1024' and 'refused 1 (last errno 1)' in d['refused.withdrawn']
    assert d['coalesced.free.requests'] == '11@0+1024,11@1024+1024!,11@2048+1024'
    assert d['coalesced.reuse.requests'] == '11@0+1024,11@2048+1024' and 'cleared here at reuse 1.0 MB' in d['coalesced.withdrawn']

    # Placement is the current tree's: a stale range first, then the freed block, where the current tree's discarded
    # range was, and the never used MiB at the end of the region last, although it is the exact fit for the request.
    for name, offset in (('stale', 4096), ('freed', 0), ('freedRest', 1024), ('neverUsed', 63 * 1024)):
        assert d[f'placement.{name}.offset'] == c[f'placement.{name}.offset'] == str(offset)
    assert d['placement.stale.requests'] == c['placement.stale.requests'] == 'none'
    assert d['placement.freed.requests'] == '11@0+1024' and c['placement.freed.requests'] == '8@0+1024'
    assert d['placement.freedRest.requests'] == '11@1024+3072' and c['placement.freedRest.requests'] == '8@1024+3072'
    assert d['placement.neverUsed.requests'] == c['placement.neverUsed.requests'] == 'none'

    # A part must be page-aligned and inside a live allocation; a refused call makes no request and changes no byte.
    refusals = ('noLease', 'notAllocationBase', 'unalignedOffset', 'unalignedSize', 'empty', 'pastTheEnd',
                'offsetPastTheEnd', 'afterUnzeroedReuse', 'afterWithdraw', 'unzeroedReuse')
    assert all(d[f'parts.{name}'] == 'False' for name in refusals)
    assert d['parts.refusals.requests'] == 'none' and int(d['parts.refusals.nonZero']) == MIB
    assert d['parts.freed'] == 'True' and d['parts.freed.requests'] == '11@64+128' and d['parts.freed.part'] == '0'
    assert int(d['parts.freed.before']) == 64 * 1024 and int(d['parts.freed.after']) == MIB - 192 * 1024
    assert d['parts.freedUnverified'] == 'True' and int(d['parts.freedUnverified.part']) == 64 * 1024
    assert d['parts.reuse'] == 'True' and d['parts.reuse.part'] == '0' and d['parts.afterUnzeroedReuse.requests'] == 'none'

    # An allocator disposed with a block: no request, the range is stale and cleared by the engine at its next use.
    assert d['allocator.dispose.requests'] == 'none' and int(d['allocator.dispose.nonZero']) == 2 * MIB
    assert d['allocator.afterDispose.requests'] == 'none' and '(1 at an address space\'s end)' in d['allocator.withdrawn']
    assert c['allocator.dispose.requests'] == '7@1024+2048'

    # Every allocation handed out reads as zero, in both trees (the candidate's block.reuse holds the spared byte).
    for tree in (c, d):
        for key in HANDED_OUT:
            assert tree[key + '.nonZero'] == ('1' if tree is d and key == 'block.reuse' else '0'), (key, tree[key + '.nonZero'])
        assert tree['parallel.dirtyAllocations'] == tree['parallel.failures'] == '0' and tree['parallel.withdrawn'] == 'True'
        assert tree['withdraw.whileLive'] == 'False' and tree['withdraw.afterFree'] == tree['withdraw.again'] == 'True'
        assert tree['withdraw.allocateAfter'] == 'False' and tree['parallel.snapshot'] == '64,0,0'

    # The journal: one line at the offer, one at the withdrawal, one after a change and none without one.
    assert d['withdraw.whileLive.lines'] == 'none' and d['withdraw.lines'].startswith('Donated memory withdrawn: ')
    assert ' | ' not in d['withdraw.lines'] and c['withdraw.lines'] == 'none'
    assert d['report.unchanged'] == d['report.again'] == d['report.afterWithdraw'] == 'none'
    assert d['report.afterAllocation'].startswith('Donated memory in use: 1.0 MB of 64.0 MB in use')
    assert 'freed blocks 1 (1.0 MB)' in d['report.afterFree']
    return c, d


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('baseline', type=Path, nargs='?', help='unused: the control is this adapter reversed')
    parser.add_argument('--candidate-source', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'dist/melonx/donor-kernel-zero-checks.json')
    args = parser.parse_args()
    final = args.candidate_source.resolve()
    with tempfile.TemporaryDirectory(prefix='melonx-donor-kernel-zero-') as tmp:
        root = Path(tmp)
        subset = root / 'source'  # only the adapter's two files: the control is rebuilt from them
        for name in adapter.BASELINE:
            (subset / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(final / name, subset / name)
        holders = []
        before, bound = control_source(subset, 'adapt_donor_kernel_zero', holders)
        assert bound and all(sha(before / name) == digest for name, digest in adapter.BASELINE.items())
        control = run(before, final, 'control', root / 'control')
        candidate = run(final, final, 'candidate', root / 'candidate')
    c, d = check(control, candidate)
    for name, output in (('control.txt', control), ('candidate.txt', candidate)):
        assert output == (ROOT / FIXTURE / name).read_text(), name + ' differs from the recorded output'
    files = ['build-utils/melonx/adapt_donor_kernel_zero.py', 'test/melonx_adapter_control.py',
             'test/melonx_donor_kernel_zero_test.py'] + [f'{FIXTURE}/{name}' for name in ('Stubs.cs', 'Program.cs', 'control.txt', 'candidate.txt')]
    receipt = dict(result='passed', physicalDeviceTested=False, kernel='double', finalPreparationBound=True,
                   sourceKind='finalPreparationWithReversedControl', observations={'control': len(c), 'candidate': len(d)},
                   freedBlock={'control': dict(requests=c['block.free.requests'], bytesLeft=int(c['block.free.nonZero'])),
                               'candidate': dict(requests=d['block.free.requests'], bytesLeft=int(d['block.free.nonZero']))},
                   withdrawn=d['allocator.withdrawn'], sourceBaseline=adapter.BASELINE,
                   inputs={p: sha(ROOT / p) for p in files},
                   postimages={p: sha(final / p) for p in list(adapter.BASELINE) + list(UNCHANGED)})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=1) + '\n')
    print(json.dumps(receipt['freedBlock']))


if __name__ == '__main__':
    main()
