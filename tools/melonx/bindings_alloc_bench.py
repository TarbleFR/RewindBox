#!/usr/bin/env python3
"""Allocations of MeloNX's texture binding commits on the real engine: steady, handle changes, pool rewrites.

    DOTNET=/path/to/dotnet python3 tools/melonx/bindings_alloc_bench.py CONTROL_TREE CANDIDATE_TREE [--json out]

IPA 854 (PID 5211, 45 core-performance windows): "bindings" (TextureManager.CommitGraphics/ComputeBindings) allocated
857.5 MiB over 4 232 263 commits, "texSync" 523.7 MiB over 188 814 synchronisations; inclusive scopes, so the delta
passes and texture synchronisations they call are counted inside. This builds each tree's production
Ryujinx.Graphics.Gpu with a test-only InternalsVisibleTo (in a copy) and runs test/melonx_compute_switch_bindings's
probe (real TextureManager, TextureBindingsManager, pools, textures, BufferManager, guest memory; recording GAL), then
measures the GPU thread's allocated bytes per compute+graphics commit pair in three regimes: steady (nothing changes),
handle changes (a bound handle alternates between two existing textures) and pool rewrites (a bound pool entry gets a
new texture each pair, which creates it and synchronises its data). Host figures rank the two trees.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PROBE = ROOT / 'test/melonx_compute_switch_bindings/Program.cs'
FAKES = ROOT / 'test/melonx_gpu_teardown/Fakes.cs'
GPU = 'src/Ryujinx.Graphics.Gpu/'
DOTNET = os.environ.get('DOTNET', 'dotnet')
ENV = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1')

LISTENER = '''    public sealed class AllocationTicks : System.Diagnostics.Tracing.EventListener
    {
        private readonly Dictionary<string, long> _bytes = new();
        protected override void OnEventSourceCreated(System.Diagnostics.Tracing.EventSource source)
        {
            if (source.Name == "Microsoft-Windows-DotNETRuntime")
                EnableEvents(source, System.Diagnostics.Tracing.EventLevel.Verbose, (System.Diagnostics.Tracing.EventKeywords)0x1);
        }
        protected override void OnEventWritten(System.Diagnostics.Tracing.EventWrittenEventArgs e)
        {
            if (e.EventName == null || !e.EventName.StartsWith("GCAllocationTick")) return;
            int t = e.PayloadNames.IndexOf("TypeName"), a = e.PayloadNames.IndexOf("AllocationAmount64");
            if (t < 0) return;
            string type = (string)e.Payload[t];
            long amount = a >= 0 ? Convert.ToInt64(e.Payload[a]) : 100000;
            lock (_bytes) _bytes[type] = _bytes.GetValueOrDefault(type) + amount;
        }
        public Dictionary<string, long> Top(int n) { lock (_bytes) return _bytes.OrderByDescending(p => p.Value).Take(n).ToDictionary(p => p.Key, p => p.Value); }
    }

'''

MEASURE = '''        // tools/melonx/bindings_alloc_bench.py: the GPU thread's bytes per compute+graphics commit pair.
        // The probe's own change (handle words, a new texture's data) is measured apart: only the commits are counted.
        long Pairs(int count, Action<int> change)
        {
            long commits = 0;
            for (int i = 0; i < count; i++)
            {
                change?.Invoke(i);
                long before = GC.GetAllocatedBytesForCurrentThread();
                gpu.AdvanceSequence(); textures.CommitComputeBindings(specCompute);
                gpu.AdvanceSequence(); textures.CommitGraphicsBindings(specGraphics, out _);
                commits += GC.GetAllocatedBytesForCurrentThread() - before;
            }
            return commits;
        }
        const int Measured = 20000;
        Pairs(2000, null);
        double steadyBytes = Pairs(Measured, null) / (double)Measured;
        Action<int> flip = i => { graphics[1] = i % 2 == 0 ? 6 : 7; WriteHandles(); };
        Pairs(2000, flip);
        double handleBytes = Pairs(Measured, flip) / (double)Measured;
        int rewrites = 0;
        Action<int> rewrite = i => { Texture(graphics[1], 8 + 8 * (rewrites++ % 24)); }; // the bound entry
        Pairs(200, rewrite);
        const int Rewrites = 2000;
        double rewriteBytes = Pairs(Rewrites, rewrite) / (double)Rewrites;

        // Which types the pool rewrites allocate: runtime allocation ticks (about one per 100 KB) over more rewrites.
        var ticks = new AllocationTicks();
        Pairs(5000, rewrite); // 64 KiB of guest memory a texture: 7200 in all fit in 512 MiB
        ticks.Dispose();

        Console.WriteLine(JsonSerializer.Serialize(new Dictionary<string, object>
        {
            ["poolRewriteAllocationTypes"] = ticks.Top(12),
            ["steadyBytesPerPair"] = steadyBytes,
            ["handleChangeBytesPerPair"] = handleBytes,
            ["poolRewriteBytesPerPair"] = rewriteBytes,
            ["errors"] = errors,
        }));
        return 0;
    }
}
'''


def probe_source(tree):
    text = PROBE.read_text()
    proxy = 'public IPipeline Pipeline { get; } = DispatchProxy.Create<IPipeline, RecordingPipeline>();'
    assert text.count(proxy) == 1
    text = text.replace(proxy, 'public IPipeline Pipeline { get; } = new ConcretePipeline();')
    anchor = '    private sealed class RecordingRenderer : IRenderer'
    assert text.count(anchor) == 1
    text = text.replace(anchor, concrete_pipeline(tree) + '\n' + anchor)
    text = text.replace(anchor, LISTENER + anchor)
    # Each new texture of the pool-rewrite regime takes 64 KiB of guest memory: 512 MiB holds them all.
    assert text.count('private const ulong GuestSize = 64UL << 20;') == 1
    text = text.replace('private const ulong GuestSize = 64UL << 20;', 'private const ulong GuestSize = 512UL << 20;')
    start = text.index('        Console.WriteLine(JsonSerializer.Serialize(new Dictionary<string, object>\n        {\n            ["sequence"]')
    return text[:start] + MEASURE


def concrete_pipeline(tree):
    """A non-allocating IPipeline generated from the tree's IPipeline.cs: every member returns its default; the texture and
    image slot setters record as test/melonx_compute_switch_bindings's DispatchProxy does (which allocates its argument
    array and boxes on every call, about 100 bytes, and would be counted as the GPU thread's)."""
    import re
    source = (tree / 'src/Ryujinx.Graphics.GAL/IPipeline.cs').read_text(encoding='utf-8-sig')
    start = source.index('{', source.index('interface IPipeline')) + 1
    end = source.rindex('}', 0, source.rindex('}'))
    body = re.sub(r'//[^\n]*', '', source[start:end])
    members = []
    for declaration in (' '.join(part.split()) for part in body.split(';')):
        if not declaration:
            continue
        match = re.fullmatch(r'(?P<ret>.+?) (?P<name>\w+)\((?P<params>.*)\)', declaration)
        assert match, declaration
        ret, name, params = match['ret'], match['name'], match['params']
        hook = ''
        names = [p.split('=')[0].split()[-1] for p in params.split(',')] if params else []
        if name == 'SetTextureAndSampler' and len(names) == 4:
            hook = f'TextureCalls++; TextureSlots[{names[1]}] = ({names[2]}, {names[3]}); '
        elif name == 'SetImage' and len(names) == 3 and params.startswith('ShaderStage'):
            hook = f'ImageCalls++; ImageSlots[{names[1]}] = {names[2]}; '
        outs = ''.join(f'{p.split()[-1]} = default; ' for p in params.split(',') if p.strip().startswith('out '))
        result = '' if ret == 'void' else 'return default; '
        members.append(f'        public {ret} {name}({params}) {{ {outs}{hook}{result}}}')
    return '    public sealed class ConcretePipeline : IPipeline\n    {\n' + '\n'.join(members) + '\n    }\n'


def dotnet(*arguments, cwd, timeout=2400):
    result = subprocess.run([DOTNET, *arguments], capture_output=True, text=True, timeout=timeout, env=ENV, cwd=cwd)
    if result.returncode:
        raise SystemExit(result.stdout[-5000:] + result.stderr[-2000:])
    return result


def measure(tree, work):
    shutil.copytree(tree, work, ignore=shutil.ignore_patterns('.git', 'bin', 'obj', 'MeloNX'), symlinks=True)
    project = work / (GPU + 'Ryujinx.Graphics.Gpu.csproj')
    project.write_text(project.read_text(encoding='utf-8-sig').replace(
        '</Project>', '  <ItemGroup><InternalsVisibleTo Include="MeloNXBindingsProbe" /></ItemGroup>\n</Project>'))
    probe = work.parent / (work.name + '-probe')
    probe.mkdir()
    (probe / 'Program.cs').write_text(probe_source(work))
    shutil.copyfile(FAKES, probe / 'Fakes.cs')
    (probe / 'MeloNXBindingsProbe.csproj').write_text(f'''<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>disable</Nullable>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks><NoWarn>CA1416;CS8632</NoWarn><NuGetAudit>false</NuGetAudit>
    <ManagePackageVersionsCentrally>false</ManagePackageVersionsCentrally>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="{work}/src/Ryujinx.Graphics.Gpu/Ryujinx.Graphics.Gpu.csproj" />
    <ProjectReference Include="{work}/src/Ryujinx.Cpu/Ryujinx.Cpu.csproj" />
  </ItemGroup>
</Project>
''')
    for extra in ('global.json', 'nuget.config'):
        if (work / extra).exists():
            shutil.copyfile(work / extra, probe / extra)
    dotnet('build', str(probe / 'MeloNXBindingsProbe.csproj'), '-c', 'Release', '-nologo', '-m:1', '-p:NuGetAudit=false', cwd=probe)
    run = subprocess.run([DOTNET, str(probe / 'bin/Release/net10.0/MeloNXBindingsProbe.dll')], capture_output=True, text=True,
                         timeout=900, env=dict(ENV, DOTNET_TieredCompilation='0'), cwd=probe)
    if run.returncode:
        raise SystemExit(run.stdout[-4000:] + run.stderr[-4000:])
    report = json.loads(next(line for line in run.stdout.splitlines() if line.startswith('{')))
    assert not report['errors'], report['errors']
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('control', type=Path)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--json', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='melonx-bindings-alloc-') as tmp:
        reports = {side: measure(tree.resolve(), Path(tmp) / side) for side, tree in (('control', args.control), ('candidate', args.candidate))}
    for key in ('steadyBytesPerPair', 'handleChangeBytesPerPair', 'poolRewriteBytesPerPair'):
        print(f'{key:26} {reports["control"][key]:>12.1f} -> {reports["candidate"][key]:<12.1f}')
    if args.json:
        args.json.write_text(json.dumps(reports, indent=1) + '\n')


if __name__ == '__main__':
    main()
