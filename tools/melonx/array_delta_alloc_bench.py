#!/usr/bin/env python3
"""Allocations of MeloNX's bindless array delta passes with runs of varied lengths: control tree against candidate tree.

    DOTNET=/path/to/dotnet python3 tools/melonx/array_delta_alloc_bench.py CONTROL_TREE CANDIDATE_TREE [--seeds 5] [--json out]

IPA 854 (Hogwarts Legacy, PID 5211, 45 core-performance windows): the "arrayDelta" scope allocated 458.8 MiB over 10 853
passes (about 44 KB a pass). Each tree's production TextureBindingsArrayCache, threaded array producers, commands,
ThreadedArrayPool and TableRef are compiled unchanged with the doubles of test/melonx_bindless_array_deltas/Program.cs
(pools, textures, memory, renderer transport); the backend sinks also accept ranges, as the Vulkan arrays of a candidate
may. Every update writes `runs` runs of consecutive pool ids (lengths exponential with the given mean, capped), then
runs the production UpdateTextureArray and drains the commands: producer bytes (the GPU thread's), consumer bytes (the
render thread's), backend calls and elements, producer microseconds; the backend contents are checked against the pools
after every run. Host figures rank the two trees; they are not iPhone timings.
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
FIXTURE = ROOT / 'test/melonx_bindless_array_deltas/Program.cs'
DOTNET = os.environ.get('DOTNET', 'dotnet')
GAL = 'src/Ryujinx.Graphics.GAL'
MULTI = GAL + '/Multithreading'
FILES = [
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs',
    'src/Ryujinx.Graphics.Gpu/Image/TextureBindingInfo.cs',
    'src/Ryujinx.Graphics.Gpu/Engine/Types/SamplerIndex.cs',
    'src/Ryujinx.Graphics.Shader/TextureHandle.cs',
    'src/Ryujinx.Graphics.Shader/TextureUsageFlags.cs',
    'src/Ryujinx.Graphics.Shader/ShaderStage.cs',
    GAL + '/Target.cs', GAL + '/ITextureArray.cs', GAL + '/IImageArray.cs',
    MULTI + '/Model/TableRef.cs', MULTI + '/Model/ThreadedArrayPool.cs', MULTI + '/Commands/IGALCommand.cs',
    MULTI + '/Resources/ThreadedTextureArray.cs', MULTI + '/Resources/ThreadedImageArray.cs',
    MULTI + '/Commands/TextureArray/TextureArraySetTexturesCommand.cs',
    MULTI + '/Commands/TextureArray/TextureArraySetSamplersCommand.cs',
    MULTI + '/Commands/TextureArray/TextureArrayDisposeCommand.cs',
    MULTI + '/Commands/ImageArray/ImageArraySetImagesCommand.cs',
    MULTI + '/Commands/ImageArray/ImageArrayDisposeCommand.cs',
]
# (array length, runs per update, mean run length, longest run)
CONFIGS = [(65536, 64, 4, 64), (65536, 256, 4, 64), (65536, 64, 16, 256), (16384, 128, 8, 64), (65536, 512, 2, 16)]
KEYS = ['producerBytes', 'consumerBytes', 'backendCalls', 'backendElements', 'changes', 'producerMicroseconds']

MAIN = '''    static void Main(string[] args)
    {
        int seeds = int.Parse(args[0]);
        var results = new List<object>();
        foreach ((int length, int runs, int mean, int longest) in new[] { %CONFIGS% })
            for (int seed = 1; seed <= seeds; seed++)
                results.Add(Runs(length, runs, mean, longest, seed));
        Console.WriteLine(JsonSerializer.Serialize(new { results, checks = Check.Count }));
    }

    // tools/melonx/array_delta_alloc_bench.py: runs of consecutive pool ids of varied lengths, the production update, the
    // commands drained; producer (GPU thread) and consumer (render thread) bytes measured apart.
    static object Runs(int length, int runsPerUpdate, int meanRun, int longestRun, int seed)
    {
        World w = new(length, true, seed);
        TextureBindingInfo binding = World.Binding(length, Kind.Texture);
        w.Update(binding, Kind.Texture);
        w.Update(binding, Kind.Texture);
        var random = new Random(seed * 7919 + length);
        const int Warmup = 10, Updates = 40;
        long producer = 0, consumer = 0, ticks = 0, calls0 = 0, elements0 = 0, changes = 0;
        for (int u = 0; u < Warmup + Updates; u++)
        {
            if (u == Warmup)
            {
                producer = consumer = ticks = changes = 0;
                calls0 = w.TextureSink.Calls;
                elements0 = w.TextureSink.Elements;
            }
            for (int r = 0; r < runsPerUpdate; r++)
            {
                int run = Math.Min(longestRun, 1 + (int)(-meanRun * Math.Log(1 - random.NextDouble())));
                int start = random.Next(length - run);
                for (int i = 0; i < run; i++)
                {
                    int id = start + i;
                    w.Textures.Write(id, 1 + (w.Textures.Keys[id] % w.LibrarySize));
                }
                changes += run;
            }
            w.Textures.Touch(); w.Samplers.Touch();
            w.Context.SequenceNumber++;
            long before = GC.GetAllocatedBytesForCurrentThread();
            long begin = Stopwatch.GetTimestamp();
            w.Cache.UpdateTextureArray(w.Textures, w.Samplers, ShaderStage.Compute, 0, 0, SamplerIndex.ViaHeaderIndex, binding);
            ticks += Stopwatch.GetTimestamp() - begin;
            long middle = GC.GetAllocatedBytesForCurrentThread();
            producer += middle - before;
            w.Threaded.Drain();
            consumer += GC.GetAllocatedBytesForCurrentThread() - middle;
        }
        VerifyAgainstPools(w, Kind.Texture, 0, $"runs L={length} R={runsPerUpdate} mean={meanRun}");
        w.Threaded.Dispose();
        return new
        {
            length, runsPerUpdate, meanRun, longestRun, seed,
            producerBytes = producer / (double)Updates,
            consumerBytes = consumer / (double)Updates,
            backendCalls = (w.TextureSink.Calls - calls0) / (double)Updates,
            backendElements = (w.TextureSink.Elements - elements0) / (double)Updates,
            changes = changes / (double)Updates,
            producerMicroseconds = Math.Round(ticks * 1e6 / Stopwatch.Frequency / Updates, 1),
        };
    }
}
'''

SINKS = {
    '''sealed class TextureSink : ITextureArray
{''': '''sealed class TextureSink : ITextureArray, IArrayRangeWriter<ITexture>, IArrayRangeWriter<ISampler>
{
    public void SetRange(int index, ReadOnlySpan<ITexture> textures) { textures.CopyTo(Textures.AsSpan(index)); Calls++; Elements += textures.Length; }
    public void SetRange(int index, ReadOnlySpan<ISampler> samplers) { samplers.CopyTo(Samplers.AsSpan(index)); Calls++; Elements += samplers.Length; }''',
    '''sealed class ImageSink : IImageArray
{''': '''sealed class ImageSink : IImageArray, IArrayRangeWriter<ITexture>
{
    public void SetRange(int index, ReadOnlySpan<ITexture> images) { images.CopyTo(Images.AsSpan(index)); Calls++; Elements += images.Length; }''',
}


def program():
    text = FIXTURE.read_text()
    start = text.index('    static void Main()\n')
    end = text.index('\n}\n', start) + 3
    configs = ', '.join(f'({a}, {b}, {c}, {d})' for a, b, c, d in CONFIGS)
    text = text[:start] + MAIN.replace('%CONFIGS%', configs) + text[end:]
    for old, new in SINKS.items():
        assert text.count(old) == 1, old
        text = text.replace(old, new)
    return text


def build(tree, work):
    for relative in FILES:
        target = work / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((tree / relative).read_bytes())
    (work / 'Program.cs').write_text(program())
    (work / 'bench.csproj').write_text('''<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup>
<OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework>
<AllowUnsafeBlocks>true</AllowUnsafeBlocks><Nullable>disable</Nullable><ServerGarbageCollection>false</ServerGarbageCollection>
<EnableNETAnalyzers>false</EnableNETAnalyzers><NuGetAudit>false</NuGetAudit><NoWarn>0649;0162;0168;0219;8981</NoWarn>
<DefineConstants>ADAPTED</DefineConstants><Optimize>true</Optimize></PropertyGroup></Project>''')
    (work / 'global.json').write_text(json.dumps({'sdk': {'version': '10.0.100', 'rollForward': 'disable'}}))
    (work / 'NuGet.Config').write_text('<configuration><packageSources><clear /></packageSources></configuration>')
    result = subprocess.run([DOTNET, 'build', str(work / 'bench.csproj'), '-c', 'Release', '-nologo', '-v', 'q'],
                            cwd=work, capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(result.stdout[-6000:] + result.stderr[-2000:])
    return work / 'bin/Release/net10.0/bench.dll'


def run(dll, seeds):
    out = subprocess.run([DOTNET, str(dll), str(seeds)], capture_output=True, text=True, timeout=1800)
    if out.returncode:
        raise SystemExit(out.stdout[-4000:] + out.stderr[-4000:])
    return json.loads(next(line for line in out.stdout.splitlines() if line.startswith('{')))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('control', type=Path)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--seeds', type=int, default=5)
    parser.add_argument('--json', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='melonx-array-delta-alloc-') as tmp:
        dlls = {side: build(tree.resolve(), Path(tmp) / side) for side, tree in (('control', args.control), ('candidate', args.candidate))}
        reports = {side: run(dll, args.seeds) for side, dll in dlls.items()}
    print(f'{"L":>6} {"runs":>5} {"mean":>4}  {"producer B/pass ctl -> cand":>30}  {"consumer B/pass":>20}  {"calls":>11}  {"us/pass":>13}')
    for config in CONFIGS:
        rows = {side: [r for r in reports[side]['results'] if (r['length'], r['runsPerUpdate'], r['meanRun'], r['longestRun']) == config]
                for side in reports}
        for a, b in zip(rows['control'], rows['candidate']):
            assert a['changes'] == b['changes'] and a['backendElements'] == b['backendElements'], (config, 'workloads differ')
        med = {side: {k: statistics.median(r[k] for r in rows[side]) for k in KEYS} for side in rows}
        print(f'{config[0]:>6} {config[1]:>5} {config[2]:>4}  {med["control"]["producerBytes"]:>13.0f} -> {med["candidate"]["producerBytes"]:<13.0f}'
              f'  {med["control"]["consumerBytes"]:>8.0f} -> {med["candidate"]["consumerBytes"]:<8.0f}'
              f'  {med["control"]["backendCalls"]:>4.0f} -> {med["candidate"]["backendCalls"]:<4.0f}'
              f'  {med["control"]["producerMicroseconds"]:>5.0f} -> {med["candidate"]["producerMicroseconds"]:<5.0f}')
    if args.json:
        args.json.write_text(json.dumps(reports, indent=1) + '\n')


if __name__ == '__main__':
    main()
